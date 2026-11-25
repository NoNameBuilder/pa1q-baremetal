# pa1q bare metal: XNU on the SM-S931B's own hardware

> **Status: scoping and host-side bring-up. Nothing in this file has run on the phone; no boot has been
> attempted.** The hosted session
> ([s25.md](https://github.com/NoNameBuilder/OneiOS/blob/main/docs/s25.md)) is still the one that reaches
> SpringBoard, and it stays the daily driver until this track reaches M3. The owner's call (2026-11-24):
> bare-metal XNU, by a **kernel-only late load** — no UEFI, no fastboot, no partition writes, and a reboot is
> the way back to One UI.
>
> This repository is the bare-metal track on its own; the hosted port (the S25 and S24 Ultra trees) stays in
> [NoNameBuilder/OneiOS](https://github.com/NoNameBuilder/OneiOS) and is not touched from here.

## 1. The model

XNU does not need UEFI. Apple's own boot chain is not UEFI either: iBoot hands the kernel a device tree, a memory
map and boot arguments, and `PE_state` is built from that. UniXNU needs a UEFI environment because it is a generic
loader for phones that have one; a kernel-only load can hand XNU the same three things directly, which is closer to
iBoot than UniXNU is [I].

What the phone-side loader must therefore provide, and nothing else:

| Thing | For XNU |
|---|---|
| Entry | EL1, MMU off, D-cache off, one core running; the other seven parked (PSCI `CPU_OFF`, or spinning on a known address) |
| Memory | one contiguous window XNU owns (Pagani runs a full system in 4 GiB), and the rest of RAM described as reserved so XNU never touches Android's remains |
| Device tree | an FDT in Apple's shape, built from the phone's own DT plus the board overlay — the same tree `runtime/loader/src/machine.rs` in NoNameBuilder/OneiOS already emits for the hosted board, so that code is the seed |
| Boot args | `-v`, `debug=`, `serial=` as today |
| Console | none from the firmware: the first output is the panel (M1) or the GENI debug UART (`0x894000`, below) as the fallback |
| Return | nothing. The image lives in RAM, no flash is written, a power cycle brings One UI back |

There is no boot service, no runtime service and no GOP to emulate, because XNU never had them: everything the
kernel needs is in the tree and in the memory map. That is also why the payload can be load-path agnostic — a raw
arm64 `Image`, the FDT and the arguments at a fixed offset, whatever gets them into RAM.

## 2. What is already proven on SM8750

This is not a from-zero port any more. The kernel, the drivers and the GPU have public, device-verified results on
this SoC:

| Work | SoC / board | State |
|---|---|---|
| `IssacL04/UniXNU-Pagani_SM8750` (OnePlus 13T) | SM8750 | build 63: **system startup and touch confirmed on the phone**, 8 of 8 CPUs, 4 GiB, read-only UFS root; `fastboot boot`, no flash. Display and input `device-verified`, storage `host-verified`; GPU, network and audio still `planned` |
| `RigoLigoRLC/unixnu-sm-t733` (Galaxy Tab S7 FE) | SM7325, Samsung | desktop, touch, keys, brightness, shutdown, USB diagnostics, persistent Data, Adreno6xx through `AdrenoMetal`; its catalog record is marked invalid for a components/area mismatch, not for a boot result |
| `superboyyy/hakios-arm64e-dada` (Xiaomi 15) | SM8750 | iOS 26 arm64e on `xnu-12377.121.6` (our kernel line): home screen, touch, flash read/write, **Adreno 830 Metal** via metal2vulkan → Turnip → their kernel driver, speaker, battery, Bluetooth; Wi-Fi firmware flaky; camera and modem "not started" |
| `iola1999/hackios-redmi-k90-annibale` (Redmi K90) | SM8750 | iOS 26.6.2 at 120 Hz, Adreno 830 Metal, Wi-Fi + Bluetooth, UFS dual boot; roughly 90–100 fps on home-screen swipes |

Two of those four boot through UEFI (dada, annibale), which is the part this phone does not have. What transfers is
the part that matters: the SM8750 platform layer, the panel/touch/UFS drivers, and the A830 GPU path.

## 3. What this tree already vendors

`external/` holds the pieces, so this is assembly rather than a rewrite:

- `UniXNU/`, `Droid-VM-UniXNU/` — the build system and the device catalog the boards above are written against
  (schema 2: profiles → SoC layer → board).
- `NativeMobileDisplay/`, `NativeHidInput/`, `QcomGeniSpi` users — display and touch for a Qualcomm panel.
- `AdrenoPM4/`, `ArmSmmu4K/`, `NativeAdreno/`, `NativeMetal/`, `metal2vulkan/`, `mesa-droidvm/`,
  `virglrenderer/` — the Adreno command stream, the SMMU, Metal and its Vulkan translation.
- `userland/metal/patches/metal2vulkan/` — the dada patches, rebased on our pin (s25.md, "Metal translation").

The hosted kernel is built by `kernel/` with the same patch series and `XnuPrelink`; a bare-metal board takes the
same kernel and replaces only the platform layer.

## 4. The phone's own numbers

Read from the phone's `vendor_boot.img` (the dump's `firmware/extracted/vendor_boot.img.lz4`): its DTB section is a
concatenation of **19** base trees, one per Qualcomm SoC this GKI build ships (Kera, KeraP, Sun, SunP, Tuna), and the
bootloader picks one by `qcom,msm-id`. The SM8750 is **Sun**, `0x26a`. The dump's `scratch_czf1/dtb_main.dtb` is the
*Kera* entry (`0x2db`), not this phone's base — the numbers below are from `dtb_9` ("Sun SoC"), converted with
`dtc -I dtb -O dts`:

| What | Value in the phone's DT |
|---|---|
| Root | `model = "Qualcomm Technologies, Inc. Sun SoC"`, `compatible = "qcom,sun"`, `qcom,msm-id = <0x26a 0x10000>` (v2: `0x26a 0x20000`) |
| CPUs | 8 × `arm,armv8`, `enable-method = "psci"`, capacities 0x700 × 6 and 0x766 × 2 (the Oryon rule already plans 2 E + 6 P vCPUs, s25.md) |
| Interrupts | GICv3 `0x16000000` + redistributors `0x16080000` (2 MiB), ITS `0x16040000`; arch timer at 19.2 MHz |
| Storage | `ufshc@1d84000` (`qcom,ufshc`), PHY `0x1d80000` |
| Console fallback | `/aliases/serial0` = `qup_uart@a9c000`, `qcom,geni-debug-uart`, `stdout-path = "serial0:115200n8"` |
| PMIC | SPMI `0xc42d000` with `pm8550`, `pmxr2230`, `pm8550vs` (GDSCs included) |
| Remote processors | adsp, cdsp, mss and wpss as `qcom,sun-*-pas` nodes |

Board facts the base DT does not carry, from the port record (docs/forks.md and s25.md): panel
`PA1_S6E3FAE_AMB616FL03` (Samsung S6E3FAE, 1080x2340, seven modes 120/80/60/48/30/24/10 Hz, DSI **command mode with
DSC**), touch `stm,stm_ts_spi` (`samsung,ss_touch`), haptics `cirrus,cs40l26a`.

**The board overlay is measured, not guessed.** The `dtbo` partition is not in the dump, but it is not needed: the Sun
*graphics* DTB in `partitions/vm-bootsys_a` carries the panel, touch and rail nodes for this board, and that partition
*is* in the dump. `board/pa1q-overlay.dts` holds them, extracted verbatim, and
`board/check.sh --firmware` re-reads the partition and proves they still match. Measured: panel
`PA1_S6E3FAE_AMB616FL03` (Samsung S6E3FAE, AMB616FL03), 1080x2340 (`0x438` x `0x924`), seven mode nodes
120/80/60/48/30/24/10 Hz, DSI **command mode with DSC** (2 encoders, 540-pixel x 60-row slices, `rgb_swap_rgb`, 30
bpp), reset `&tlmm 98 0`; touch `stm_spi` on QUPv3 SE4 `spi@a90000` with CS gpio 51, irq gpio 162, reset gpio 161,
4096x4096; rails vddio 1.8 V, vdd 1.0-1.1 V, vci 3.0 V, tvdd 1.8 V. So the board file no longer waits on a live
`/proc/device-tree` pull.

## 5. How we will know it boots

A harness cannot answer this. The only thing that proves a boot is a boot, on the phone, with the image
that would ship. Everything green in this repository today is evidence about *parts*, and saying which part
each proves is the point of this section.

**It has not booted. Not once, not even to a bar on the screen.** The first kernel built for this board
now exists: the `pa1q` board package (device repository `d6ae11d`) builds `kernel.macho` on the 13T's
`ipados-17.7.11-21H461` line, and `kernel/build.sh` reproduces it (`unixnu build kernel --skip-prelink`).
It is 18,960,768 bytes in 10 segments, base `0xfffffff007004000`, entry `0xfffffff00743d488`; it is
native-only, so it has the platform, display, panel and touch drivers as kernel archives and none of
Apple's prelinked kexts (no root filesystem yet). The pa1q board leaves the 13T's panel and touch
drivers linked but not started (`pagani-panel=0`, `pagani-touch=0`): the transport pins coincide, the
protocols do not (S6E3FAE and STM FTS here), and the first jump uses only `NativeLegacyDisplay` over
the bootloader's scanout. `window/check-real.sh` lays it out against a real tree:
window `0x370000000`…`0x380000000`, 19,988,480 bytes used, the entry at `0x37043d488`. A rebuild is the same
image except 49 words that carry the build clock (two links fourteen hours apart differed only there), so
the sha256 names a build and the size, segments and entry are the invariants.

It still has not run on the phone, which is the only thing that counts. The Apple device tree also exists:
`adt/` encodes it and a host decoder reads every byte back. There is now an image worth running; there has
been no run.

The ladder, bottom to top. Each rung is only allowed to claim what it actually tests:

| Rung | State | Proves | Does **not** prove |
|---|---|---|---|
| Host: the stub under QEMU (`test.sh`) | green | `x0`-`x5`, the 0x480 `boot_args` (including the `Video` block, `TopOfKernelData` and the tree/length pair), the branch, M/C off and DAIF masked at the payload (the host enters with interrupts open), a 16-byte stack outside the window, the payload's entry inside the window, the window flushed before the jump, both caller styles (the stub paints; the module paints and passes `x4 = 0`), and that forgetting M, C, the DAIF mask or the `x4 = 0` guard fails loudly | anything about SM8750. QEMU does not model the D-cache (the clean is a no-op there), the GIC, the timers, or the panel |
| Host: the window and ADT layout (`window/test.sh`) | green | the Mach-O parse, segment placement, `boot_args` bytes, ramdisk/trust/DRAM placeholder rewrites, six rejections (wrong cputype, overlap, unaligned entry, a trust cache the ADT does not name, an unaligned window, a length that would wrap), the window choice (top of RAM first, past each excluded range), and the framebuffer decision: panel defaults, a short stride, a region too small for one frame, and a frame that would land in the window or on the stub's stack | that the tree describes *this* phone — the layout only rewrites a tree it is handed |
| Host: the real kernel and tree (`window/check-real.sh`) | green | the linked `kernel.macho` parses into 10 segments, the chosen window `0x370000000`…`0x380000000` misses every reserved region of the Sun tree, the kernel sits at `0x370004000` with the block mapping's low bits equal to `virtBase`, and the image, `boot_args` and ADT fit in 19,988,480 bytes of it (no trust cache: the staged tree names none) | that the phone's DRAM is where the firmware map says, or that the chosen top of RAM is free of live DMA at the moment of the jump |
| Host: the pa1q Apple DT (`adt/test.sh`) | green | the encoder emits the shape the 13T booted with, carrying this board's identity and SM8750's GIC, timer and boot CPU; the strict decoder reads all eleven nodes and every property back; the window's `pa1q_scan_adt` finds the placeholders; property padding is deterministic; bad windows, duplicate names, a 32-byte name and a sabotaged GIC all fail | that XNU accepts the tree on this phone. No XNU has read it yet |
| Host: the board overlay (`board/check.sh`) | green | the panel, touch and rail numbers are the ones in the phone's own firmware | that the panel lights. A correct DT entry is not a driver |
| Phone: EL1 code execution (`injector/`) | **reported** | our module passed the loader, its `init_module` ran at EL1, and it read and wrote kernel memory | that the handoff stub can be called from it, that the other CPUs can be parked, or anything about display. It touches no hardware |
| Host: the first-jump payload (`payload/`) | green | the payload is a one-segment arm64 Mach-O with its entry at the segment's first byte; the same `pa1q_layout()` places it at the window base, its args after it and its code at the entry; no unresolved branch and no copy of the link address (it is position independent) | that the paint reaches the phone's panel, or that the stub contract holds outside QEMU |
| Phone: stub + a payload that paints the panel and halts | **not run** | the exploit's code execution reached the stub; the stub ran at EL1 with Linux's MMU on and then off; the jump into the window worked; the framebuffer address is right; the phone survives the handoff long enough to draw | that XNU starts. This is the first rung that is about the phone at all |
| Phone: XNU, early boot with the UART | **not run** | the kernel entry, `boot_args` parsing, the platform layer, GIC and timer bring-up | display or touch |
| Phone: M1 (display and touch) | **not run** | the first boot the owner asked for | anything past a probe screen |

Rung 4 is the important one, and it is cheap: the stub already paints a blue bar over the top sixteenth of
the framebuffer before it branches (that is why a black screen and a stub that never ran look different). It
needs the injector and the bootloader's scanout, which the module now finds itself in the live tree
(`/reserved-memory/splash_region`, labelled `cont_splash_region`, the node the vendor's `sde` driver maps
for continuous splash) and paints through a write-combining mapping; `--fb` still forces an address. If it
draws, the whole load path is real. If it does not, nothing above it matters yet.

The payload for rung 4 is in `payload/`: it paints a green bar in the middle of the panel through
`boot_args`' `Video` block, checks EL1, M/C/I and DAIF, paints a yellow bar beside it and halts. Blue
alone means the module painted but the branch did not reach the payload; blue and green mean the load
path worked and only the contract check failed; all three mean the first phone rung passed. It is
position independent, and `payload/test.sh` puts it through the same layout the injector calls.

**The blind spot after Linux is gone.** There is no `printk` anymore. The GENI debug UART (`0x894000`,
`serial0:115200n8`) is the only real log, and only if its pinmux is still what the bootloader left; otherwise
the panel is the console, which is why the bar comes before the kernel. A bare-metal hang that produces
nothing on either is the hard case, and the way to avoid it is to make rung 4 work before rung 5 is tried.

**What the other SM8750 ports do and do not lend.** Pagani's OnePlus 13T reached system startup and touch on
SM8750 with this kernel line — but through `fastboot boot`, which this phone does not have, and on a
different board with a different panel and touch controller. dada and annibale boot through UEFI, which this
phone also does not have. So the SoC layer is proven *somewhere*; it is not proven *here*, and none of them
proves our load path.

**What would change the answer fastest:** the bar on this phone's panel. Until that happens, "it will boot"
is a design argument, not a result, and this file will keep saying so.

## 6. Milestones

| Milestone | Where | Done when |
|---|---|---|
| **M0** — board and payload on the host | PC only | a `pa1q` board on the SM8750 layer builds a kernel and a payload; every measured input is in the board file; the Apple DT it emits has the panel, GIC, timer, UFS and memory window, and a host check reads it back |
| **M1** — first boot: display and touch | phone, one boot | `-v` output on the panel **and** taps land on the probe screen, no panic, ten minutes stable. The owner's bar for a first boot is both, not one ("the bare minimum for first boot is touch and display working") |
| **M2** — keys and brightness | phone | volume/power keys report, brightness follows the panel |
| **M3** — UFS root and Data | phone | SpringBoard's home screen on a real root. From here this track can replace the hosted session |
| **M4** — GPU | phone | Adreno 830 through `AdrenoPM4` + `ArmSmmu4K` + `NativeAdreno` + metal2vulkan; 120 Hz, no frame over budget |
| **M5** — the rest | phone | audio (WCD9385/WSA8835), Bluetooth and Wi-Fi (WCN7850), camera, cellular last |

**M0 is done on the host.** The Apple DT half is in `adt/`: it emits the 13T's proven shape with this board's
identity and SM8750's GIC, timer and boot CPU, and a strict host decoder reads it back. The kernel half is the
`pa1q` board package (device repository `d6ae11d`): it builds `kernel.macho` on the 13T's kernel line with the
platform, display, panel and touch drivers, and `kernel/build.sh` reproduces it; `window/check-real.sh` lays
that image in the window and prints the addresses the module needs. The board starts only the display and
the buttons; the 13T panel and touch drivers are linked for their ABI and left off until pa1q's own S6E3FAE
panel and STM touch drivers exist. Nothing about M0 needs the phone, and nothing in M0 is a boot.

Each milestone is its own boot, and each boot ends in a power cycle, not a flash.

## 7. Limits, stated plainly

- **Cellular** is not done on any SM8750 XNU port. The modem is a remoteproc (`mss@04080000`) that Android brings
  up with PIL and then speaks QMI to; that has to be reimplemented before a call is possible.
- **Camera** is "not started" on every SM8750 port found.
- **GPU after Linux dies:** kgsl's firmware load and the zap handshake live in the Android kernel today. They have
  to be reimplemented, and the dada/annibale A830 work is the reference, but their code is not ours.
- **App Store / Apple ID** needs the Secure Enclave. No non-Apple port has it, and the hosted model does not either.
- **Thermals and battery:** 8 cores and an Adreno at 120 Hz with no Android thermal daemon is a phone that gets hot.
- **The load path is measured, and it is not `kexec`.** The phone's own `vmlinux.elf` carries its config
  (`IKCONFIG`): `CONFIG_KEXEC` and `CONFIG_KEXEC_FILE` are not set, so `kexec_load` returns `ENOSYS` and no module
  can add `machine_kexec` — the reboot-into-a-new-kernel machinery is not compiled in. `CONFIG_DEVMEM` and
  `CONFIG_PROC_KCORE` are not set either, so userspace has no window onto physical memory. What is set: `MODULES=y`
  with `MODULE_SIG_FORCE=n` (and `is_module_sig_enforced()` returns 0), but `MODULE_SIG_PROTECT=y` and Samsung's
  DEFEX sit in front of `init_module`/`finit_module` (`defex_syscall_enter`, its file-tailer check). That
  question was answered on the phone on 2026-11-24: the owner's verdict is that a module we built ran its
  `init_module` at EL1. It is the one in `injector/`, built against `android15-6.6` with the phone's own
  `__versions` CRCs and a `struct module` layout identical to the phone's BTF. It printed to dmesg, read and
  wrote kernel memory, and unloaded; it touched no hardware.

  The path that needs none of that is the code execution the exploit root already has: the jump is a **stub** that
  runs at EL1 with Linux's MMU on, parks the other seven CPUs, cleans the window, turns the MMU and caches off, and
  branches to the payload. What it hands over is not a guess — it is the ABI XNU already takes (measured from
  Pagani's loader, which is the only SM8750 loader that has booted): `x0` = boot args, `x1` = entry, `x2` = window,
  `x3` = window size, `x4` = framebuffer (0 for none), `x5` = its bytes; a 0x480-byte `boot_args` (revision and
  version 2, video at 0x28, device tree at 0x60, command line at 0x6c, `MemorySizeActual` at 0x478); a 256 MiB,
  2 MiB-aligned window (the ADT may raise the size) holding the kernel `virtBase & (2 MiB-1)` bytes in (the
  padding below it is unused, so XNU's block mapping can put `virtBase` exactly on `physBase`), then the args,
  the ADT, the ramdisk and the trust cache. Pagani reaches that point from UEFI at EL2;
  this phone reaches it from Linux at EL1, which is the normal XNU entry. The stub is the first thing to write and
  the only piece with no prior art on this phone.

## 8. Where the work starts

0. The stub and its harness are in this repository (`test.sh`): a small EL1 host with the MMU and
   the caches on calls the stub, the stub drops both and branches into a payload that checks the ABI,
   the window and the breadcrumb under QEMU. The register and `boot_args` contract it pins down is the
   one the injector and the real payload both use.
1. The board overlay is in `board/` (`pa1q-overlay.dts`), with `check.sh` to compile it and
   re-derive its panel facts from the dump's `partitions/vm-bootsys_a`. It already has the panel,
   touch and rails; what the base tree adds is the SoC. No live phone pull is needed.
2. Fetch and pin the SM8750 layer and the Pagani board as the base (`external/UniXNU`, schema 2), and write the
   `pa1q` board over it: SoC `sm8750`, 1080x2340 panel, `stm,stm_ts_spi`, UFS LUNs, the memory window.
3. The ADT generator is in `adt/`: `adt.c` writes Apple's flat tree, `pa1q_adt.c` is this board's tree
   (the 13T's measured shape, SM8750's GIC and timer, this board's identity), and `adt/test.sh` decodes the
   bytes back and runs the failure cases. It is C with no libc, so the injector can call it on the window.
4. Build the kernel and payload on the host (`kernel/build.sh`, the `pa1q` board package over the 13T's
   kernel line); check the emitted DT and the ADT against the numbers above. Done: the image exists and
   `window/check-real.sh` lays it in the window.
5. The bar on the phone: the stub with a real framebuffer and a payload that halts (section 5, rung 4). The
   handoff module in `injector/` copies the window, reserves the range, parks the CPUs and calls the stub;
   the payload is `payload/out/pa1q-test.macho` (green and yellow bars, `payload/README.md`), and what is
   left is the rehearsal on the phone (`pa1qgo --image kernel.macho --adt pa1q.adt`, no `--go`), then the
   owner's approval and the same command with `--go` and the test payload.
6. Then XNU, early boot over the UART, and M1 (display and touch).
