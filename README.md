# pa1q bare metal: XNU on the SM-S931B's own hardware

This repository is the bare-metal track for the Galaxy S25 (SM-S931B, `pa1q`, SM8750). The hosted port
(XNU under Android's kernel) stays in [NoNameBuilder/OneiOS](https://github.com/NoNameBuilder/OneiOS);
nothing here touches that tree or the phone's partitions.

The target is a **kernel-only late load**: a running Android kernel hands XNU the hardware directly,
the way iBoot does, with no UEFI and no flash. A reboot is the way back to One UI. The scope and the
measured load path are in [docs/pa1q.md](docs/pa1q.md).

```sh
./test-all.sh     # ADT, window layout, board overlay, and the EL1 stub under QEMU
```

## What is here

| Path | What it is |
|---|---|
| `stub/entry.S` | the EL1 handoff: leaves Linux with the MMU and caches on, enters XNU with both off |
| `harness/`, `test.sh` | an EL1 "Linux" and a payload that prove the stub's register and `boot_args` contract under QEMU |
| `adt/` | the pa1q Apple device tree: a freestanding C encoder, this board's tree, and a strict host decoder |
| `injector/` | the module that proved our code runs at EL1 on the phone, and the loader that stages it |
| `board/` | the pa1q overlay (panel, touch, rails) measured from the phone's own firmware, and a `dtc` check |
| `window/` | the Mach-O window layout, `boot_args` and ADT placeholders, with a host test |
| `docs/pa1q.md` | the track: what is proven, what the phone's kernel allows, the milestones |

## The stub contract

`stub/entry.S` is the code that leaves the running Android kernel and enters an XNU-shaped payload at
EL1 with the MMU and the caches off. It is the one piece with no prior art on this phone: Pagani reaches
the same point from UEFI at EL2, and this phone has no UEFI and reaches it from Linux at EL1.

It is not a kexec. The phone's own kernel has `CONFIG_KEXEC` off, no `/dev/mem` and no `/proc/kcore`
(measured in `docs/pa1q.md`), so the jump is the code execution the root already has. That is now a
module: `injector/` is loaded on the phone and has run at EL1, with kernel read and write.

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

`pa1q_choose_window` picks the window itself: the highest 2 MiB-aligned 256 MiB below the end of DRAM,
stepping down past a short exclude list. `window/check-real.sh KERNEL ADT` runs the real kernel and the
real tree through the same code, with the Sun map from the firmware (DRAM `0x80000000` to 14 GiB) and its
reserved regions — gunyah, the modem, the DSP, ramdump, TZ, the trust-UI VM and the LLCC — as the
exclusions. For the current kernel it chooses `0x370000000`, entry `0x370439488`, `boot_args`
`0x371308000`, tree `0x371309000`, trust `0x37130c000`.

## The Apple device tree

XNU does not read a Linux FDT. It reads Apple's flat tree: each node is a property count, a child count,
then 32-byte-named properties, and every node's first property is its own name. `adt/adt.c` writes that
format (freestanding: no libc, no allocation, no globals), `adt/pa1q_adt.c` is this board's tree, and
`adt/gen.c` is the same encoder with a `main` for the host.

The shape is not invented. It is the one the OnePlus 13T booted with on the same SM8750: one boot CPU,
GICv3 at 0x16000000, the 19.2 MHz timer, a `chosen` node carrying the 64-byte seed, the volatile NVRAM
bank, the DRAM and window placeholders the window writer fills, and the optional ramdisk and trust-cache
pairs. Panel, touch and UFS are not DT-driven in the SM8750 XNU layer; the 13T's tree has no nodes for
them and still reached the display and touch bring-up, so they are deliberately absent here too.

`adt/test.sh` decodes the bytes back with a strict reader and checks every node and property, proves the
same inputs produce the same bytes (with different fill patterns, so uninitialised padding cannot hide),
feeds the tree to the window's `pa1q_scan_adt`, and runs the rejections: bad window sizes, a missing seed,
a packed ramdisk without a ramdisk, a 32-byte property name, a duplicate property, a property after a
child, and a buffer that is too small. Sabotaging the GIC address or the padding zeroing makes it fail,
which is how we know the tests have teeth.

## Still to come

- **The kernel.** The remaining half of M0: the SM8750 XNU layer built with a `pa1q` board. Without it
  there is nothing to jump to, so this is the next thing a boot needs.
- **The handoff in the module.** The module now loads and runs at EL1; what it does not yet do is allocate
  and fill the window, park the other seven CPUs, quiesce the display and UFS DMA, and call `pa1q_handoff`.
- **The display and touch drivers** on the kernel side, which is the first boot's bar (both, not one).
