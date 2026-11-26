# Linux-side module harness

This harness boots the **phone's own Linux kernel** under QEMU and runs the
shipped `injector/pa1q_handoff.ko` through the same dry run the phone runs:

```
pa1qgo --image kernel.macho --adt pa1q.adt      # go=0
```

It exists because the phone rebooted during a dry run with no usable log, and
because the XNU harness (`harness/qemu/`) only exercises the kernel side after
the jump. This one exercises the part that rebooted: `pa1q_handoff_init()` in
the exact kernel build whose symbol CRCs the module was linked against.

## What it builds

| Piece | Source |
| --- | --- |
| kernel | the phone's DZIF `Image`, copied and stubbed for QEMU by `patch-image.sh` |
| init | `harness/linux/init.c`, a static PID 1 that mounts proc/sys/dev, runs the loader and dumps the kernel ring |
| loader | `injector/go.c`, rebuilt as a static glibc binary (the NDK static bionic one is rejected by a mainline kernel) |
| module | `injector/pa1q_handoff.ko`, the same artifact the phone loads |
| inputs | `out/kernel/pa1q-kernel.macho` and `adt/out/pa1q.adt` |
| runner | `harness/linux/run.sh` |

## The QEMU stubs

QEMU virt has no Gunyah, RKP, KDP or DEFEX. `patch-image.sh` applies four
one-instruction stubs to a **copy** of the image, checks the original bytes at
each site first, and refuses an image it does not recognise:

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
copy of the image is opened read-only and the patched copy lives under
`harness/linux/out/`, which is removed after a pass.

## What it proves

- The shipped module loads in the phone's kernel (same vermagic/CRC rules).
- `register_kprobe(kallsyms_lookup_name)` and the kallsyms lookups succeed.
- The ADT and the Mach-O parse, the window scan claims a pageblock-aligned
  range from the allocator, the layout runs, the reservations are released and
  `go=0` returns 0 with no writes and no parked CPUs.
- The kernel is KASAN-built, so a bad access in the module's dry-run path would
  be reported rather than silently corrupting memory.

A pass looks like:

```
linux-boot: pass: pa1q: window 42a00000..52a00000 (268435456 bytes) after 22 probes
```

## What it cannot model

- Gunyah, RKP, KDP and DEFEX as the phone runs them. The stubs remove the
  security paths QEMU cannot answer; a failure that only happens when those
  paths are live will not reproduce here.
- The phone's fragmented memory map (21 banks, 57 reserved regions) and its
  CMA pool. QEMU gives one flat bank, so the scan takes the first hole.
- The phone's watchdog, display, UFS and other DMA masters.
- The real `pa1qgo` binary: the loader is rebuilt for glibc. The module under
  test is the shipped artifact.

Both the current module and the `3ec28d9` variant (the one that rebooted the
phone, with the stack `memset` + `clean_poc`) pass this harness. The harness
therefore does not reproduce that reboot; it rules the dry-run path itself out
for the kernel build it can run, and it is the gate for every later module
change.

## Run

```sh
PA1Q_LINUX_IMAGE=/path/to/dzif/out_boot/kernel ./harness/linux/run.sh
```

`./test-all.sh` runs it when `PA1Q_LINUX_IMAGE` is set and the module has been
built; otherwise it skips cleanly. `KEEP=1` keeps `harness/linux/out/boot/`
with the QEMU log, the initramfs and the patched kernel.
