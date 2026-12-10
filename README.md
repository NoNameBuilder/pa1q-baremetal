# pa1q bare metal: XNU on the SM-S931B's own hardware

This repository is the bare-metal track for the Galaxy S25 (SM-S931B, `pa1q`, SM8750). The hosted port
(XNU under Android's kernel) stays in [NoNameBuilder/OneiOS](https://github.com/NoNameBuilder/OneiOS);
nothing here touches that tree or the phone's partitions.

The target is a **kernel-only late load**: a running Android kernel hands XNU the hardware directly,
the way iBoot does, with no UEFI and no flash. A reboot is the way back to One UI. The scope and the
measured load path are in [docs/pa1q.md](docs/pa1q.md).

```sh
./test-all.sh     # ADT, window and framebuffer layout, board overlay, the first-jump payload, and the EL1 stub under QEMU
PA1Q_KERNEL=out/kernel/pa1q-kernel.macho ./test-all.sh   # ... and the real kernel in the window
```

## What is here

| Path | What it is |
|---|---|
| `stub/entry.S` | the EL1 handoff: leaves Linux with the MMU and caches on, enters XNU with both off |
| `harness/`, `test.sh` | an EL1 "Linux" and a payload that prove the stub's register and `boot_args` contract under QEMU |
| `payload/` | the first-jump test payload: paints its own breadcrumb through `boot_args`, checks the stub contract, halts |
| `adt/` | the pa1q Apple device tree: a freestanding C encoder, this board's tree, and a strict host decoder |
| `kernel/` | `build.sh`, the pa1q XNU kernel (the payload): the `pa1q` board package over the 13T's kernel line, laid in the window by `window/check-real.sh` |
| `injector/` | the EL1 probe module, the handoff module and their loaders |
| `board/` | the pa1q overlay (panel, touch, rails) measured from the phone's own firmware, and a `dtc` check |
| `window/` | the Mach-O window layout, `boot_args` and ADT placeholders, with a host test |
| `docs/pa1q.md` | the track: what is proven, what the phone's kernel allows, the milestones |
| `docs/harness-fidelity.md` | what the host harness takes from the phone, what it only models, and the measured code coverage |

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
| `x2` | the window the payload owns, virtual |
| `x3` | its size in bytes (0: already clean) |
| `x4` | framebuffer, virtual (0 for none) |
| `x5` | framebuffer bytes |

`x2`–`x5` are the caller's virtual addresses: the stub writes the bar and cleans both ranges while the
MMU is still on, then throws the MMU away. `x0` and `x1` are physical because what reads them (XNU, and
the branch itself) runs after the switch. The QEMU harness maps RAM twice, so the window and the
framebuffer are passed at addresses that are not their physical ones — the case the phone has, since a
module's `memremap` is never identity-mapped.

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
The payload checks the exception level, that M/C/I are clear and DAIF masked (the host enters with every
interrupt open, as an arbitrary-write injector would), that the stack is 16-byte aligned and not inside the
window, that its own entry is in the window, every `boot_args` field it will rely on (including the six
`Video` words, `TopOfKernelData`, and a tree pointer/length that agree), the magic and the bar, then
switches QEMU off.

It runs twice, because the caller has two ways to put the bar on screen. In the `stub` run, `x4`/`x5`
name the framebuffer and the stub paints and cleans it. In the `module` run the host paints the bar
through its own mapping and passes `x4 = 0`, which is what `pa1q_handoff` does on the phone. The host
points VA 0 at a scratch block with a sentinel in it, so the payload can prove the stub left the
framebuffer alone when it was told there was none.

What it proves: the register ABI, the `boot_args` layout, the branch, that the payload runs with the
MMU off and can still use a device the host left initialized, that interrupts are masked even when the
caller did not mask them, that the stack and the payload's own address are where the contract says,
that a stub which paints on `x4 = 0` is caught, and that a stub which forgets to clear M or C is
caught — comment either `bic` out and the payload names the failure.

What it cannot prove: QEMU does not model the data cache, so `dc civac` is a no-op there and the
"window was cleaned" check passes trivially. On the phone that clean is what makes the check true.

## The first-jump payload

`payload/phone.S` is the phone's rung 4: the code to carry on the first `--go`, instead of XNU. It
runs after the stub with the MMU and the caches off, paints a green bar in the middle of the panel
through the `Video` block in `boot_args` (so the load path and the framebuffer address are proved
together), checks EL1/M/C/I/DAIF, paints a yellow bar beside it, and halts. With the injector's blue
bar over the top sixteenth, the three bars say: blue = the module painted; green = the payload ran;
yellow = the stub's promises held. A failure keeps green and omits yellow; a black panel means the
module never painted.

`payload/macho.c` wraps the assembled code in the one-segment arm64 Mach-O the layout parses, and
`payload/test.sh` runs it through the same `pa1q_layout()` the injector calls. The payload is position
independent — the layout copies it to a window base the build cannot know — and the test refuses an
unresolved branch or any copy of the link address. `payload/README.md` has the phone command.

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
stepping down past a short exclude list. XNU's bootstrap block mapping needs `physBase` to agree with
`virtBase` below 2 MiB, so the layout puts the kernel `virtBase & (2 MiB-1)` bytes into the window
(this kernel: 16 KiB); the padding below it is unused. `window/check-real.sh KERNEL ADT` runs the real kernel and the
real tree through the same code, with the Sun map from the firmware (DRAM `0x80000000` to 14 GiB) and its
reserved regions — gunyah, the modem, the DSP, ramdump, TZ, the trust-UI VM and the LLCC — as the
exclusions. For the current kernel it chooses `0x370000000`, kernel physical base `0x370004000`, entry
`0x37044d488`, `boot_args` `0x37135c000`, tree `0x37135d000`, no trust cache (the staged tree names none
until there is a real one).

## The framebuffer

`window/pa1q_video.c` is the module's decision about the bar's frame, and the same file the host test
runs. It applies the panel defaults (1080x2340x4), refuses a stride shorter than its own row, refuses a
tree region that cannot hold one frame, and refuses a frame that would land in the window or on the
stub's stack — so a wrong splash region is dropped, not painted over the payload. It also emits
the `Video[6]` block `boot_args` carries. `window/video-check.c` covers each of those cases, including
the one-byte boundary on both sides of the stack reserve.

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

## The handoff in the module

`injector/handoff.c` is the caller the stub contract describes. It reads the kernel Mach-O, the ADT and
(optionally) the trust cache and ramdisk from the loader's address space, lays the window out once in
scratch, **takes the bytes it will write away from the page allocator**, parks the other CPUs, lays the
window out again into the real range, copies the stub to the top page, cleans to the point of coherency,
and calls `pa1q_enter` — which swaps TTBR0 for a one-page identity map, sets `TCR.T0SZ` to match, and
branches to the stub's physical address with the six contract registers.

The allocation is the safety gate. `alloc_contig_range()` migrates movable pages out of the range and
fails on anything it cannot move: this module's text, its stack, the page tables that map them, a slab, a
reserved hole. A range that still contains something in use is a reason not to jump, not a warning, and
the module steps a 2 MiB block down and tries again. It also reserves the page the stub lands on and 64
KiB below the window for the stub's stack, and it allocates the identity map's tables *after* the
reservation so they cannot land inside it.

`pa1qgo` is the loader. Without `--go` the module does everything except write: it parses, chooses, takes
the range, prints the addresses, gives the range back, and unloads. That is the rehearsal; the same run
with `--go` is the jump, and only a reboot comes back. The rehearsal passed on the phone on 2026-11-25
(window `0xae0c00000` + 256 MiB, entry `0xae1039488`, splash `0xfc800000`, `trust 0+0`, `go=0`). The jump
has since been attempted on the phone and XNU panics; the panic text has not been captured yet because
the baseline readback (`injector/fetch.sh`, the module's peek diagnostic) dies on the device before the
jump, so there is no before/after frame comparison. See `injector/README.md` for the readback path.

The module is built against the phone's own kernel: the `android15-6.6` tree with the phone's `.config`,
and a `Module.symvers` extracted from the running firmware's `Image.elf`, so every `__versions` CRC is the
phone's. The version prefix in `vermagic` may differ from the phone's; with a `__versions` section the
loader compares only `SMP preempt mod_unload modversions aarch64`, which is what the tree produces.

## Still to come

- **The first real jump.** The kernel is linked, the range reservation
  and the layout are proven on the host, the stub is proven under QEMU, and the loader's dry run passes on
  the phone. Phone jumps have been attempted and XNU panics on them; capturing that panic text through
  the ramoops mailbox (see `injector/README.md`) is the open step.
- **The display and touch drivers** on the kernel side, which is the first boot's bar (both, not one).
- **The framebuffer address.** Android owns the panel's scanout. Do not paint the bootloader's
  continuous-splash region (`0xfc800000`): painting it froze the phone on 2026-11-26, and a painted run
  without an explicitly named framebuffer is now refused. The live route is the scanout buffer itself,
  named by `scanout/pa1qscan` (`--fb-pid`/`--fb-va`) or forced with `--fb`; `--kick` issues the DPU
  commit that makes a command-mode panel re-fetch it.

## License

BSD-2-Clause-Patent. See [LICENSE](LICENSE).
