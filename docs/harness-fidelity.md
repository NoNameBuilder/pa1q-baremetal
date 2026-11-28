# How close the host harness is to the phone

The question this answers is not "does QEMU emulate an SM8750" (it does not, and
it cannot). It is "when `test-all.sh` passes, how much of what the phone will do
has actually been exercised, and how much of the input was the phone's own?"

Two numbers are reported, because one number would be dishonest:

- **Inputs**: the phone's own artifacts and recorded values that the harness
  feeds the same code the phone runs.
- **Code**: line coverage of the phone-side C that can be built and run on the
  host, measured with `gcov`.

Hardware fidelity is a third thing and is listed separately. It is well below
95%, and no host change can move it.

## What is the phone's own data

| Input | Source | Status |
|---|---|---|
| Kernel image | the phone's `Image`, patched by the same `kernel/prepare.py` | exact |
| Handoff module | built against the phone's 6.6 kernel tree and `Module.symvers`; vermagic checked | exact |
| Stub and payload | the same `stub/entry.S` and payload binaries | exact |
| Kernel Mach-O | the real 19 MB image, parsed by the injector's own parser | exact |
| Memory map | the 21 `/memory` banks and 57 `reserved-memory` children the phone printed in the 2026-11-26 dry run (`window/check-map.c`) | exact |
| CPU count | 8, the phone's cores, in both QEMU guests (XNU's ADT and the Linux guest's `-smp`); the staged `pa1q.adt` still names one boot CPU, and `adtgen --cpus 8` emits the phone's split | count exact |
| Panel geometry | 1080x2340; LTPS idles at 24, 60 or 120 Hz, never an in-between rate | geometry exact; rate is a snapshot |
| Panel timing | the two modes `--plan` recorded from the phone on 2026-11-27: 120 Hz (`336349 kHz`, vtotal 2408, vfp 12, type 8) and 60 Hz (`168314 kHz`, vtotal 2410, vfp 14, type 0), both 1080x2340 with 28-pixel horizontal porches | recorded from GETCRTC; the vendor overlay agrees with the 120 Hz porches |
| DRM ids | CRTC 203, DSI connector 68 (`scanout/fake-drm.c`) | exact ids |
| Plane topology | 8 CRTCs and 12 planes, all of them `type 0` (overlay); planes 154 and 158 are bound to CRTC 203 with `fb 399`, while `GETCRTC` reports `fb 0` | recorded with `--planes` on 2026-11-27 |
| GIC and timebase | SM8750 addresses from the 13T's live tree | SoC-level |

The memory map is the important one. `pa1q_choose_window()` is run against the
phone's own bank and reserved-region list, not a synthetic shape: the 264 MiB
hole, the 76 MiB fallback, and the 32-entry-cap regression are all the live
numbers.

The phone's display driver does not expose `DRM_PLANE_TYPE_PRIMARY`: `--planes`
shows `type 0` (overlay) on all twelve planes. The format check therefore uses
the plane the composer bound to the CRTC (`GETPLANE.crtc_id`), which is the one
actually scanning, instead of guessing plane order. On the phone that is plane
154 with `fb 399`, even though `GETCRTC` reports `fb 0`. A fake mode named
`sde` reproduces that topology, and a test requires the check to reach plane
154's table through it.

The panel is LTPS, and the refresh rate the phone programs is not a single
constant. It idles at one of a few discrete rates -- 24, 60 or 120 Hz on this
phone, never an in-between value -- so an idle panel can be at 24 Hz while the
connector still advertises 120. The same phone has returned a 120 Hz mode, a
60 Hz mode, and a 24 Hz idle mode, each with its own clock, vtotal, vertical
front porch, type and name. A plan is therefore a snapshot: `--plan` has to be
run immediately before the takeover, and `--plan-file` replays that snapshot
byte for byte. Nothing interpolates a rate; a 24 Hz recording is as valid as a
120 Hz one. The 120 Hz and 60 Hz recordings are kept and replayed by tests
(`FAKE_DRM_REFRESH` picks which one the fake reports).

The staged `pa1q.adt` is still a one-CPU tree on purpose. `adtgen --cpus 8`
produces the phone's eight-core shape and the QEMU boot runs against an
eight-CPU tree, but switching the staged tree is a device-side decision that
should follow a first successful boot, not a host change.

## What QEMU models

- Eight ARMv9 CPUs under TCG, GICv3, PSCI at EL2, a PL011 console and a
  contiguous RAM. The phone's kernel and module run unmodified.
- The XNU boot names eight CPUs in its ADT (one running, seven waiting), which
  is the split the phone's tree will use; XNU parses that tree on every boot.
- The Linux module run also has eight CPUs, matching the phone's topology. The
  dry run does not park or start CPUs, so this changes the machine the module
  loads on, not a path inside the dry run; `--go` is not executed.

## What is absent, and why it caps hardware fidelity

| Block | Why it cannot be host-tested |
|---|---|
| SM8750 GIC, UART, timer | QEMU's virt machine has its own; the phone's addresses are not backed |
| Gunyah EL2 | the hypervisor and its watchdog SMC are not emulated |
| RKP / KDP / DEFEX | Samsung secure boot and kernel protections |
| Watchdog | the reset path is a phone PMIC/hypervisor behaviour |
| SDE / DPU scanout | the display controller and its format/modifier tables |
| Data cache | `dc civac` is a no-op under TCG |
| The live memblock state | the map is recorded, but the allocator's free lists are not |

These are the blocks a `--go` failure would most likely come from, so a green
host suite is not a statement about them. `docs/device-risk.md` says the same
thing per command.

## The measured code coverage

`gcov` over the host harnesses, at `-O0`, with the union of every test binary:

| File | Lines | Note |
|---|---|---|
| `window/pa1q_window.c` | 97.88% | runs in the phone kernel; layout, window choice, boot_args |
| `window/pa1q_video.c` | 98.08% | runs in the phone kernel; the framebuffer decision |
| `window/pa1q_screen.c` | 100.00% | runs in the phone kernel; the stage colour, the font drawing and its bounds |
| `adt/pa1q_adt.c` | 100.00% | host-side tree builder |
| `adt/adt.c` | 92.97% | host-side encoder; the missing lines are allocation/limit failures |
| `scanout/scanout.c` | 83.06% | host tool; the missing lines are ioctl and allocation failures |

The kernel code that runs on the phone and can be built on the host is at
**98.2% line coverage** (480 of 489 lines in the first three rows). The two
lower rows are host tools, not code that runs in the phone kernel: the ADT is
generated on the host, and `pa1qscan` is a user-space DRM tool. Their uncovered
lines are failure branches (a failed `ioctl`, a failed `malloc`) that a
fault-injecting fake could reach, not decisions the phone makes.

`injector/handoff.c` itself cannot be compiled on the host (it needs the
kernel's headers and symbols), so it has no gcov number. It is exercised by
running the **real module** against the **phone's own Image** under QEMU, which
covers the dry-run and bar paths end to end. It also covers both framebuffer
resolvers: a normal anonymous page takes `get_user_pages_remote()`, and a
`udmabuf` mapping takes `follow_pfn()` over the same `VM_PFNMAP` VMA shape the
phone's scanout has. The PFNMAP run also proves the resolved frame is kept out
of the window search, so the boot args still name it.

## The honest bottom line

- The inputs the tool consumes are the phone's own wherever a recorded value
  exists. Where no value exists, the tool refuses instead of guessing: a format
  absent from the plane's table, or no linear modifier, means no modeset; a
  stale plan id means no `SETCRTC`; and no `fb=` means no paint. A plane with no
  `IN_FORMATS` table is still tried, because that is legal.
- 98.2% of the host-testable kernel code is executed by the harness.
- Hardware fidelity is not 95%. The missing part is the SoC, the hypervisor,
  the display controller and the cache, and the only test for those is the
  phone.

The panel mode is now recorded rather than borrowed from the overlay:
`scanout/recorded/pa1q-2026-11-27.plan` holds the exact `GETCRTC` bytes the
phone returned, and a test replays them. The primary plane's `IN_FORMATS` blob
and the live memblock list can be replayed the same way once they are recorded.
Until the remaining inputs are recorded, treating the harness as "95% of the
phone" would be exactly the guess this project does not act on.
