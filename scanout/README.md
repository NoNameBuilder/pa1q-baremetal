# scanout: getting XNU's console onto the panel

XNU's arm64 console paints linear pixels through a `Video` block in the
`boot_args`. On this phone the panel is driven by the DRM/SDE driver, and every
buffer SurfaceFlinger hands it is UBWC-compressed
(`modifier=0x0500000000000001` in `/sys/kernel/debug/dri/0/framebuffer`), so
writing raw pixels into the live scanout would decode as garbage. The tree's
bootloader splash (`fc800000+45088768`) is not usable either: painting it
froze the phone on 2026-11-26 and reset it, most likely because the display
driver had already given those pages back to the allocator.

So the panel needs a buffer that is

1. **linear**, so XNU's 8x16 font decodes, and
2. **one physically contiguous run**, so XNU's `base + stride` model works,
3. **owned by the display**, so nothing else writes it,
4. **not freed** while XNU paints it.

`pa1qscan` builds exactly that. It takes DRM master, allocates a buffer,
imports it as a framebuffer, points the live CRTC at it, and holds the file
descriptor open so the pages stay alive across the jump.

## Two buffer sources

* **dumb buffer** (`CREATE_DUMB`): the default. Always accepted, but the pages
  come from shmem and are almost never contiguous. The tool prints
  `NOT contiguous` when that happens, which means XNU cannot use it.
* **dma-buf heap** (`--heap NAME`): the one that matters. A CMA-backed heap
  returns a single contiguous run. List what the kernel exposes with
  `--list-heaps`.

The heap geometry copies the composer's own shape (width rounded up to 64 px,
pitch rounded up to 256 B), which is what the DPU already scans:
1088x2340, pitch 4352, 10,183,680 bytes.

## Which CRTC it takes

The tool needs the CRTC that is scanning, not a connector record. It prefers the
DSI connector when it is not explicitly disconnected (an `unknown` status is
tried, because without DRM master that is all the kernel will say), then falls
back to any CRTC with a live framebuffer, then any CRTC with a valid mode.

Stopping the composer turns the display off: the CRTC comes back with
`mode_valid = 0` and the connector is unbound, `encoder_id = 0`. The panel still
advertises the timing it was built for, and the connector's *possible* encoder
list is static, so a CRTC can be recovered from that encoder's `possible_crtcs`
mask. That derivation works, but it is still a derivation. The reliable path is
to record the live display **before** stopping anything:

```sh
# composer still running, reads only, changes nothing
adb shell su -c '/data/local/tmp/pa1qscan --plan /data/local/tmp/plan.txt'
```

The plan holds the CRTC id, the connector id, the exact `drm_mode_modeinfo`
`GETCRTC` returned, and the verdict from the primary plane's own format table.
After the composer is stopped, replay it:

```sh
adb shell su -c '/data/local/tmp/pa1qscan --paint 0000ff --heap qcom,display \
    --plan-file /data/local/tmp/plan.txt --hold'
```

Nothing is inferred: the CRTC, the connector and the timing are the values the
display was already using. `--crtc N` remains as an explicit override for the
case where no plan was recorded; a wrong id fails the CRTC lookup in
`pick_panel` and refuses before any modeset, so the panel is untouched.

The physical address is a separate question. On this phone `/proc/self/pagemap`
hides PFNs even from KernelSU's root (the kernel's capability check is against
the init user namespace), so `pa1qscan` may print `PFNs hidden` even though the
panel is scanning the buffer. `--hold` therefore prints the buffer's pid and
virtual address. `pa1qgo --fb-pid/--fb-va` has the module walk that mapping and
turn it into one physical run; the module refuses a normal or PFNMAP mapping
that is scattered, not System RAM, or not covered by one VMA. The address is
resolved before the window is claimed and before any CPU is parked.

Before any modeset the tool reads the CRTC primary plane's format list and
`IN_FORMATS` blob -- the same table `drm_plane_check_pixel_format()` consults --
and refuses with the reason if XRGB8888 with the linear modifier is not there.
That turns a possible `SETCRTC: Invalid argument` into a sentence:

```
pa1qscan: primary plane 138: XRGB8888 not listed (plane 138 does not list XRGB8888)
pa1qscan: refusing the modeset: plane 138 does not list XRGB8888
```

## Who holds DRM master

`/sys/kernel/debug/dri/0/clients` is the answer on this phone, and it is not
SurfaceFlinger: `vendor.qti.hard` (the composer HAL,
`vendor.qti.hardware.display.composer`) keeps master even with SurfaceFlinger
stopped. `SET_MASTER` therefore needs the composer stopped, which turns the
panel off until the `SETCRTC` below turns it back on.

## Use

```sh
# 0. what is there (reads only, nothing is changed)
adb shell su -c '/data/local/tmp/pa1qscan'

# 0b. record the live CRTC, connector and mode while the composer still runs
adb shell su -c '/data/local/tmp/pa1qscan --plan /data/local/tmp/plan.txt'

# 1. give the display to us. SurfaceFlinger first, then the composer, which
#    is the process that actually holds master.
adb shell su -c 'setprop ctl.stop surfaceflinger'
adb shell su -c 'setprop ctl.stop vendor.qti.hardware.display.composer'

# 2. own the scanout and hold it. The log names the live mapping (pid and
#    VA) and the exact pa1qgo arguments to use. The screen goes blue.
adb shell su -c '/data/local/tmp/pa1qscan --paint 0000ff --heap <cma-heap> \
    --plan-file /data/local/tmp/plan.txt --hold >/data/local/tmp/scanout.log 2>&1 &'
adb shell su -c 'cat /data/local/tmp/scanout.log'

# if it says "no CRTC with a valid mode", pin the CRTC the composer used:
adb shell su -c '/data/local/tmp/pa1qscan --paint 0000ff --heap <cma-heap> \
    --crtc 203 --seconds 15'

# 3. jump. The module resolves the held mapping to a physical run, paints the
#    same buffer before it enters the kernel, and --kick flushes the DPU pipes
#    so the command-mode panel re-fetches it; a colour change here proves the
#    address is right. Without --kick the paint can sit unseen in memory.
adb shell su -c '/data/local/tmp/pa1qgo --image /data/local/tmp/kernel.macho \
    --adt /data/local/tmp/pa1q.adt --fb-pid <pid> --fb-va <va> \
    --fb-row <pitch> --fb-width <width> --fb-height <height> --kick --go'
```

The module refuses a mapping that is not one contiguous System RAM run, so
`--go` is never reached with a buffer XNU cannot use. If the address is already
known (for example from a kernel-side source), `--fb <PA>` still works and is
exclusive with `--fb-pid`/`--fb-va`.

If the process dies as soon as `adb shell` returns (the pty closing can send
`SIGHUP`), wrap it in `setsid`:

```sh
adb shell su -c 'setsid /data/local/tmp/pa1qscan --paint 0000ff --heap <heap> --hold \
    >/data/local/tmp/scanout.log 2>&1 < /dev/null &'
```

It only has to be alive when `pa1qgo` resolves the mapping. The module then
keeps the address space referenced until it jumps, so a signal after the
resolve cannot free the buffer; but a process that is already gone cannot be
resolved at all.

If the jump never returns (it should not), the recovery is a reboot and a
reroot, and the display has to be started again by hand:

```sh
adb shell su -c 'setprop ctl.start vendor.qti.hardware.display.composer'
adb shell su -c 'setprop ctl.start surfaceflinger'
```

`--seconds N` instead of `--hold` shows the colour for N seconds and then
exits; it is the no-jump test that the DPU really scans our buffer.

## What each result means

| output | meaning |
| --- | --- |
| `SET_MASTER: Device or resource busy` | the composer HAL still owns the display; see `clients` |
| `SETCRTC: Invalid argument` | SDE refused a linear primary plane at this mode; nothing changed |
| `no CRTC with a valid mode` | neither the CRTC nor the panel has a mode; the display is off |
| `crtc N is off; programming the panel's mode` | the composer was stopped; the panel's own timing is used |
| `plan ...: crtc N, connector M, mode ...` | the recorded values are being replayed |
| `the plan says this modeset cannot work` | the plan recorded a plane format refusal; nothing was tried |
| `the card no longer has that CRTC` | the plan predates a driver reload; record a new one with `--plan` |
| `asked for crtc N` + `no CRTC with a valid mode` | `--crtc` named a CRTC that is not there |
| `does not list XRGB8888` | the primary plane rejects the format; do not set a mode |
| `(contiguous)` + `jump with --fb ...` | `pagemap` answered; the address is usable |
| `live mapping pid N va 0x...` | `pagemap` did not answer; use `--fb-pid N --fb-va 0x...` and let the module resolve it |
| `(NOT contiguous)` | this source cannot be used; try a CMA heap |
| `PFNs hidden` | not a dead end: keep `--hold`, and pass the printed pid/VA to `pa1qgo` |

## Testing

`scanout/test.sh` runs two layers on the host, both in `test-all.sh`:

* `layout-test.c` pins every struct size and ioctl number against the
  published DRM UAPI, so a typo cannot reach the phone.
* `fake-drm.c` is an `LD_PRELOAD` test double for the card, the dma-buf heaps
  and `/proc/self/pagemap`. It drives every path of the tool without a device:
  a connected DSI panel and a live CRTC, an `unknown` connector status, a
  connector with no encoder, a scattered dumb buffer, a contiguous heap buffer
  with the exact `pa1qgo` arguments, a different base address, a missing heap,
  a busy master, hidden PFNs, a CRTC that rejects the modeset, no connector, no
  mode, a CRTC that is off with the panel's mode still advertised (the
  composer-stopped case), an unbound connector whose CRTC comes from the
  encoder mask, a primary plane that does and does not list XRGB8888, one that
  lists the format but not the linear modifier, one with no `IN_FORMATS` blob,
  a plan recorded live and replayed after the composer is stopped, a plan that
  recorded a refusal, a plan whose CRTC or connector no longer exists, an empty
  plan, a plan with no mode and a plan with a truncated mode, `--crtc`,
  `--list-heaps`, `--hold` and a bad argument.
* The fake reproduces the kernel's property contract: a caller that reuses a
  `GETCONNECTOR` reply without clearing `count_props` gets `EFAULT`. That is the
  failure the phone showed as `Bad address`, and it is asserted absent.
* The query, plan, paint, truncated-plan and oversized-resources paths run
  again under ASan/UBSan, so an out-of-bounds read in those parsers is a host
  failure, not a crash on the phone.

The fake kernel is selected with `FAKE_DRM_MODE`, `FAKE_DRM_PAGES`,
`FAKE_DRM_PA`, `FAKE_DRM_REFRESH` and `PA1Q_HEAP_DIR`; on the phone none of them are set and the
tool talks to the real kernel.

## Limits

* Nothing outside the buffer this tool allocates is written.
* The tool never touches the splash region, the window, or any partition.
* If the CRTC keeps scanning a buffer whose pages were freed, the panel shows
  whatever the allocator put there. `--hold` is what prevents that, which is
  why the jump is always made while the process is alive.
* `scanout/test.sh` checks every struct size and ioctl number against the
  published DRM UAPI on the host, so a typo cannot reach the phone.
* What this tool and the module can write, what they cannot, and what is still
  unproven is in `docs/device-risk.md`.
