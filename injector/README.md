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

`SYMVERS` must come from the firmware the phone is running:

```sh
python3 tools/extract_target_symvers.py Image.elf Module.symvers
```

(the extractor in the KernelSU tools; `Image.elf` is the `boot.img` kernel of the
current build — for this phone, `S931BXXUCDZIF`, 9,153 symbols). With the
phone's CRCs in place, `module_layout` and every imported symbol carry the
running kernel's CRC, so the `__versions` check passes.

`build.sh` writes `pa1q_el1.ko` (the probe), `pa1q_handoff.ko` (the late load),
`pa1qload` and `pa1qgo`. The artifacts are not committed; the probe that ran on
the phone was 14,328 bytes, sha256
`197f84e77809321d3cf56f71ea6a2973536f5ad628be95c3bdf081c435f6b631`.

## The handoff module

`handoff.c` is the caller the stub contract describes. In order:

1. `copy_from_user` the ADT into a `vmalloc` buffer (the loader is blocked in
   `init_module`, so its mapping is valid), and read the Mach-O header (32 bytes
   plus its load commands) to learn the kernel's span.
2. `pa1q_layout_check()` validates the ADT, the header and the input lengths and
   returns the exact number of bytes the layout will write, without writing
   them. The window is the largest hole in the live map, up to the tree's size:
   each `/memory` bank is split around every `reserved-memory` child (the
   trusted-UI VM, the bootloader's splash carveout, the remote-VM regions;
   `reusable` is Linux's promise, not a second OS's) and aligned inward to
   whole 2 MiB blocks, and the largest hole is tried first. A bank smaller than
   the tree's 256 MiB is therefore usable: on the current boot the 280 MiB bank
   yields one 264 MiB hole at `e2e00000..f3600000` (the reported window steps
   to `e5000000`, past the first CMA pageblocks), and the 192 MiB bank that
   holds the VM and the splash still yields 76 MiB. The tree's
   `darwinboot-memory-size` is a ceiling, never a floor: the copy in the window
   is patched down to the actual size, `dram-size` with it.
3. `alloc_contig_range()` one pageblock-aligned range, `pa1q_window_need(used)`
   bytes: the layout's bytes rounded up to whole 2 MiB blocks, with the stub's
   page as the last page of that range. One claim matters because
   `alloc_contig_range()` isolates whole pageblocks; separate requests for the
   payload and a stack below the window demanded two clean pageblock sets, and
   rejected a bank that starts exactly at the window base. This is the safety
   gate: a page table, this module's text, its stack, a slab or a reserved hole
   makes the allocation fail, and the module steps a 2 MiB block down instead of
   overwriting it; when a hole is exhausted it moves to the next largest. A
   range whose pageblocks are all CMA is requested as `MIGRATE_CMA` first, even
   without `--go`: giving it back restores the same migratetype, and on a
   long-lived boot CMA is often the only contiguous space left. A `--go` run may
   also take a range that merely touches CMA. A rehearsal otherwise stays on
   ordinary memory so it leaves no pageblock re-marked.
4. Only now copy the image, trust cache and ramdisk into `vmalloc` buffers.
   They are unmovable order-0 pages, and allocating them before step 3 scatters
   them through the free block the scan is about to claim: on a long-lived boot
   that alone makes every candidate fail with `EBUSY`. Then run `pa1q_layout()`
   into a scratch buffer sized to the bytes it writes, not the whole window.
   The layout puts the kernel `virtBase & (2 MiB-1)` bytes into the window so
   `physBase` agrees with `virtBase`; every remaining rejection happens here,
   before anything is parked.
5. Allocate the stub's stack with `alloc_pages()` (16 KiB, order 2). The stub
   never touches SP and XNU installs its own early stack, so the pages need no
   particular address; keeping them out of the claim is what lets a bank that
   starts exactly at the window base be used.
6. Without `go=1`, give the range and the stack back, print the addresses and
   unload. With `go=1`: build the identity map (`trans_pgd_idmap_page`), map
   the framebuffer if there is one, lay the window out again into the real
   range, verify the loader already powered every other CPU off through sysfs
   (`online=0` → `device_offline` → PSCI `CPU_OFF`; a failure there puts
   them back and refuses before the load), mask this CPU's GIC interface,
   copy the stub to the last page of the claim, clean to the point of
   coherency, and call `pa1q_enter`. The distributor itself is left
   untouched here: the mask above covers the window until XNU's own
   `initDistributor` runs, which disables both groups and every SPI
   before anything is re-enabled, so an interrupt Linux left pending
   cannot deliver into early XNU.

The go path fills the whole panel at each step and writes the log over it: red
when the framebuffer is mapped, orange after the window layout, yellow after
the kexec shutdown, green after the stub is copied, cyan after the cache clean,
blue before the branch. A full-frame colour is used, not a strip, so a colour
change is unmistakable on a phone held at arm's length. The kernel's own 8x16
VGA font is resolved by name, so the panel also carries the module's log (`fb`,
`window`, `entry` and the six steps); a kernel without the font still gets the
colour. The framebuffer is mapped and painted first, before the window and the
identity map, so a panel that never turns red means the mapping itself hung. A
panel stuck on one colour is stuck at that step. XNU's own boot stages are
inside the kernel, not in this module, so they are not painted here.

The fill, the font drawing and its bounds are `window/pa1q_screen.c`, compiled
into the module and run unchanged by `window/check-screen.c` on the host: a
short frame truncates the log instead of running past the mapping, and the
canary plus ASan check proves it. `--bar` with `fb_pid`/`fb_va` draws the same
full-frame stage and log and then returns without parking a CPU or jumping, so
the renderer can be proven on the panel before an armed run.

The panel is in DSI command mode: it keeps re-sending the frame it last
latched, so a write into the scanout buffer is not scanned again. `--kick`
(injector/dpu_kick.c) makes the same CTL_PREPARE / CTL_FLUSH / CTL_START
writes as a command-mode kickoff after each painted frame, so the DPU
re-fetches the buffer and the next TE latches it. The live CTL decides that
path: when its CTL_TOP mode bit says video, the DPU already scans the buffer,
the kernel's own kickoff writes no CTL_PREPARE for it, and the module takes no
commit at all — the paint reaches the panel without a TE latch. It is not a
`--go`-only option: handoff.c opens the DPU under `if (kick)` in the `--bar`
block and again on the go path before the stage paints, so both painting paths
kick. A plain rehearsal paints nothing, so `--kick` has no effect there. The
DPU base and every block offset come from the live "qcom,sde-kms" node; the
DPU 12.0 hardware facts are five static tables in dpu_kick.c: the VIG and DMA
flush and fetch bits (`vig_flush`, `vig_fetch`, `dma_flush`, `dma_fetch`) and
the layer-mixer flush bits (`lm_flush`), alongside the CTL register offsets.
Two independent sources pin those tables for this SoC: the kernel's
dpu_hw_ctl.c and the payload's own `NativeMobileDisplay/NativeDpu.h` (SM8750),
which also shows that the flush bits alone latch a command-mode frame and that
they clear on their own, so the bounded poll below is the same wait its flip
path makes. The writes and a bounded poll are all register accesses, so they
also run after the kexec shutdown; without `--kick` the module only writes
memory, which the panel does not show. Because the MDSS may be
runtime-suspended and the other cores are parked, the go path commits the
first stage while the kernel is still alive and turns `--kick` off if that
commit fails, rather than spending later MMIO on a suspended block. Everything
after `stop_cpus()` also masks FIQ and SError with the IRQs, since nothing is
left that could handle them.
In command mode the last kick is the module's: it latches the blue stage, XNU
paints the same buffer after the branch, and `run.sh` proves that paint from the
frame it fetches, but the panel keeps showing the latched stage until something
kicks again, which the module cannot do once XNU owns the machine. In video
mode the buffer is still being scanned, so the same readback is also what the
panel shows. `dpu_kick.c` logs the live CTL's cmd/video mode at open so a run
says which of the two the panel is in.

The module needs four unexported symbols (`trans_pgd_idmap_page`,
`dcache_clean_inval_poc`, `font_vga_8x16`, `get_random_bytes`). `pa1qgo` reads
them from `/proc/kallsyms` and passes them as `kln_idmap`, `kln_clean`,
`kln_font` and `kln_random`, so the module does not have to register a kprobe;
a kprobe patches kernel text through `stop_machine()`, which must not happen
on the way to the jump. When the table hides the addresses (kptr_restrict)
all are zero and the module falls back to the kprobe. `get_random_bytes` also
replaces the seed the tree was generated
with, so XNU's `early_random()` does not see a fixture value.

The framebuffer is only the one the caller names. With no `fb=`, the module
reports `/reserved-memory/cont_splash_region` from the live tree (the node the
vendor's `sde` driver maps for continuous splash; the bootloader adds it, so it
is in no static DTB) and its page state, and writes nothing: on 2026-11-26
painting that region froze the phone and reset it, because the display driver
owns the panel by then and may have taken the region back. `fb=ADDR` (the live
scanout buffer, found in `/sys/class/graphics/fb0/smem_start`) is painted
through a mapping whose cache attribute depends on the path: `--bar` always
uses `MEMREMAP_WB`, and the go path uses `MEMREMAP_WB` when the whole range is
System RAM (`pfn_valid()` on every page of the range) and `MEMREMAP_WC` only otherwise;
the WB path cleans the frame to the point of coherency before the DPU reads
it. The geometry defaults to the panel
(1080x2340, 32 bpp) and the region has to hold one frame. With
`fb_pid=N fb_va=ADDR` the module resolves that live mapping to one physical run
first (page tables for a `VM_PFNMAP` dma-buf, `get_user_pages` for a normal
mapping) and refuses anything scattered or not System RAM. A resolved frame is
added to the window search's exclusions, so the window is placed around it and
the frame stays in the boot args; a forced `window=` that still overlaps it is
dropped rather than painted over the payload.

`pa1q_enter` (`enter.S`) writes TTBR0 and `TCR.T0SZ` in the order
`machine_kexec` uses, loads the six contract registers, points SP at the top of
the `alloc_pages()` stack and branches to the stub's physical address. The
identity map covers exactly the stub's page; everything before the branch runs
from TTBR1, and nothing after it is a virtual address.

`pa1qgo` stages the module from the process whose mm holds the buffers:

```sh
adb push pa1qgo /data/local/tmp/
adb shell su -c '/data/local/tmp/pa1qgo --image /data/local/tmp/kernel.macho \
    --adt /data/local/tmp/pa1q.adt'          # rehearsal: nothing written
adb shell su -c 'dmesg | grep pa1q; rmmod pa1q_handoff'
```

A rehearsal prints the window, `boot_args`, tree, entry, the free bytes it
took and gave back, and unloads. `--go` is the jump. Just before it, the module
calls the Gunyah watchdog's disable SMC (`wdt=1`, the phone default); `--wdt 0`
skips it for a platform without Gunyah, which is what the QEMU go harness
passes, because there the SMC traps as an undefined instruction. The call ID is
not in the Linux tree, so `wdt=1` also checks for the live `qcom,gh-watchdog`
node (by name, then by compatible) first: without it the SMC is skipped and the
jump proceeds, instead of trapping after the other CPUs are parked.

Before every load `pa1qgo` frees page cache and compacts memory
(`drop_caches=3`, `compact_memory=1`), then retries an `EBUSY`/`ENOMEM` load up
to three times. A rehearsal returns its reservation as order-0 pages, and
Android can consume them before the next load; this is what lets a `--go`
follow a rehearsal on the same boot instead of needing a fresh one. A
rehearsal may also take a range whose pageblocks are all CMA: requesting
`MIGRATE_CMA` and freeing it again leaves them CMA, so the phone's memory map
is unchanged, and on a long-lived boot those regions are often the only
contiguous space left. A `--go` may additionally take a range that only
touches CMA, because the jump is about to replace Linux.

### Kernel boot arguments

The only channel is `boot_args.CommandLine`, filled from `--cmdline` (the
module's `cmdline` parameter defaults to `debug=0x14e`). The ADT carries no boot-args
property and this image has no compiled-in default, so any switch the payload
reads (`sheng-smp=1`, `cpus=N`) has to be in that string. The generated tree
always lists all eight CPUs; without `sheng-smp=1` the payload still brings up
only the core it was entered on, which is the deliberate first-boot order. Add
the switches when SMP is wanted. The other cores are powered off by the
loader via sysfs (`device_offline` → PSCI `CPU_OFF`), not parked:
`CPU_ON` on a spinning parked core would come back `ALREADY_ON`. XNU's
`startCPU` issues that `CPU_ON` as SMC64 `0xc4000003` -- the same encoding
Linux's own psci driver uses on a 64-bit kernel (`PSCI_FN_NATIVE` selects
the FN64 id), so the phone's PSCI handler accepting it is proven by every
secondary bring-up Linux itself does.

### Live platform values

The module asks the running kernel, not the host fixture: the counter
frequency from `CNTFRQ_EL0` (the tree property and the timer node are
fallbacks), the GIC distributor and redistributor from `arm,gic-v3`, the PSCI
conduit from `/psci/method` (or the `arm,psci-1.0`/`arm,psci` node, since
Qualcomm trees place it under `/soc`), and every CPU id from the live `/cpus` reg (one
or two cells, masked to the MPIDR low 24 bits). The generated tree and the live
tree must name the same number of cores; a mismatch refuses the jump
instead of handing XNU a topology PSCI cannot start.

Root `target-type` is the product name, so a panic header says which board it
came from; `model` is replaced with the live root model (truncated to the 32
bytes XNU copies). `unique-chip-id`/`chip-id` are deliberately not emitted: with
both present this payload stops after NVRAM unserialize.

Only `[base, base + need)` is taken from the allocator, but boot_args and
`dram-size` advertise the whole hole up to the tree's ceiling. That is
deliberate: XNU needs a large region, and the jump never returns to Linux, so
the tail does not have to be free. The stub's identity-map pages are still
checked against the whole advertised range, because the branch uses them.

### What refuses the jump

The handoff is one-way, so every value it cannot get from this machine is an
error, not a default:

- A replayed symbol set is `--kln-idmap` and `--kln-clean`
  together or none at all. On kernels below 5.16 a replay is refused: the
  built-in identity map is module text, which is gone by the next load, and
  those kernels export `kallsyms_lookup_name` anyway.
- The ADT's random seed is replaced with `get_random_bytes` bytes. With no
  source the jump is refused; pass `--kln-random` on a replay.
- A named framebuffer must be 32 bpp and page aligned. `--bar` additionally
  requires normal RAM (the go path maps a non-RAM `fb=` `MEMREMAP_WC`). If it lies
  inside a reserved region, one frame must fit that region. Defaulting the
  geometry (no `fb_row`/`fb_width`/`fb_height`) is reported loudly, because
  the panel's pitch is not the renderer's default.
- A framebuffer that overlaps the window refuses the jump: XNU's console
  would be painted over.
- The tree must name a page-aligned `pram.reg`, and the region must not
  overlap the window. XNU's panic path writes through it without a null check,
  so a tree without one turns every panic into a second fault; the region is
  also excluded from the window search.
- Every live value needs a property to land in. A tree with no `/psci` (or no
  `/chosen/psci-method`), no `timebase-frequency`, no 32-byte root `model`, no
  `arm-io`/`intc` pair or no usable GIC window, is refused rather than booted
  on the generated phone fallback. An `arm,gic-v3` node whose windows do not
  parse is a refusal, not a fallback.

`injector/check-live-dt.sh PHONE.dtb` preflights a dumped tree against the same
values: the GIC pair and its two-cell `redistributor-stride`, a PSCI `method`,
the watchdog node, a `/memory` node and the root model. Set `PA1Q_LIVE_DTB` to
have `test-all.sh` run it, so a firmware update that moves or re-encodes one is
caught before a phone run.

`run.sh` reads `/proc/sys/kernel/random/boot_id` and records a baseline for the
channel it will read: the panic region before a `--headless` jump, or the first
32 KiB of the frame before a painted one. A readback counts only if the boot id
changed and that baseline changed. For a painted run the frame must also differ
from the stub's `0xFF123456` bar, which proves XNU painted rather than the stub
returning or an unrelated reset landing in the window. A headless header that
does not decode, or decodes to text without `panic`, is a failed run.

## Run the probe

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
| `pa1q_el1.c` | the probe: kprobe for `kallsyms_lookup_name`, reads, a kernel write, the layout numbers |
| `handoff.c` | the late load: buffers, window choice, range reservation, parking, the jump |
| `enter.S` | TTBR0/TCR swap, the six contract registers, the branch to the stub's physical address |
| `window_kernel.c` | compiles `../window/pa1q_window.c` into the module, so host and phone run the same layout code |
| `screen_kernel.c` | compiles `../window/pa1q_screen.c` into the module, so the stage fill and its bounds are the host-tested ones |
| `load.c` | the probe's loader: embeds the module, tries `finit_module`, `init_module`, the vendor context and `insmod`, then unloads |
| `go.c` | the handoff's loader: maps the inputs and passes their addresses to the module |
| `build.sh` | builds both modules, the stub blob and both loaders |
| `fetch.sh` | host side: read a physical range back through `peek`, 32 KiB at a time |
| `run.sh` | host side: push, jump, wait for the reset, fetch the channel that run fills |

## One phone session

```sh
injector/run.sh --plan      # the exact commands
FB=0xa1500000 injector/run.sh  # paint the screen, wait for the reset, fetch it
injector/run.sh --headless  # no framebuffer: fetch the embedded log
```

A bare painted run refuses: the default `0xa1500000` slice sits inside the
ADSP firmware image, and peeking it blind can abort the phone (the same
fault that killed the old panic-slice peek). Name it with `FB=` knowingly,
use `--screen` with `FB_PID`/`FB_VA` for the live scanout, or `--headless`.

`run.sh` leaves the Gunyah watchdog armed by default (`WDT` unset passes
`--wdt 0`): a hung or panicking XNU resets the phone about 25 s after the
jump, which is also what brings Linux back for the fetch. `WDT=1` disables
the watchdog before the jump (only on trees describing
`qcom,gh-watchdog`) so a painted screen stays up long enough to be read.

The jump paints the panic screen into `0xa1500000` (1088x1470, 35 text rows);
a headless jump writes the panic text into the phone's ramoops region. That
region is AP-owned reserved RAM firmware allocates from `alloc-ranges` at
boot, so its address exists only at runtime: the module resolves it on every
load (`pa1q: ramoops <pa>+<bytes>`, the mailbox slice one page past the
region base, because pstore init on the next Linux boot rewrites the pmsg
zone's first 12 bytes at the base and would take the panic header's magic
with it), points the tree's pram pair at it before the jump, and
`run.sh --headless` reads the same line to fetch it back. The
tree built on the host names a placeholder slice in `adspslpi_region`
(`0x9ee00000..0xa4a00000`); that slice is the ADSP firmware image itself, and
AP reads into it abort on the fabric, which is what killed `insmod peek`
there. Never peek the placeholder on the phone. The Samsung `adsp.mdt`
(NON-HLOS) shows why: every PT_LOAD segment carries
`QCOM_MDT_RELOCATABLE` (BIT(27) in `p_flags`), so the vendor MDT loader
places each segment at `region_base + (p_paddr - 0x9f300000)` and refuses
any segment past `mem_size`. The live region (`0x9ee00000 + 0x5c00000`,
above) fits the `0x5c00000` image span exactly -- the vendor DTB's
`0x3a80000` would refuse the tail -- and relocated segment 37 (R+X code,
`0xa1a00000..0xa236c000` by `p_paddr`) spans `0xa1500000..0xa1ec6000`
physically: the fb slice `0xa1500000` is its first byte and the old panic
slice `0xa1b80000` sits `0x680000` inside it, so AP reads of DSP code abort
and painting the fb slice writes running DSP code. The allocation is
deterministic (top-down memblock, fixed node order), so the same address
comes back on the next boot of the same firmware -- which is what lets a
post-jump fetch find the log XNU wrote. ABL does not zero the region on
that reboot either: `abl.elf`'s LinuxLoader never names ramoops, and its
`/reserved-memory` code only reads `reg` of `no-map` children to compute
RAM partitions and patches splash/demura `reg` properties -- the pstore
page zap is the only contents rewrite, which the one-page offset already
avoids. The DXE stage before it (`uefi_a`, three nested FV layers, 187
files) has no ramoops/pstore/scrub strings at all once decompressed, and
its driver list has no memory-init scrubber; the ramoops address is a
memblock allocation ABL's DT creates after DXE has run. Neither channel survives the
next jump, so `run.sh` fetches it before anything else. Nothing else
writes this region under the board args: Pagani's own RamoopsLog stays
off without `pagani-ramoops=1` (its headless panic path then records
nothing itself and returns), so the standard embedded-panic save into
pram is the only writer -- do not add `pagani-ramoops` to a headless
run's args without rethinking the mailbox placement. The screen needs 630 px to reach the
`MESSAGE` line (`BootProgress.c`, row 11/12) and 1470 px to also reach the
register block, which is why the frame is that tall.

The panel is command-mode (the bootloader leaves DSI in CMD_MODE_EN with
the DMA trigger on software), and INTF_1's tear-check autorefresh resends
the scanned buffer every frame while it stays enabled -- the board args
set no `pagani-te-ar-off`, and XNU's CPU display path writes buffer 0
with no flush. BootProgress paint therefore becomes visible with no
latch step exactly when `fb` is the buffer the pipes already scan
(`FB_PID`/`FB_VA` live scanout); paint into the spare `FB` is proof by
peek only, never by eye. `--kick` (PREPARE/FLUSH/START before the jump)
covers the module's own bar frame the same way.

The two channels are exclusive. With a framebuffer, `boot_progress_panic()`
paints the panic and halts (or the hypervisor watchdog resets), so XNU never
runs `SavePanicInfo` and the embedded log stays empty; `run.sh` therefore
fetches the screen and does not require a log. With no framebuffer the handler
returns and XNU writes the whole panic -- message, backtrace, assert site -- into
the log, which is the only channel `run.sh --headless` reads. The default
cmdline leaves out the ramoops arguments: nothing in this tree decodes that
area, and the watchdog reset already supplies the readback.

Use `--headless` when the screen shows only "panic entry reached" and the message is the
thing that is missing.

