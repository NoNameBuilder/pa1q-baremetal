# What each device step can touch

Written 2026-11-27, from the source in this tree. The author has run no device
command since 2026-11-26; the owner ran the 2026-11-27 resolver dry run and its
log is recorded below. Everything else is a reading of the code, not a
measurement of the phone.

This file exists because "the tests pass" is not a safety argument. It lists,
per command, exactly what is written, which kernel paths are entered, what
failure looks like, and what remains unproven. If a claim here is wrong, the
command that depends on it is wrong too.

## The short version

* No path in `pa1qscan` or `pa1q_handoff.ko` writes a partition, a boot
  partition, a fuse, a PMIC/regulator/clock register, or a GPIO.
* The only display changes are `SETCRTC` (a mode the panel already advertised
  or was already running) and painting a buffer the display scans.
* The only memory writes are: the tool's own dma-buf; the module's `vmalloc`
  copies of the payload, its scratch buffer, the window it claimed from free
  System RAM, a stack page and identity-map tables the kernel allocated for
  the jump, and the framebuffer region only when it is named with `fb=`. With
  `fb_pid=`/`fb_va=` the module only reads that process's page tables.
* `--go` is different in kind: it stops the other CPUs and transfers the SoC
  to XNU. After that branch nothing in this tree runs, and nothing in this
  tree bounds what XNU's drivers do. That step is unbounded by construction.

## Commands

### `pa1qscan` with no `--paint` (query)

Writes: nothing. It opens `/dev/dri/card0`, issues read-only DRM ioctls
(`GETRESOURCES`, `GETCONNECTOR`, `GETENCODER`, `GETCRTC`, `GETPLANERESOURCES`,
`GETPLANE`, `OBJ_GETPROPERTIES`, `GETPROPERTY`, `GETPROPBLOB`), lists
`/dev/dma_heap`, and exits. It does not take DRM master.

Failure mode: an ioctl returns `EINVAL`/`ENOENT` and the tool prints it.

### `pa1qscan --plan FILE` (record the live display)

Writes: `FILE` on the filesystem. Nothing else. Same ioctls as the query, plus
the primary plane's format list and `IN_FORMATS` blob. Runs while the composer
still owns the display, so it needs no master and changes no modeset state.

Failure mode: a file cannot be created, or the CRTC is not in the resource
list; both are reported before anything else happens.

### `pa1qscan --paint C --plan-file FILE`

Writes:

* one colour into a buffer it allocated itself (`DMA_HEAP_IOCTL_ALLOC` from
  `/dev/dma_heap/<name>`, or `CREATE_DUMB`), through its own `mmap`;
* DRM state: `SET_MASTER`, `PRIME_FD_TO_HANDLE`, `ADDFB2`, `SETCRTC` with the
  recorded CRTC, connector and mode. Master is released by the kernel when the
  process exits or is killed and its fd closes; the tool has no `DROP_MASTER`
  call and no cleanup path that runs after `SETCRTC`.

Kernel paths: the DRM atomic commit path (`drm_mode_setcrtc` ->
`drm_atomic_commit` -> SDE/DPU atomic check and commit), the dma-buf heap
allocator, and the pagemap read that reports the physical address.

What it cannot do: invent a timing (the mode is the recorded
`drm_mode_modeinfo`, or the panel's advertised mode when the CRTC is off),
write a register, change a regulator, or write outside its own buffer. If the
primary plane's format table does not list XRGB8888 with the linear modifier,
it refuses before `SETCRTC`.

Failure modes: `EINVAL` from `SETCRTC` (nothing changed), a black panel until
the composer is restarted, a driver oops (reboot), or a hang (reboot).
Whether SDE accepts a linear primary plane at this mode has never been
observed on this phone.

### `pa1qgo` dry run (`go=0`)

Writes: nothing to the window. It copies the image, ADT, ramdisk and trust
cache into `vmalloc` buffers (reads from user pages), scans the ADT, claims a
window with `alloc_contig_range()` (MIGRATE_CMA when every pageblock in the
range is CMA, otherwise MIGRATE_MOVABLE), allocates a 64 KiB stack, computes
the layout, and calls `release_reservations()`, which returns the range to the
allocator and frees the stack.

`alloc_contig_range()` migrates pages inside the page allocator; that is the
normal kernel mechanism, not a raw write, and the dry run puts them back. The
dry run never takes the CMA-conversion fallback, so it cannot leave pageblocks
changed.

Kernel paths: kprobe registration to resolve `kallsyms_lookup_name`, the page
allocator, memblock, CMA. When `pa1qgo` can read the four addresses from
`/proc/kallsyms` it passes them in (`kln_idmap`, `kln_stop`, `kln_clean`,
`kln_font`) and the module skips the kprobe entirely, so no kernel text is
patched. No CPU is parked, no cache is cleaned, no stub is copied, no
hypervisor call is made.

With `fb_pid=N fb_va=ADDR`, the dry run also resolves the live scanout
mapping. For a `VM_IO|VM_PFNMAP` VMA it reads process `N`'s page tables under
`mmap_lock` and calls `follow_pfn()` page by page; for a normal mapping it
briefly gets the pages with `get_user_pages_remote()` and drops the references.
Either way it checks that one VMA covers the frame, that every page is System
RAM, and that the PFNs are one contiguous run; anything else is refused before
the window is claimed. It reads PTEs and page metadata only: it does not map,
clean or write the buffer. This exists because the phone's `pagemap` hides PFNs
from root (KernelSU's capability check is against the init user namespace),
while the page tables still name them.

On success the module keeps one `mm_users` reference until it returns. If
`pa1qscan` dies after the resolve, `exit_mmap()` is deferred, so the VMA and
its dma-buf cannot be freed and reused before the stub runs. A dry run drops
the reference on the way out; the jump never returns.

Once resolved, the frame is added to the window search's exclusion list. The
buffer is ordinary System RAM by then, so it is not in the tree's
reserved-memory list; without this, the largest hole could put XNU's image on
top of the pixels the DPU is scanning. If the list is full the search proceeds
unexcluded, and the guard after the layout refuses to hand XNU a frame that
overlaps the window.

### `pa1qgo --bar` (paint test)

With no `fb=`: prints the splash region and returns 0. It does not write it.

With `fb=ADDR`: `memremap(ADDR, bytes, MEMREMAP_WB)`, paints `height/16` rows,
returns. The write is exactly the region named on the command line.

### `pa1qgo --go`

Order: claim the window and allocate the stack; zero and clean the stack page;
map the window; build the identity map for the stub; optionally map `fb=`;
write the payload into the window; stop the other CPUs (`smp_send_stop`);
copy the stub; paint `fb=` if given; clean the payload and stub to the point
of coherency; invalidate the I-cache; issue the Gunyah watchdog SMC
(`SMC #0`, control `0x86000005`, `w1=2`); branch to the stub.

Writes: the claimed window (free System RAM at claim time), the stack page,
the identity-map tables, the `fb=` region if given, and the hypervisor's
watchdog state via the SMC.

At each step the module fills the whole panel with a different colour and writes
the step over it with the kernel's 8x16 font: red (framebuffer mapped), orange
(window laid out), yellow (CPUs parked), green (stub copied), cyan (cache
clean), blue (watchdog off, branch next). The framebuffer is mapped and painted
red first, before the window and the identity map, so a panel that never turns
red means the mapping hung. A full-frame fill is used because a strip is easy to
miss on a phone held at arm's length. The colour left on the panel is the last
step reached; text means XNU's console took over. XNU's own stages are inside
the kernel and are not painted by this module.

Failure modes: the window claim is wrong and the payload lands in live memory
(the one path from this code to persistent corruption); the jump faults and
the phone hangs until the watchdog or a manual reset; XNU starts and then
faults for its own reasons; the display is left in an undefined state.

After the branch there is no return path. Recovery is a reboot.

## Why "bricked" is a different claim

Persistent hardware damage needs a write to something that survives a power
cycle: a partition, a bootloader, a fuse, or an out-of-spec electrical state.
No code here opens a block device, writes a fuse, or programs a PMIC,
regulator or clock. The display timing is the one the panel already used.

Two paths are outside that statement:

1. **The Gunyah SMC.** The hypervisor's watchdog interface is not documented
   to me. `0x86000005` with `w1=2` is what the tree uses; I cannot prove a
   wrong argument is harmless, only that it is a single call with a fixed
   value and that the code path has no other SMC.
2. **`--go`.** Once XNU runs, its drivers own the hardware. Anything they do
   is not bounded by this analysis.

And one path can cause persistent *software* damage without any of that: if
the window claim ever includes memory that something else still owns, the
payload overwrite can corrupt page cache or filesystem metadata before the
phone crashes. That is why the claim checks `memblock` reservations and every
`reserved-memory` child, and why the dry run exists. It is validated against
a memory map, not against every DMA master.

## What the host gates establish, and what they do not

`test-all.sh` covers: the boot_args/window layout, the bootstrap page tables,
the kernel vector table, an XNU boot under QEMU with a real stub, the Linux
module's dry run against the phone's own `Image`, the bar path, the framebuffer
path, and 106 host assertions around the DRM tool with a fake kernel. The
framebuffer geometry is a set of module parameters, so QEMU also feeds it a
2^32x2^32 frame and a stride shorter than the row: both must be refused before
anything is mapped or painted.
`safety/check.sh` mechanically re-checks the first two claims in this file: no
register, block-device or file-write primitive in the phone-side sources, and
`memremap()` only for the window and a framebuffer named with `fb=`.
The window, ADT and scanout harnesses also run under ASan/UBSan, and every
truncated prefix of the generated ADT and of the real kernel image must be
handled without reading past it. The fake card's `SETCRTC` rejects any mode
that is not the one it handed out, so a replayed plan cannot change a timing.

It does not cover: the SM8750 GIC, the phone UART, Gunyah EL2, RKP/KDP/DEFEX,
the phone watchdog, the phone's 21-bank/57-reserved memory map, the DPU
scanout, the data cache, or any electrical behaviour. QEMU answers questions
about my code; it says nothing about this SoC. `docs/harness-fidelity.md`
separates the phone's own inputs and the measured code coverage from the blocks
that no host test can reach.

## Unproven, in order of how much a device run depends on it

1. SDE accepts a linear XRGB8888 primary plane at 1080x2340. The tool now
   reads the plane's format table first, so the phone can answer this without
   a modeset.
2. The composer's live `drm_mode_modeinfo` round-trips through `SETCRTC`
   unchanged.
3. A `/dev/dma_heap` heap returns one physically contiguous run. `pa1qscan`'s
   pagemap read could not answer on the phone (PFNs hidden from root), so the
   module resolves `fb_pid`/`fb_va` instead. The owner's 2026-11-27 dry run
   resolved the held `qcom,display` buffer to `0xc8400000`, 10,183,680 bytes,
   2,487 pages, **one run**; the module refused nothing and the dry run wrote
   nothing.
4. The window claim picks a hole no DMA master writes into. The allocator path
   itself has run on the phone: the 2026-11-25 dry run claimed
   `0xae0c00000 + 256 MiB` from `0x980000000..0xb00000000` after 123 probes.
   The dry run never writes the window, so what is unproven is that the range
   is clear of every DMA master at jump time, not that it can be claimed.
5. Gunyah accepts the watchdog SMC and disabling the watchdog is harmless. The
   SMC executed on the 2026-11-26 `--go` attempt and the phone continued to the
   stub, so the call itself returns; whether a disabled watchdog is harmless
   over a longer run is not proven.
6. XNU's arm64 entry survives on this SoC. The 2026-11-26 `--go` reset was the
   kCFI fault, found and fixed in the Linux harness; the splash-write reset
   (never explained) is the other. Neither attempt reached XNU far enough to
   say the entry works.
7. `smp_send_stop()` leaves the display controller in a state XNU's driver can
   take over. It ran on the `--go` attempt and did not hang there, but nothing
   after it has been observed on the phone.
8. The phone's memory map matches what the harness can reproduce.

None of these are resolved by more host testing. Items 1 and 3 are cheap to
answer read-only; items 4-8 are not.
