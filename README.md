# pa1q bare metal: XNU on the SM-S931B's own hardware

This repository is the bare-metal track for the Galaxy S25 (SM-S931B, `pa1q`, SM8750). The hosted port
(XNU under Android's kernel) stays in [NoNameBuilder/OneiOS](https://github.com/NoNameBuilder/OneiOS);
nothing here touches that tree or the phone's partitions.

The target is a **kernel-only late load**: a running Android kernel hands XNU the hardware directly,
the way iBoot does, with no UEFI and no flash. A reboot is the way back to One UI. The scope and the
measured load path are in [docs/pa1q.md](docs/pa1q.md).

```sh
./test-all.sh     # window layout, board overlay, and the EL1 stub under QEMU
```

## What is here

| Path | What it is |
|---|---|
| `stub/entry.S` | the EL1 handoff: leaves Linux with the MMU and caches on, enters XNU with both off |
| `harness/`, `test.sh` | an EL1 "Linux" and a payload that prove the stub's register and `boot_args` contract under QEMU |
| `board/` | the pa1q overlay (panel, touch, rails) measured from the phone's own firmware, and a `dtc` check |
| `window/` | the Mach-O window layout, `boot_args` and ADT placeholders, with a host test |
| `docs/pa1q.md` | the track: what is proven, what the phone's kernel allows, the milestones |

## The stub contract

`stub/entry.S` is the code that leaves the running Android kernel and enters an XNU-shaped payload at
EL1 with the MMU and the caches off. It is the one piece with no prior art on this phone: Pagani reaches
the same point from UEFI at EL2, and this phone has no UEFI and reaches it from Linux at EL1.

It is not a kexec. The phone's own kernel has `CONFIG_KEXEC` off, no `/dev/mem` and no `/proc/kcore`
(measured in `docs/pa1q.md`), so the jump is whatever code execution the root already has: a module
that calls it, or an arbitrary-write injector that jumps to it.

| Register | Meaning |
|---|---|
| `x0` | `boot_args`, physical |
| `x1` | payload entry, physical |
| `x2` | the window the payload owns, physical |
| `x3` | its size in bytes |
| `x4` | framebuffer, physical (0 for none) |
| `x5` | framebuffer bytes |

At the branch: EL1, `SCTLR_EL1` M/C/I clear, DAIF masked, one core running. Only `x0` is meaningful to
XNU. `boot_args` is the Darwin 23+ ABI (`stub/handoff.inc`): 0x480 bytes, revision and version 2, the
video at 0x28, the ADT at 0x60, the command line at 0x6c, `MemorySizeActual` at 0x478.

The caller must have parked the other CPUs, quiesced the DMA masters that write memory (the display's
scanout and UFS are the two that matter), copied the payload, the args, the ADT, the ramdisk and the
trust cache into the window, and flushed the blob's own code out of the D-cache if it wrote it with the
MMU on (a module's text is already coherent).

The stub masks interrupts, paints a blue bar over the top sixteenth of the framebuffer (so a black
screen is distinguishable from a stub that never ran), cleans the bar and the window to the point of
coherency, invalidates the I-cache, clears M/C/I and branches. Pass `x4 = 0` if the framebuffer is
mapped Device: cache maintenance on Device memory is UNPREDICTABLE.

## The stub harness

`test.sh` builds one image with five islands: a host at 0x40000000 (an EL1 "Linux" that turns the MMU
and the caches on, identity-maps RAM and the UART, builds `boot_args`, writes a magic into the window
with the caches on, and calls the stub exactly as a module would), a fake framebuffer at 0x47000000,
the payload in the window at 0x48000000, the args and the magic after it, and the stub at 0x49000000.
The payload checks the exception level, that M/C/I are clear, every `boot_args` field it will rely on,
the magic and the bar, then switches QEMU off.

What it proves: the register ABI, the `boot_args` layout, the branch, that the payload runs with the
MMU off and can still use a device the host left initialized, and that a stub which forgets to clear M
or C is caught — comment either `bic` out and the payload names the failure.

What it cannot prove: QEMU does not model the data cache, so `dc civac` is a no-op there and the
"window was cleaned" check passes trivially. On the phone that clean is what makes the check true.

## The board

`board/pa1q-overlay.dts` is the part of the board the Sun base tree does not carry: the panel
(`PA1_S6E3FAE_AMB616FL03`, 1080x2340, seven modes 120/80/60/48/30/24/10 Hz, DSI command mode with DSC),
the touch controller (`stm_spi` on QUPv3 SE4) and the four DSI rails. It is extracted from the phone's
own firmware, not the port record, and `board/check.sh --firmware` re-reads the partition and proves it.
See [board/README.md](board/README.md).

## The window

`window/pa1q_window.c` is the bytes an injector puts in RAM: it parses the arm64 Mach-O the way Pagani's
`DarwinBoot.c` does, lays the segments at `window + (vmaddr - base)`, puts `boot_args` 16 KiB after them,
the ADT one page later, then the ramdisk and the trust cache, and fills every `boot_args` field and ADT
placeholder. `window/test.sh` builds a synthetic Mach-O and ADT, runs the same function, and checks
every byte — plus four bad images that must be rejected by name.

## Still to come

- **The injector.** A module calling the stub, or the R/W path that writes it and jumps. Both use the
  same stub; the difference is how the window is allocated and who parks the CPUs.
- **The ADT generator.** The window lays out an ADT it is given; the tree XNU reads (Apple's flat
  format) still has to be generated from the board's DTS.
- **The display and touch drivers** on the kernel side, which is the first boot's bar (both, not one).
