# Linux-side module harness

This harness boots a **real arm64 Linux kernel** under QEMU and runs
`injector/pa1q_handoff.ko` through the same dry run the phone runs:

```
pa1qgo --image kernel.macho --adt pa1q.adt      # go=0
```

It exists because the phone rebooted during a dry run with no usable log, and
because the XNU harness (`harness/qemu/`) only exercises the kernel side after
the jump. This one exercises the part that rebooted: `pa1q_handoff_init()`.

There are two kernels it can use:

| Kernel | Image | Module | What it is |
| --- | --- | --- | --- |
| built | `harness/linux/out/Image` | `harness/linux/out/pa1q_handoff.ko` | the module tree's own `android15-6.6` (GKI 6.6.144), built by `build-kernel.sh`; no stubs |
| phone | `PA1Q_LINUX_IMAGE=/path/dzif/out_boot/kernel` | `injector/pa1q_handoff.ko` | the phone's DZIF 6.6.127 image, copied and stubbed by `patch-image.sh` |

The built kernel is the default. The phone image is the fidelity check: it is
the exact build whose symbol CRCs the shipped module was linked against.

## Building the kernel

```sh
PA1Q_KERNEL_SRC=/home/signalss/pa1q-kernel/android15-6.6 ./harness/linux/build-kernel.sh
KERNEL_BUILD=harness/linux/out/kernel ./harness/linux/build-module.sh
```

`build-kernel.sh` builds in a throwaway git worktree at the source tree's HEAD,
because the source tree already carries a `.config` and module artifacts and
kbuild refuses `O=` for such a tree. The phone tree and its DZIF
`Module.symvers` are not modified. It uses `-j10` by default (`JOBS=N` to
change) and leaves the build tree at `harness/linux/out/kernel`.

It also turns GKI module signing off (`MODULE_SIG*`, `SYSTEM_TRUSTED_KEYRING`)
and keeps every ksymtab entry (`TRIM_UNUSED_KSYMS` off): the GKI protection
needs `abi_symbollist.raw`, which only the Kleaf/GKI build generates, and
OpenSSL 4 removed the `ENGINE_*` calls in `certs/extract-cert`. Exported symbol
CRCs are unaffected, so the module is rebuilt and loaded unsigned.

It runs `make Image modules`, not just `Image`, because the `modules` pass is
what writes the complete `Module.symvers` (built-in exports included) that
`build-module.sh` needs.

`build-module.sh` copies `injector/`, `window/` and `stub/` to
`harness/linux/out/module`, builds them against that kernel's `Module.symvers`
with the same `build.sh` the phone uses, and writes
`harness/linux/out/pa1q_handoff.ko`. The phone's module in `injector/` is not
touched; a module linked against the DZIF CRCs will not load in a different
build.

## Running

```sh
./harness/linux/run.sh                          # built kernel + built module
PA1Q_LINUX_IMAGE=/path/to/dzif/out_boot/kernel ./harness/linux/run.sh   # phone image
```

`./test-all.sh` runs it when `PA1Q_KERNEL`, an image and a module are present
and QEMU plus its tool set (`aarch64-linux-gnu-gcc`, a host cc, `python3`,
`cpio`, `gzip`, `xxd`, `timeout`) exist; it skips cleanly otherwise, except an
explicit `PA1Q_LINUX_IMAGE`/`PA1Q_MODULE` naming no file fails by name.
`KEEP=1` keeps `harness/linux/out/boot/` with the QEMU log,
the initramfs and the kernel it booted.

## The QEMU stubs (phone image only)

QEMU virt has no Gunyah, RKP, KDP or DEFEX. `patch-image.sh` applies four
one-instruction stubs to a **copy** of the phone image, checks the original
bytes at each site first, and refuses an image it does not recognise:

| Offset | Original | Stub | Why |
| --- | --- | --- | --- |
| `0x037874` | `smc #0` | `mov x0, #0` | `uh_call` has no Gunyah endpoint; SMC is undefined or loops on the PSCI not-supported return |
| `0x1eebd6c` | `bl rkp_ro_alloc_phys` | `bl early_pgtable_alloc` | RKP is gone; use the kernel's own early page-table allocator |
| `0x1ee0634` | `strb w8, [x19, #0xfe0]` | `nop` | `start_kernel` sets `kdp_enable = 1`; leave it 0 so the KDP credential path is not entered |
| `0x072b000` | boot-state load | `mov w0, #1; ret` | no bootloader state in QEMU; report unlocked, where DEFEX does not load or enforce rules |

The offsets are for:

```
Linux version 6.6.127-android15-8-p33f4ffe-abogkiS931BXXUCDZIF-4k
sha256 07d0d3fab360b97c6f71ff1c7fca4395945bb725364b8ed4ad52ee036f003e63
```

Nothing is written to the phone, its boot image or any partition. The phone's
image is opened read-only and the patched copy lives under
`harness/linux/out/`, which is removed after a pass.

The built GKI image needs no stubs: it is the same `android15-6.6` tree the
module is built from, so it has no Samsung security stack to stub out.

## What it proves

- The module loads in the kernel it was linked against (same vermagic/CRC
  rules; the built kernel has module signing off, so it loads unsigned).
- `register_kprobe(kallsyms_lookup_name)` and the kallsyms lookups succeed.
- The ADT and the Mach-O parse, the window scan claims a pageblock-aligned
  range from the allocator, the layout runs, the reservations are released and
  `go=0` returns 0 with no writes and no parked CPUs.
- The kernel is KASAN-built, so a bad access in the module's dry-run path is
  reported rather than silently corrupting memory.

A pass looks like:

```
linux-boot: pass: pa1q: window 42a00000..52a00000 (268435456 bytes) after 22 probes
```

## What it cannot model

- Gunyah, RKP, KDP and DEFEX as the phone runs them. The stubs remove the
  security paths QEMU cannot answer; the built GKI kernel never had them.
- The phone's fragmented memory map (21 banks, 57 reserved regions) and its
  CMA pool. QEMU gives one flat bank, so the scan takes the first hole.
- The phone's watchdog, display, UFS and other DMA masters.
- The real `pa1qgo` binary: the loader is rebuilt for glibc. The module under
  test is the artifact built against the kernel being booted.

Both the current module and the `3ec28d9` variant (the one that rebooted the
phone, with the stack `memset` + `clean_poc`) pass on the DZIF image. The
harness therefore does not reproduce that reboot; it rules the dry-run path
itself out for the kernel build it can run, and it is the gate for every later
module change.

## The init

`init.c` is a static PID 1: it mounts proc/sys/dev, runs
`pa1qgo --image --adt`, prints the loader's return code, dumps the kernel ring
records that matter, and powers off. No shell, no busybox.
