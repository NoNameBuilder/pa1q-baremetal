# QEMU load test

This harness boots the **real** `out/kernel/pa1q-kernel.macho` on QEMU virt,
after laying it out with the injector's own `window/pa1q_window.c`. It is the
closest thing to the phone jump that does not need a phone.

## What it builds

| Piece | Source |
| --- | --- |
| window bytes | `harness/qemu/load.c` calls `pa1q_layout_check()` / `pa1q_layout()` |
| device tree | `harness/qemu/virt-dt.c` writes an Apple-format ADT for QEMU's real addresses |
| entry fixture | `harness/qemu/entry.S`, linked at QEMU's `0x40080000` |
| runner | `harness/qemu/test.sh` |

`virt-dt` is not the phone tree. QEMU does not have an SM8750 GIC or a Qualcomm
UART, so the ADT carries QEMU virt's own numbers (taken from
`qemu-system-aarch64 -M virt,dumpdtb=...`): GICv3 at `0x08000000`, redistributor
at `0x080a0000`, PL011 at `0x09000000`, 62.5 MHz timebase. The node shape is the
one `PaganiArmDTPlatform` reads; only the SoC addresses change. The live
`dram-base`/`dram-size` and `darwinboot-memory-size` are patched by
`pa1q_layout()` exactly as they are on the phone.

## What it proves

- The bytes the injector writes are a valid EL1 entry image.
- `physBase` and `virtBase` are congruent below 2 MiB, so the kernel's
  bootstrap block entries map the image that was actually copied.
- The kernel executes past the entry and takes its first fault through
  `_ExceptionVectorsBase`, i.e. after it installed its own vectors.

The last point is the regression gate. The older fixture, which loaded the
kernel at a 2 MiB-aligned `physBase` without the 16 KiB link offset, faulted
through `_early_boot_progress_vectors` instead. This harness rejects that.

## Run

```sh
PA1Q_KERNEL=out/kernel/pa1q-kernel.macho ./harness/qemu/test.sh
```

It needs `cc`, `aarch64-linux-gnu-gcc`, `aarch64-linux-gnu-ld`,
`aarch64-linux-gnu-objdump`, `readelf`, `python3` and
`qemu-system-aarch64`. `./test-all.sh` runs it when a kernel is present
(`PA1Q_KERNEL`, or the default `out/kernel/pa1q-kernel.macho`) and the
QEMU/host/cross gate tools are; an explicitly named `PA1Q_KERNEL` with a
gate tool missing fails by name instead of skipping, and with no kernel
at all it skips cleanly (`objdump`/`readelf` are checked by test.sh
itself).

A pass looks like:

```
qemu-load: pass: virtual 0xfffffff0072b1c60, vector 0xfffffff007449000, entry 0x6044d488, used 0x1360000
```

The fault is expected: the fixture has no storage, display or platform I/O, so
the kernel reaches its panic/debugger path. The addresses are the signal, not
the absence of a fault. `harness/qemu/out/` keeps the QEMU logs and the entry
ELF for inspection; `window.bin` (64 MiB) is removed after a pass.

`load` publishes each output by temp+rename (`window.bin` first, then
`layout.env`), so the pair is not jointly atomic: a kill or a failed layout
step between the renames leaves a new `window.bin` beside an old (or, in
`boot.sh`'s freshly wiped work dir, missing) `layout.env` on disk. No in-repo
consumer can read that mixed pair: `boot.sh` wipes its work dir, runs `load`
in the foreground under `set -e`, and sources `layout.env` only after `load`
exits 0; `test.sh` removes each probe dir before use and reads outputs only
on the expected rc. A mixed pair therefore exists only as disk state after a
non-zero `load`, never as a consumed boot.

`load` also refuses inputs and outputs that could corrupt the run: a
non-regular kernel/ADT (FIFO, directory, device) refuses by name before
any blocking read, a file that changes size mid-read refuses by name, and
an output (`window.bin`, `layout.env`, or either `.tmp`) that is the
kernel or ADT input file refuses rc 2 instead of publishing over it.

## Replay knobs

Environment overrides, used to mirror a phone failure without touching the phone:

| Variable | Effect |
| --- | --- |
| `PA1Q_CMDLINE` | boot-args handed to `load` (default `-v serial=0 debug=0x14e`) |
| `PA1Q_CPUS` | CPU count in the generated ADT and `-smp` (default 1) |
| `PA1Q_MEM` | guest RAM for `test.sh`'s QEMU `-m`, in MiB (default 1024) |
| `PA1Q_DRAM` | DRAM span handed to `virt-dt --dram-size` (test.sh; derived from `PA1Q_MEM` when unset, 0x40000000 at the 1024 MiB default) |
| `PA1Q_WAIT` | seconds `test.sh` waits before dumping guest RAM (default 12) |
| `PA1Q_ADT` | use an existing ADT instead of the generated virt one |
| `PA1Q_VIDEO` | physical address for the `Video` block, built by `pa1q_video.c` |
| `PA1Q_VIDEO_WIDTH`/`PA1Q_VIDEO_HEIGHT` | framebuffer dimensions handed to `pa1q_video_setup` (default unset: panel 1080x2340). Test seam only: values inside setup limits but outside BootProgress geometry refuse in `load` instead of booting headless |
| `PA1Q_PANIC_LOG` | physical address for the embedded panic log (test.sh) |
| `PANIC_PA` | physical address for the embedded panic log (boot.sh, default 0x51000000) |
| `NVRAM_SIZE` | bank size written to `chosen` for `boot.sh`; `0` panics in `IONVRAM.cpp:1432` (default 8192) |
| `BOOT_MPIDR` | affinity written into the tree's running cpu node, as the module does with the live MPIDR (default 0). A value the machine does not run on stops the boot before its first log line: XNU matches MPIDR_EL1 against those nodes |

`PA1Q_ADT` with the phone tree reproduces the phone's first abort: the real
Qualcomm MMIO has no model on QEMU virt, so the kernel faults before its
console. The virt tree is what makes the payload boot to BSD.

`adtgen --soc qemu --cpus 8` builds the phone's own node shape with QEMU's addresses
instead: one boot CPU and seven waiting, `arm,cortex-a710` CPUs, a per-CPU
`clock-frequency`, AIC-free GICv3 without `redistributor-stride`, PSCI over SMC.
`ADT_FILE` boots that tree through `boot.sh`. It reaches BSD, so the phone's
tree shape is not what stops the phone.

`WINDOW_BASE`, `WINDOW_SIZE` and `QEMU_MEM` move the window and the guest RAM
under it. The phone's window base is at `0xae0c00000` with a 256 MiB claim, so the
two inputs a boot_args audit names as phone-only can be reproduced directly:
`WINDOW_BASE=0xae000000 WINDOW_SIZE=0x10000000 QEMU_MEM=4096` reaches BSD.

### The two panic channels are exclusive

`NVRAM_SIZE=0` panics in `IONVRAM.cpp` once the screen is up. With a framebuffer
`BootProgress` paints that panic and halts before XNU reaches `SavePanicInfo`,
so `panic.bin` stays zero. With `VIDEO_PA=0` the handler returns and the embedded
log carries the whole panic. `boot.sh` asserts whichever channel the run has:

```sh
NVRAM_SIZE=0 BOOT_SECONDS=8 ./harness/qemu/boot.sh              # paints the screen
NVRAM_SIZE=0 VIDEO_PA=0 BOOT_SECONDS=8 ./harness/qemu/boot.sh   # writes the log
```

This is why a phone screen that shows only "panic entry reached" is not a dead
end: the message is in the embedded log on a run with the framebuffer off
(`injector/run.sh --headless`).
Neither the address class nor the 256 MiB size is what stops the phone.

Above 4 GiB the payload does not start: the stub runs, then the kernel faults
before it sets VBAR_EL1, so the trace is an undefined-instruction loop at
`0x200` and the dump has no log. That build cannot start there; the phone's
window base (`0xae0c00000`) is above 4 GiB anyway, so this stays a harness
limit (the default window sits below 4 GiB), not a target property.
