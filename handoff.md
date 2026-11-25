# pa1q bare metal: handoff for the next agent

This file is the working brief for whoever picks up `pa1q-baremetal` while the owner and the
other agent work on OneiOS. Read it top to bottom once; then use the sections as a checklist.

The repo is `/home/signalss/oneios-s25/pa1q-baremetal` (private remote
`NoNameBuilder/pa1q-baremetal`). It is **separate** from `NoNameBuilder/OneiOS`; do not edit the
OneiOS tree, its kernel, its delivery folder or its image.

Status in one line: the EL1 stub, the window layout, the board overlay, the ADT, the first-jump test
payload and the real XNU image are host-tested and green; the handoff module has run at EL1 on the
phone and the loader's dry run passes there (window, tree, trust and framebuffer); what is left is the
owner's approval for the jump (`--go`), which the owner runs — the test payload in `payload/` is the
safer first one (section 8).

---

## 1. The owner's rules (these are not optional)

- **Never virtualize hardware.** No emulated or paravirtual GPU, no QEMU as a substitute for the
  phone. The point of this repo is XNU on the phone's own hardware. QEMU is only the stub's host
  harness inside `test-all.sh`.
- **Do not break the phone.** It is the owner's daily driver. Nothing here writes partitions, and a
  failed session is recovered by a reboot.
- **Host tests before the phone.** Run `./test-all.sh` after every change. It must stay green.
- **Do not boot QEMU to "check" a change** unless the owner asks. `test-all.sh` already runs the
  stub harness; that is the intended use.
- **No root/`su` experiments beyond the injector probe.** The only phone-side privileged action in
  scope is the `pa1qgo` rehearsal (and, later, `--go` after approval).
- **No polling or sleep loops, no Python in repo code.** Shell and C only, and event-driven waits.
- **Never `--go` without a clean rehearsal and explicit owner approval.** There is no serial
  console. If the jump goes wrong, only a hard reboot brings the phone back.
- **Push only to this repo's own remote.** Leave the OneiOS fork, its `app` submodule and its
  delivery folder alone.

## 2. The target and the load path

A **kernel-only late load**: a running Android kernel hands XNU the hardware the way iBoot does,
with no UEFI, no flash and no kexec. The phone's kernel has `CONFIG_KEXEC` off, no `/dev/mem` and no
`/proc/kcore`, so the jump is the code execution root already has: a kernel module (`pa1q_handoff`)
loaded by `pa1qgo`, which calls an EL1 stub (`stub/entry.S`). The stub leaves Linux with the MMU and
caches on, enters XNU with both off, and branches.

The first milestone is **M1: display and touch together**. A black screen is not a pass; a stub that
never ran must be distinguishable from a stub that ran and XNU died, which is why the stub paints a
blue bar over the top sixteenth of the framebuffer (through the caller's mapping; `x4 = 0` means the
caller already painted it).

## 3. Repo map

| Path | What it is |
|---|---|
| `stub/entry.S`, `stub/blob.ld`, `stub/handoff.inc` | the EL1 handoff and the `boot_args` layout |
| `harness/`, `test.sh` | an EL1 "Linux" + payload that prove the stub contract under QEMU |
| `payload/` | the first-jump test payload (blue/green/yellow bars) and its Mach-O wrapper |
| `adt/` | the pa1q Apple device tree: freestanding encoder, the board tree, a strict decoder |
| `kernel/` | `build.sh`, the pa1q XNU image, `window/check-real.sh` |
| `injector/` | the probe module, the handoff module, `pa1qgo`, `pa1qload`, `build.sh` |
| `board/` | the pa1q overlay (panel, touch, rails) from the phone's firmware, plus a `dtc` check |
| `window/` | the Mach-O window layout, `boot_args` and ADT placeholders, with host tests |
| `docs/pa1q.md` | the track: what is proven, what the phone's kernel allows, the milestones |
| `out/` | build products (not committed): `out/kernel/pa1q-kernel.macho`, `adt/out/pa1q.adt` |

## 4. What is proven (and how)

- **EL1 code execution from the root exploit** — the probe module ran at EL1 on 2026-11-24 with
  kernel read and write.
- **The stub contract under QEMU** — register ABI, `boot_args` fields, MMU/caches off at the branch,
  DAIF masked, the stack below the window, the bar painted or deliberately not painted, a stub that
  forgets to clear M/C is caught. Both the "stub paints" and "module paints" paths pass.
- **The window from the live memory map** — `pa1q_choose_window` reads the bootloader-patched
  `/memory` ranges (highest first), steps down in 2 MiB steps, and takes the range with
  `alloc_contig_range()`; `iomem` is only the fallback.
- **The ADT staged without a trust cache** — the tree names no trust, the loader passes none, and the
  layout refuses a tree that disagrees.
- **The real kernel in the window** — `window/check-real.sh` with the Sun map chooses
  `0x370000000` + 256 MiB, kernel physical base `0x370004000`, entry `0x37043d488`, `boot_args`
  `0x37130c000`, tree `0x37130d000`.
- **The board overlay** — panel `PA1_S6E3FAE_AMB616FL03` (1080x2340, 120/80/60/48/30/24/10 Hz, DSI
  command mode with DSC), touch `stm,stm_ts_spi`, haptics `cirrus,cs40l26a`, from the phone's own
  firmware; `board/check.sh --firmware` re-derives it.
- **The first jump cannot drive the wrong panel or touch** — the pa1q board (`board.toml`) now builds
  with `pagani-panel=0` and `pagani-touch=0`. The 13T's S3910 TouchComm and AA594 DCS paths share this
  board's SPI/DSI pins but not its protocols, so they stay linked (ABI, buttons) and unstarted until
  pa1q's S6E3FAE/STM drivers exist. The kernel bytes are unchanged; only the boot arguments are.
- **`./test-all.sh` green** — last run 2026-11-25 after `56b6d25`, with the real kernel and the board
  (`PA1Q_DEVICE=… PA1Q_KERNEL=out/kernel/pa1q-kernel.macho`); see
  `/home/signalss/oneios-s25/logs/pa1q-test-all-payload-2026-11-25.log`.

Not proven: XNU early boot on the phone, display, touch. The loader revision `8118457` passed the
dry run on the phone on 2026-11-25: window `0xae0c00000` + 256 MiB, entry `0xae1039488`, splash
`0xfc800000` + 45,088,768, `trust 0+0`, `fb 0xfc800000`, `go=0`, clean unload.

## 5. Current artifacts

| Artifact | Value |
|---|---|
| `out/kernel/pa1q-kernel.macho` | 18,960,768 bytes, sha256 `bee8fdcb8eac7e129c82ca49419af3e94721887e7cc25b4796a233f1cb210134`, native-only |
| `adt/out/pa1q.adt` | 10,092 bytes, no trust cache, seed fixed by `adt/test.sh` |
| `injector/pa1qgo` | 56,264 bytes, embeds `pa1q_handoff.ko` (built 2026-11-25 19:40, source `8118457`) |
| `injector/pa1q_handoff.ko` | 47,448 bytes, vermagic `6.6.144-4k-g329f9ae918a9 SMP preempt mod_unload modversions aarch64` |
| git | `56b6d25 payload: a first-jump breadcrumb that needs no XNU` (pushed; `handoff.md` untracked) |

The module's vermagic must match the phone's `uname -r`. If the phone took an OTA or the kernel
changed, rebuild the module against that kernel before the rehearsal.

## 6. Rebuild everything (host)

All of this is host-only; nothing touches the phone.

```sh
cd /home/signalss/oneios-s25/pa1q-baremetal

# 1. The whole host suite: ADT, window, board overlay, the stub under QEMU.
./test-all.sh

# 2. With the real kernel in the window (needs out/kernel/pa1q-kernel.macho):
PA1Q_KERNEL=out/kernel/pa1q-kernel.macho ./test-all.sh

# 3. The ADT (writes adt/out/pa1q.adt; no --trust):
adt/test.sh

# 4. The kernel image (needs the UniXNU tree and the device package; see kernel/build.sh):
kernel/build.sh
```

The injector modules are built against the phone's own kernel tree:

```sh
cd /home/signalss/oneios-s25/pa1q-baremetal
KERNEL_DIR=/home/signalss/pa1q-kernel/android15-6.6 \
SYMVERS=/home/signalss/pa1q-kernel/dzif-Module.symvers \
CC=/home/signalss/Android/Sdk/ndk/28.2.13676358/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android26-clang \
LD=ld.lld OBJCOPY=llvm-objcopy XXD=xxd \
./injector/build.sh
```

`build.sh` links the stub with `stub/blob.ld`, extracts `.stub` with `objcopy`, and refuses an empty
blob or an unresolved `bl` (`94000000`). It then embeds the module and the stub into `pa1qgo`.

## 7. Dry run #5: passed on the phone (2026-11-25)

This is the only step that needs the phone. It writes nothing, parks no CPU, and unloads itself.
Do not add `--go`. It passed on 2026-11-25 with the framebuffer (`fb fc800000`); the full block is in
`/home/signalss/oneios-s25/logs/pa1q-dry-run-2026-11-25.log`. Do **not** reboot first. `pa1qgo`
frees page cache and compacts memory before every load (`drop_caches=3`, `compact_memory=1`), retries
an `EBUSY`/`ENOMEM` load up to three times with another reclaim between attempts, and a rehearsal may
take a range whose pageblocks are all CMA (requesting `MIGRATE_CMA` and freeing it again leaves them
CMA, so nothing changes); a `--go` may also take a range that only touches CMA. The module reserves
only the `used` prefix (~20 MB) at the window base plus the window's last page, not the whole
256 MiB, so a phone that has been up for days is the normal case. The old "reboot before a rehearsal"
advice described the build that pinned the whole window in vmalloc; `224d416` removed that.

```sh
# Push the three files (pa1qgo carries the module):
adb push injector/pa1qgo /data/local/tmp/
adb push out/kernel/pa1q-kernel.macho /data/local/tmp/kernel.macho
adb push adt/out/pa1q.adt /data/local/tmp/pa1q.adt

# 1. The module must match this kernel:
adb shell uname -r        # expect 6.6.144-4k-g329f9ae918a9

# 2. The rehearsal (nothing written):
adb shell su -c '/data/local/tmp/pa1qgo --image /data/local/tmp/kernel.macho --adt /data/local/tmp/pa1q.adt'

# 3. Read the module's lines, then unload:
adb shell su -c 'dmesg | grep pa1q'
adb shell su -c 'rmmod pa1q_handoff'
```

The passing output (the exact window base depends on what the live map offers; this run used the
`980000000..b00000000` bank):

```
pa1q: splash region fc800000+45088768 from the tree
pa1q: window candidate af0000000 size 268435456 used 19972096, DRAM 81960000..b00000000
pa1q: window ae0c00000 taken from 980000000..b00000000 after 123 probes
pa1q: kernel image 18960768 bytes, entry ae1039488
pa1q: window ae0c00000+268435456, args ae1f08000, tree ae1f09000+10092, used 19972096
pa1q: handoff entry ae1039488, device tree fffffff00830d000, trust 0+0, fb fc800000
pa1q: go=0: 19972096 bytes were available, nothing written, no CPU parked
pa1qgo: module loaded; see dmesg, then rmmod it
```

`rmmod` then logs `pa1q: handoff module unloaded`.

What "pass" means: the `window ... taken from ... after N probes` line, `trust 0+0`, a nonzero `fb`,
`go=0`, and a clean unload. If it fails, send the failing `pa1q:` line; do **not** retry with `--go`.

The rehearsal is also the last chance to catch a stale module: a vermagic mismatch fails at load
with "version magic ... should be ...". Rebuild against the phone's kernel in that case.

## 8. After the rehearsal

1. The owner decides whether to approve `--go`. Do not ask twice, and never run it yourself.
2. With approval: the same command plus `--go`. The phone becomes XNU's; only a hard reboot returns
   it. Watch for the blue bar (the stub ran) and then the UART.
3. M1 is display **and** touch together. Work on the pa1q board package (`kernel/`, `board/`), the
   ADT display/touch nodes and the framebuffer path, with host tests, while the phone is available.

Useful host work that does not need the phone: keep `test-all.sh` green, review the `--go` path in
`injector/handoff.c` (CPU parking, window write, stub call), and extend the board/ADT checks for the
panel and touch nodes.

### The safer first `--go`: the test payload

`payload/` is a 228-byte position-independent payload that the layout puts in the window. It paints a
green bar in the middle of the panel through `boot_args`' `Video` block, checks EL1, M/C/I and DAIF,
paints a yellow bar after it, and halts. With the module's blue bar over the top sixteenth:

- blue only: the module ran and painted, the branch did not reach the payload;
- blue + green: the load path worked, the contract check did not;
- blue + green + yellow: rung 4 passed.

Build and host-check it with `./payload/test.sh` (part of `./test-all.sh`). The owner's command, after
approval and the rehearsal, is:

```sh
adb push payload/out/pa1q-test.macho /data/local/tmp/payload.macho
adb shell su -c '/data/local/tmp/pa1qgo --image /data/local/tmp/payload.macho \
    --adt /data/local/tmp/pa1q.adt --go'
```

The payload halts forever; hold Power to bring the phone back. Do this before the XNU image: a jump
that stops here is a load-path bug, not a kernel bug, and the bars say which.

## 9. Hard-won details (do not relearn these)

- **Module parameters are space-separated.** The kernel does not split on commas. `params.h` and
  `test-params.c` enforce it.
- **The ADT is staged without `--trust`.** There is no real trust cache for a native-only build; the
  loader passes no trust bytes, and the layout refuses a tree that names one.
- **The window is chosen from the live `/memory`, not from `iomem`.** Highest range first, 2 MiB
  steps, 256 MiB, `alloc_contig_range()` over the layout bytes + stub page + 64 KiB below; step down
  on failure. `iomem` is only the fallback.
- **physBase must agree with virtBase below 2 MiB.** XNU's bootstrap page tables (`start.s`,
  `create_l2_block_entries`) map the kernel with 2 MiB block entries; an entry carries only the
  physical address above bit 20, and the low 21 bits of the virtual address index the block. This
  kernel links at `0xfffffff007004000` (offset `0x4000`), so an aligned `physBase` would map KVA
  `virtBase` to `physBase + 0x4000` — 16 KiB past the copied code. The first wet run rebooted exactly
  there (dry-run window `0xae0c00000`, offset 0). The layout now keeps the window 2 MiB aligned and
  puts the kernel `virtBase & (2 MiB-1)` bytes into it, leaving the padding below the kernel unused;
  `boot_args.memSize` starts at physBase. That is also the only placement that fits: the free 256 MiB
  block the phone hands out starts exactly on a 2 MiB boundary, so an offset window base would need
  16 KiB more than the block has.
- **`TCR.T0SZ` and `TTBR0` are written inside `enter.S` in `machine_kexec` order.** Do not reorder.
- **The stub blob is linked with `stub/blob.ld`, then `objcopy --only-section=.stub`.** An empty blob
  or a `94000000` word (an unresolved `bl .+0`) is refused.
- **The framebuffer comes from `/reserved-memory/splash_region` (label `cont_splash_region`).** The
  node name and its label differ on this firmware; match either. Geometry defaults to 1080x2340@32.
  A splash region that overlaps the window is dropped, not painted over.
- **No kexec, no `/dev/mem`.** The phone's kernel does not have them.
- **QEMU does not model the data cache.** `dc civac` is a no-op there; the "window was cleaned" check
  is trivial in the harness and real only on the phone.
- **The kernel is native-only (`--skip-prelink`).** Do not rebuild it into a hosted OneiOS kernel;
  the OneiOS image's `kernel.kc c23cabec9223` must stay valid.

## 10. What not to do

- Do not run `--go` without a clean rehearsal and the owner's explicit approval.
- Do not edit `NoNameBuilder/OneiOS`, its `app` submodule, its kernel or its delivery folder.
- Do not add QEMU, emulation or a virtual GPU to make progress.
- Do not pull live `/proc/device-tree` data from a phone for facts the firmware dump already has;
  `board/check.sh --firmware` and the vendor_boot DT are the source.
- Do not leave the phone with a taken range or a loaded module: always `rmmod pa1q_handoff` after the
  rehearsal.

## 11. Where things are

- Repo: `/home/signalss/oneios-s25/pa1q-baremetal`
- Phone kernel tree: `/home/signalss/pa1q-kernel/android15-6.6` (6.6.144, `modules_prepare` done)
- Symvers used for the current module: `/home/signalss/pa1q-kernel/dzif-Module.symvers`
- Logs: `/home/signalss/oneios-s25/logs/` (`pa1q-test-all-payload-2026-11-25.log` is the last green host
  run; `pa1q-dry-run-2026-11-25.log` is the passing phone rehearsal)
- OneiOS (not yours): `/home/signalss/oneios-s25/OneiOS`, delivery
  `/home/signalss/oneios-delivery`
