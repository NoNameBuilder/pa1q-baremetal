# The injector: our code at EL1

A module, not an arbitrary-write exploit. It is the smallest thing that has
to be true before a handoff can be written: our bytes pass the phone's loader
and run in kernel context.

## What it did

On 2026-11-24 the owner ran `pa1qload` on the SM-S931B and the verdict was
that `init_module` ran at EL1. The module printed its proof to dmesg, read
`linux_banner`, read and wrote kmalloc memory, and unloaded. It touched no
hardware and changed no globals.

That closes the injector question: a loaded module has `kallsyms_lookup_name`
and full kernel read/write, so parking the other CPUs, copying the window and
calling the handoff stub all live in a module. No arbitrary-R/W primitive is
needed.

## Why the image is loadable

- Built from `android15-6.6` (the frozen KMI branch) with the NDK's clang,
  arm64, 4 KiB pages, and the phone's own config.
- `vermagic` suffix is exactly `SMP preempt mod_unload modversions aarch64`.
  The version prefix is ignored because the image has a `__versions` section;
  `same_magic()` compares only the suffix.
- Every `__versions` CRC comes from the phone's own `Image.elf`, so they are
  exact rather than from a nearby kernel.
- `sizeof(struct module)` and the `state`/`name`/`init`/`exit` offsets match
  the phone's BTF: 1536, 0, 24, 392, 1464.

## Build

The kernel tree and the extracted symvers are not in this repository (they are
large and specific to the dump); point the script at them:

```sh
KERNEL_DIR=/path/android15-6.6 \
SYMVERS=/path/Module.symvers \
./build.sh
```

`build.sh` writes `pa1q_el1.ko`, `ko_img.h`, `pa1qload` and
`pa1qload-static`. The artifacts are not committed; the module that ran on the
phone was 14,328 bytes, sha256
`197f84e77809321d3cf56f71ea6a2973536f5ad628be95c3bdf081c435f6b631`.

## Run

```sh
adb push pa1qload /data/local/tmp/
adb shell su -c /data/local/tmp/pa1qload
```

or, without the loader:

```sh
adb push pa1q_el1.ko /data/local/tmp/
adb shell su -c 'insmod /data/local/tmp/pa1q_el1.ko; dmesg | grep pa1q; rmmod pa1q_el1'
```

Expected dmesg:

```
pa1q: EL1 alive, kallsyms_lookup_name=...
pa1q: sizeof(struct module)=1536 state=0 name=24 init=392 exit=1464
pa1q: linux_banner: Linux version 6.6.127-...CDZIF...
pa1q: init_uts_ns=... first=...
pa1q: do_init_module=... first=...
pa1q: kernel write/read OK at ...
pa1q: unloaded
```

If the loader says `EPERM`, the image is still correct and the refusal is
environmental. Try the path DirtyFrag uses:

```sh
su -c 'echo -n u:r:vendor_modprobe:s0 > /proc/self/attr/exec; exec /vendor/bin/insmod /data/local/tmp/pa1q_el1.ko'
```

The module is safe to retry: a refusal loads nothing, and a panic is a reboot
with no partition written.

## Files

| File | What |
| --- | --- |
| `pa1q_el1.c` | the module: kprobe for `kallsyms_lookup_name`, reads, a kernel write, the layout numbers |
| `Makefile` | one object |
| `load.c` | the loader: embeds the module, tries `finit_module`, `init_module`, the vendor context and `insmod`, then unloads |
| `build.sh` | builds the module and the loader |
