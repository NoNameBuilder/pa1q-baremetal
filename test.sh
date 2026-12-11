#!/bin/sh
# Build and run the handoff harness.
#
# A small EL1 image ("the host", standing in for Linux) turns the MMU and the
# caches on, builds the boot_args, writes a magic into the window with the
# caches on, and calls the stub like a module would. The stub drops the MMU and
# the caches and branches into the payload, which checks every promise and
# switches QEMU off.
#
# It runs twice, because the caller has two ways to get the bar on screen:
#
#   stub    x4/x5 name the framebuffer and the stub paints and cleans it
#   module  the caller painted it through its own write-combining mapping and
#           passes x4 = 0, which is what pa1q_handoff does on the phone
#
# The payload checks the same bytes either way, so a stub that painted on a
# zero x4 (or skipped the clean on a real one) fails in one of the two runs.
#
#   ./test.sh            build, run both, assert the payload's PASS line
#
# Needs aarch64-linux-gnu-gcc, aarch64-linux-gnu-ld, aarch64-linux-gnu-objcopy,
# qemu-system-aarch64 and timeout. CC/LD/OBJCOPY/QEMU override the tool names;
# OUT names the build directory. Nothing here touches a phone.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-aarch64-linux-gnu-gcc}
ld=${LD:-aarch64-linux-gnu-ld}
objcopy=${OBJCOPY:-aarch64-linux-gnu-objcopy}
objdump=${OBJDUMP:-aarch64-linux-gnu-objdump}
qemu=${QEMU:-qemu-system-aarch64}

for tool in "$cc" "$ld" "$objcopy" "$objdump" "$qemu" timeout; do
    command -v "$tool" >/dev/null 2>&1 || { echo "baremetal: missing $tool" >&2; exit 1; }
done

mkdir -p "$out"
flags="-c -nostdlib -ffreestanding -fno-pic -fno-stack-protector"
"$cc" $flags -o "$out/entry.o" "$here/stub/entry.S"

# The module embeds the .stub section alone, so it has to be linked before it
# is cut out: on the relocatable object the two calls to pa1q_clean are still
# zero-offset and would branch to themselves inside the phone's window.
"$ld" -T "$here/stub/blob.ld" -e pa1q_handoff -o "$out/stub.elf" "$out/entry.o"
"$objcopy" -O binary --only-section=.stub "$out/stub.elf" "$out/stub.bin"
if [ ! -s "$out/stub.bin" ]; then
    echo "baremetal: FAIL: the stub blob is empty" >&2
    exit 1
fi
# od gets its own file and status check: in a pipeline under /bin/sh the
# grep alone decides, and a failed od (short read) would look exactly like
# "no unresolved branch".
od_status=0
od -An -tx4 -v "$out/stub.bin" >"$out/stub.dump" || od_status=$?
if [ "$od_status" != 0 ]; then
    echo "baremetal: FAIL: cannot dump the stub blob (od exit $od_status)" >&2
    exit 1
fi
if grep -qwE '94000000|14000000' "$out/stub.dump"; then
    echo "baremetal: FAIL: the stub blob has an unresolved branch" >&2
    exit 1
fi
# The I-cache invalidate and the TLB invalidate are the two instructions the
# runs below cannot observe (the harness leaves no stale line to catch), so
# their encodings are pinned in the blob: ic ialluis, tlbi vmalle1(is).
for word in d508751f d508871f; do
    grep -qw "$word" "$out/stub.dump" || {
        echo "baremetal: FAIL: the stub blob is missing $word (ic iallu / tlbi vmalle1)" >&2
        exit 1
    }
done
stub_bytes=$(wc -c < "$out/stub.bin")
echo "baremetal: stub blob $stub_bytes bytes, linked"

# The runs cannot observe cache/TLB/barrier semantics under TCG (stores reach
# RAM regardless), so the stub's invisible instructions are pinned by
# disassembly instead: the dc civac clean and its loop, both clean call
# sites' ranges, the dsb/isb sites, ic < msr sctlr < tlbi order inside
# pa1q_handoff, no raw .word padding, and both branches landing on
# pa1q_clean (the zero-offset grep above misses a wrong nonzero target).
"$objdump" -d "$out/stub.elf" > "$out/stub.dis" || {
    echo "baremetal: FAIL: cannot disassemble the stub blob" >&2
    exit 1
}
pin_fail() {
    echo "baremetal: FAIL: $1" >&2
    exit 1
}
if grep -q '\.word' "$out/stub.dis"; then
    pin_fail "the stub blob carries raw .word data (appended words are not instructions)"
fi
[ "$(grep -c 'd50b7e28' "$out/stub.dis")" = 1 ] ||
    pin_fail "dc civac (d50b7e28) count is not exactly 1 in the stub blob"
[ "$(grep -c 'd5033f9f' "$out/stub.dis")" = 4 ] ||
    pin_fail "dsb sy (d5033f9f) count is not exactly 4 in the stub blob"
[ "$(grep -c 'd5033fdf' "$out/stub.dis")" = 3 ] ||
    pin_fail "isb (d5033fdf) count is not exactly 3 in the stub blob"
# Round-11: the handoff jump is br x1 (the panel never returns; blr
# would write x30 dead). Encoding-only difference, pinned by text.
grep -Eq 'br[[:space:]]+x1[[:space:]]*$' "$out/stub.dis" ||
    pin_fail "the handoff branch (br x1) is missing"
[ "$(grep -Ec 'b[[:space:]]+[0-9a-f]+ <pa1q_clean>' "$out/stub.dis")" = 2 ] ||
    pin_fail "exactly two branches must target pa1q_clean"
grep -Eq 'add[[:space:]]+x9, x4, x5, lsr #4' "$out/stub.dis" ||
    pin_fail "the bar clean range add (x4 + x5/16) is missing in the stub blob"
grep -Eq 'add[[:space:]]+x9, x2, x3' "$out/stub.dis" ||
    pin_fail "the window clean range add (x2 + x3) is missing in the stub blob"
grep -Eq 'sub[[:space:]]+x11, x10, #0x1' "$out/stub.dis" ||
    pin_fail "the pa1q_clean line-mask sub (sub x11,x10,#1) is missing in the stub blob"
grep -Eq 'bic[[:space:]]+x8, x8, x11' "$out/stub.dis" ||
    pin_fail "the pa1q_clean line-rounding bic is missing in the stub blob"
grep -Eq 'add[[:space:]]+x8, x8, x10' "$out/stub.dis" ||
    pin_fail "the pa1q_clean advance add is missing in the stub blob"
grep -Eq 'cmp[[:space:]]+x8, x9' "$out/stub.dis" ||
    pin_fail "the pa1q_clean end compare is missing in the stub blob"
# Each clean call site loads its own range base into x8 (bar: x4, the
# framebuffer; window: x2) and returns to its own continuation: a
# swapped source or a return target landing past the second clean
# cleans the wrong range to PoC while the range adds above still pass.
grep -Eq 'mov[[:space:]]+x8, x4' "$out/stub.dis" ||
    pin_fail "the bar clean base load (mov x8, x4) is missing in the stub blob"
grep -Eq 'mov[[:space:]]+x8, x2' "$out/stub.dis" ||
    pin_fail "the window clean base load (mov x8, x2) is missing in the stub blob"
grep -Eq 'adr[[:space:]]+x30, 3c <' "$out/stub.dis" ||
    pin_fail "the bar clean return (adr x30 to the window clean) is missing"
grep -Eq 'adr[[:space:]]+x30, 50 <' "$out/stub.dis" ||
    pin_fail "the window clean return (adr x30 past both cleans) is missing"
grep -Eq 'cbz[[:space:]]+x4, 3c <' "$out/stub.dis" ||
    pin_fail "the no-framebuffer skip (cbz x4 to the window clean) is missing"
grep -Eq 'cbz[[:space:]]+x3, 50 <' "$out/stub.dis" ||
    pin_fail "the already-clean skip (cbz x3 past the window clean) is missing"
# A frame too small for one bar pair rounds the count to zero; that skip
# must land on the window clean too, not past it.
grep -Eq 'cbz[[:space:]]+x9, 3c <' "$out/stub.dis" ||
    pin_fail "the empty-bar skip (cbz x9 to the window clean) is missing"
# Existence pins above pass with the two cleans' segments swapped
# (base/end/return per site); assert strict order across both sites.
ord=$(awk '
    /<pa1q_handoff>:/ { h = 1 }
    h && m1 == "" && /mov[[:space:]]+x8, x4/ { m1 = NR }
    h && a1 == "" && /add[[:space:]]+x9, x4, x5, lsr #4/ { a1 = NR }
    h && r1 == "" && /adr[[:space:]]+x30/ { r1 = NR }
    h && /b[[:space:]]+[0-9a-f]+ <pa1q_clean>/ {
        bcount++
        if (bcount == 1) b1 = NR
        if (bcount == 2) b2 = NR
    }
    h && c3 == "" && /cbz[[:space:]]+x3, 50 </ { c3 = NR }
    h && m2 == "" && /mov[[:space:]]+x8, x2/ { m2 = NR }
    h && a2 == "" && /add[[:space:]]+x9, x2, x3/ { a2 = NR }
    h && r2 == "" && NR > r1 && /adr[[:space:]]+x30/ { r2 = NR }
    END { printf "%s %s %s %s %s %s %s %s %s", m1, a1, r1, b1, c3, m2, a2, r2, b2 }
' "$out/stub.dis")
read -r om1 oa1 or1 ob1 oc3 om2 oa2 or2 ob2 <<EOF
$ord
EOF
[ -n "$ob2" ] && [ -n "$om1" ] && [ "$om1" -lt "$oa1" ] && [ "$oa1" -lt "$or1" ] && \
[ "$or1" -lt "$ob1" ] && [ "$ob1" -lt "$oc3" ] && [ "$oc3" -lt "$om2" ] && \
[ "$om2" -lt "$oa2" ] && [ "$oa2" -lt "$or2" ] && [ "$or2" -lt "$ob2" ] ||
    pin_fail "clean call-site segments (base/end/return per site) are swapped"
# Order alone still passes with the two return labels swapped (2f<->3f):
# the first adr must land at the window clean, the second past both.
sed -n "${or1}p" "$out/stub.dis" | grep -Eq 'adr[[:space:]]+x30, 3c ' ||
    pin_fail "the bar clean return (first adr x30) does not land at the window clean"
sed -n "${or2}p" "$out/stub.dis" | grep -Eq 'adr[[:space:]]+x30, 50 ' ||
    pin_fail "the window clean return (second adr x30) does not land past both cleans"
# The clean loop must iterate while the cursor is below the end
# (b.cc/b.lo), not exit after the first line.
grep -Eq 'b\.cc[[:space:]]+98 <' "$out/stub.dis" ||
    pin_fail "the pa1q_clean loop branch (b.cc) is missing in the stub blob"
# The SCTLR value is the kexec INIT_SCTLR_EL1_MMU_OFF constant, both
# halves; and DminLine comes from CTR_EL0 bits 19:16 (IminLine is 3:0).
grep -Eq 'mov[[:space:]]+x9, #0x800' "$out/stub.dis" ||
    pin_fail "the SCTLR low half (movz #0x800) is missing in the stub blob"
grep -Eq 'movk[[:space:]]+x9, #0x3050, lsl #16' "$out/stub.dis" ||
    pin_fail "the SCTLR high half (movk #0x3050) is missing in the stub blob"
grep -Eq 'ubfx[[:space:]]+x10, x10, #16, #4' "$out/stub.dis" ||
    pin_fail "the DminLine extraction (ubfx #16, #4) is missing in the stub blob"
grep -Eq 'mrs[[:space:]]+x10, ctr_el0' "$out/stub.dis" ||
    pin_fail "the DminLine source (mrs x10, ctr_el0) is missing in the stub blob"
# The bar pair count rounds down to a whole pair (bic #7, rendered as
# and ~7): a #15 mask paints one pair short on panel sizes the
# harness geometries cannot tell apart.
grep -Eq 'and[[:space:]]+x9, x9, #0xfffffffffffffff8' "$out/stub.dis" ||
    pin_fail "the bar pair rounding (bic #7) is missing in the stub blob"
# The paint pointer is the full 64-bit fb_va (mov x11, x4, not w11),
# both pixels of a pair are the colour word (stp w10, w10), the clean
# step base is 4 (mov x11, #4, so 4<<n never skips a line), and the
# step is 4<<n (lsl x10, x11, x10) — swapped operands agree only
# when DminLine is 4 (the QEMU fixture).
grep -Eq 'mov[[:space:]]+x11, x4' "$out/stub.dis" ||
    pin_fail "the paint pointer load (mov x11, x4) is missing in the stub blob"
grep -Eq 'stp[[:space:]]+w10, w10, \[x11\], #8' "$out/stub.dis" ||
    pin_fail "the colour pair store (stp w10, w10) is missing in the stub blob"
grep -Eq 'mov[[:space:]]+x11, #0x4' "$out/stub.dis" ||
    pin_fail "the DminLine step base (mov x11, #4) is missing in the stub blob"
grep -Eq 'lsl[[:space:]]+x10, x11, x10' "$out/stub.dis" ||
    pin_fail "the DminLine step (lsl x10, x11, x10) is missing in the stub blob"
# The production bar colour (injector/build.sh) is what run.sh's
# stub-bar check reads back: both halves must disassemble as written.
# The default-colour blob above cannot see a mask slip (0xffff vs 0xff
# coincide at 0xFF0000FF), so compile the production colour separately.
"$cc" $flags -DPA1Q_BAR_COLOR=0xFF123456 -o "$out/entry-colour.o" "$here/stub/entry.S" ||
    pin_fail "the production-colour entry.o does not compile"
"$objdump" -d "$out/entry-colour.o" > "$out/stub-colour.dis" ||
    pin_fail "cannot disassemble the production-colour entry.o"
grep -Eq 'mov[[:space:]]+w10, #0x3456' "$out/stub-colour.dis" ||
    pin_fail "the production bar colour low half (#0x3456) is missing"
grep -Eq 'movk[[:space:]]+w10, #0xff12, lsl #16' "$out/stub-colour.dis" ||
    pin_fail "the production bar colour high half (#0xff12) is missing"
order=$(awk '/<pa1q_handoff>:/ { inh = 1 } /<pa1q_clean>:/ { inh = 0 }
    inh && /ic[[:space:]]+iallu/ { ic = NR }
    inh && /dsb[[:space:]]+sy/ { if (!dsb1) dsb1 = NR; dsb2 = NR }
    inh && /isb/ { if (!isb1) isb1 = NR; isb2 = NR }
    inh && /msr[[:space:]]+sctlr_el1/ { msr = NR }
    inh && /tlbi[[:space:]]+vmalle1/ { tlbi = NR }
    END { print ic, msr, tlbi, dsb1, isb1, dsb2, isb2 }' "$out/stub.dis")
set -- $order
[ $# = 7 ] || pin_fail "ic/dsb/isb/msr/tlbi order line is incomplete in pa1q_handoff"
for _n in "$@"; do
    case "$_n" in *[!0-9]*|'') pin_fail "a barrier/order instruction is missing inside pa1q_handoff" ;; esac
done
{ [ "$1" -lt "$2" ] && [ "$2" -lt "$3" ]; } ||
    pin_fail "ic iallu / msr sctlr_el1 / tlbi vmalle1 are out of order in pa1q_handoff"
{ [ "$1" -lt "$4" ] && [ "$4" -lt "$5" ] && [ "$5" -lt "$2" ]; } ||
    pin_fail "ic iallu must be followed by dsb sy then isb before msr sctlr_el1 in pa1q_handoff"
{ [ "$3" -lt "$6" ] && [ "$6" -lt "$7" ]; } ||
    pin_fail "tlbi vmalle1 must be followed by dsb sy then isb in pa1q_handoff"
# The blob is the .stub section alone: its size must be the section's size,
# so dropping --only-section (whole-ELF binary) cannot pass silently.
stub_sec=$("$objdump" -h "$out/stub.elf" | awk '$2 == ".stub" { print $3 }')
[ -n "$stub_sec" ] || pin_fail "no .stub section found in stub.elf"
[ "$stub_bytes" = "$((0x$stub_sec))" ] ||
    pin_fail "stub.bin ($stub_bytes bytes) is not the .stub section ($stub_sec bytes)"

# injector/enter.S is the module's last C call and no other oracle compiles
# it: the QEMU runs below exercise the stub, never the TTBR0/TCR swap or the
# jump-struct loads that feed it. Compile and disassemble it here and pin
# every load offset, the bic mask, the barrier encodings and count, and the
# documented order ttbr0 < tcr < isb < tlbi < dsb < isb < br.
"$cc" $flags -o "$out/enter.o" "$here/injector/enter.S" ||
    pin_fail "enter.o does not compile"
"$objdump" -d "$out/enter.o" > "$out/enter.dis" ||
    pin_fail "cannot disassemble enter.o"
for pat in 'msr[[:space:]]+ttbr0_el1, x0' 'mrs[[:space:]]+x9, tcr_el1' \
           'and[[:space:]]+x9, x9, #0xffffffffffffffc0' \
           'orr[[:space:]]+x9, x9, x1' 'msr[[:space:]]+tcr_el1, x9' \
           'mov[[:space:]]+x9, x2' 'ldp[[:space:]]+x0, x1, \[x9\]' \
           'ldp[[:space:]]+x2, x3, \[x9, #16\]' \
           'ldp[[:space:]]+x4, x5, \[x9, #32\]' \
           'ldr[[:space:]]+x6, \[x9, #48\]' 'ldr[[:space:]]+x7, \[x9, #56\]' \
           'mov[[:space:]]+sp, x6' 'br[[:space:]]+x7'
do
    grep -Eq "$pat" "$out/enter.dis" || pin_fail "enter.o is missing: $pat"
done
[ "$(grep -c 'd508871f' "$out/enter.dis")" = 1 ] ||
    pin_fail "enter.o tlbi vmalle1 count is not exactly 1"
[ "$(grep -c 'd5033f9f' "$out/enter.dis")" = 1 ] ||
    pin_fail "enter.o dsb sy count is not exactly 1"
[ "$(grep -c 'd5033fdf' "$out/enter.dis")" = 2 ] ||
    pin_fail "enter.o isb count is not exactly 2"
eorder=$(awk '/msr[[:space:]]+ttbr0_el1/ && !ttbr { ttbr = NR }
    /msr[[:space:]]+tcr_el1/ && !tcr { tcr = NR }
    /isb/ { if (!isb1) isb1 = NR; isb2 = NR }
    /tlbi[[:space:]]+vmalle1/ && !tlbi { tlbi = NR }
    /dsb[[:space:]]+sy/ && !dsb { dsb = NR }
    /br[[:space:]]+x7/ && !br { br = NR }
    END { print ttbr, tcr, isb1, tlbi, dsb, isb2, br }' "$out/enter.dis")
set -- $eorder
[ $# = 7 ] || pin_fail "pa1q_enter order line is incomplete"
for _n in "$@"; do
    case "$_n" in *[!0-9]*|'') pin_fail "a pa1q_enter instruction is missing" ;; esac
done
{ [ "$1" -lt "$2" ] && [ "$2" -lt "$3" ] && [ "$3" -lt "$4" ] && \
  [ "$4" -lt "$5" ] && [ "$5" -lt "$6" ] && [ "$6" -lt "$7" ]; } ||
    pin_fail "ttbr0 < tcr < isb < tlbi < dsb < isb < br order is broken in pa1q_enter"

# stub/handoff.inc is the ABI both sides are built from, so the harness
# cannot desync it by running: pin its offsets and harness addresses to the
# values the consumers assert (window/check-args.c boot_args offsets,
# harness/link.ld sections, the VA-0 trap descriptor in harness/host.S).
for kv in "BA_REVISION 0x000" "BA_VERSION 0x002" "BA_VIRTUALBASE 0x008" \
          "BA_PHYSICALBASE 0x010" "BA_MEMORYSIZE 0x018" \
          "BA_TOP_OF_KERNEL_DATA 0x020" "BA_VIDEO 0x028" \
          "BA_MACHINETYPE 0x058" "BA_DEVICETREE 0x060" \
          "BA_DEVICETREELENGTH 0x068" "BA_COMMANDLINE 0x06c" \
          "BA_BOOTFLAGS 0x470" "BA_MEMORYSIZEACTUAL 0x478" "BA_SIZE 0x480" \
          "WINDOW_PA 0x48000000" "ARGS_PA 0x48070000" "FB_PA 0x47000000" \
          "VA_OFFSET 0x40000000" "SCRATCH_PA 0x4A000000" "FB_WIDTH 128" \
          "FB_HEIGHT 128" "FB_ROW_BYTES 0x00000200"
do
    _name=${kv%% *}; _val=${kv##* }
    grep -Eq "^\.equ ${_name},[[:space:]]*${_val}([[:space:]]|$)" \
        "$here/stub/handoff.inc" ||
        pin_fail "$_name drifted in handoff.inc (want $_val)"
done

# The blob linker script's two ASSERTs are the only guard that the
# module jumps to pa1q_handoff at blob offset 0 and that the section
# is non-empty; deleting one still links and extracts the same blob
# here, so pin both lines exactly.
for _line in \
    'ASSERT(pa1q_handoff == 0, "pa1q_handoff is not at stub blob offset 0")' \
    'ASSERT(SIZEOF(.stub) > 0, "the stub section is empty")'
do
    grep -qxF -- "$_line" "$here/stub/blob.ld" ||
        pin_fail "blob.ld lost its exact line: $_line"
done

# injector/dpu_kick.c never runs here (no device tree, no MMIO), and
# safety/check.sh pins only the three writel strings and their count.
# Every CTL offset, pipe bit table, pick/kick guard and poll bound is
# therefore pinned by exact text: a wrong register offset or bit
# writes the flush into a neighbouring register and latches nothing,
# silently. Order: PREPARE, wmb, FLUSH, START, wmb.
for _pat in \
    '#define CTL_TOP                 0x014' \
    '#define CTL_START               0x01c' \
    '#define CTL_FLUSH               0x018' \
    '#define CTL_PREPARE             0x0d0' \
    '#define CTL_INTF_ACTIVE         0x0f4' \
    '#define CTL_FETCH_PIPE_ACTIVE   0x0fc' \
    '#define CTL_FLUSH_MASK_CTL      17' \
    'static const u32 vig_flush[4] = {0, 1, 2, 18};' \
    'static const u32 vig_fetch[4] = {16, 17, 18, 19};' \
    'static const u32 dma_flush[6] = {11, 12, 24, 25, 13, 14};' \
    'static const u32 dma_fetch[6] = {0, 1, 2, 3, 4, 5};' \
    'static const u32 lm_flush[PA1Q_MAX_LM] = {6, 7, 8, 9, 10, 20, 21, 27};' \
    'return active != 0xffffffffu && (active & dsi_intfs) != 0;' \
    'if (count > max) {' \
    'if (fetch & pipes[index].fetch) {' \
    'live_flush |= pipes[index].flush;' \
    'if (!live_flush) {' \
    'live_flush = all_flush;' \
    'live_flush |= mixer_flush | BIT(CTL_FLUSH_MASK_CTL);' \
    'if (mixer_flush) {' \
    'live_cmd = (readl(mdss + live_ctl_off + CTL_TOP) & BIT(17)) != 0;' \
    'return live_flush ? 0 : -ENODEV;' \
    'of_find_compatible_node(NULL, NULL, "qcom,sde-kms")' \
    'of_address_to_resource(np, 0, &res)' \
    'mdss = ioremap(res.start, mdss_bytes);' \
    'if (ctl_count <= 0 || intf_count <= 0 || sspp_count <= 0) {' \
    'if (mdss_bytes < 0x1000 || ctl_offs[index] > mdss_bytes - 0x1000 ||' \
    '(ctl_offs[index] & 3)) {' \
    'if (!strcmp(type, "dsi")) {' \
    'if (!dsi_intfs) {' \
    'if (!strcmp(type, "primary")) {' \
    'primary_ctls |= BIT(index);' \
    'if (strcmp(type, "primary")) {' \
    'if (index >= PA1Q_MAX_LM) {' \
    'mixer_flush |= BIT(lm_flush[index]);' \
    'if (vig < 4 && pipe_count < PA1Q_MAX_SSPP) {' \
    'pipes[pipe_count].fetch = BIT(vig_fetch[vig]);' \
    'pipes[pipe_count].flush = BIT(vig_flush[vig]);' \
    'all_flush |= BIT(vig_flush[vig]);' \
    'if (dma < 6 && pipe_count < PA1Q_MAX_SSPP) {' \
    'pipes[pipe_count].fetch = BIT(dma_fetch[dma]);' \
    'pipes[pipe_count].flush = BIT(dma_flush[dma]);' \
    'all_flush |= BIT(dma_flush[dma]);' \
    'if (!pipe_count) {' \
    'if (live) {' \
    'return 0;' \
    'live = true;' \
    'writel(1, mdss + live_ctl_off + CTL_PREPARE);' \
    'writel(live_flush, mdss + live_ctl_off + CTL_FLUSH);' \
    'writel(1, mdss + live_ctl_off + CTL_START);' \
    'polls++ < 1000) {' \
    'udelay(50);' \
    'if (!live || pick()) {' \
    'if (!live_cmd) {' \
    '& live_flush) ?' \
    '-ETIMEDOUT : 0;' \
    '& live_flush) &&' \
    'int pa1q_dpu_open(void);' \
    'int pa1q_dpu_kick(void);'
do
    grep -qF -- "$_pat" "$here/injector/dpu_kick.c" "$here/injector/dpu_kick.h" ||
        pin_fail "dpu_kick lost its exact text: $_pat"
done
_prep=$(grep -n 'CTL_PREPARE);' "$here/injector/dpu_kick.c" | cut -d: -f1 | head -1)
_flush=$(grep -n 'CTL_FLUSH);' "$here/injector/dpu_kick.c" | cut -d: -f1 | head -1)
[ -n "$_prep" ] && [ -n "$_flush" ] && [ "$_prep" -lt "$_flush" ] ||
    pin_fail "dpu_kick must write CTL_PREPARE before CTL_FLUSH"
[ "$(grep -c 'iounmap(mdss);' "$here/injector/dpu_kick.c")" = 2 ] ||
    pin_fail "dpu_kick must unmap on both the open-failure and close paths"

# -smp 1 is the contract's "one core running"; QEMU parks nothing else for us,
# so parking is the injector's job, not the stub's.
run_case() { # NAME, extra cppflags
    name=$1
    shift
    "$cc" $flags "$@" -I"$here/stub" -o "$out/host-$name.o" "$here/harness/host.S"
    "$cc" $flags "$@" -I"$here/stub" -o "$out/payload-$name.o" "$here/harness/payload.S"
    "$ld" -T "$here/harness/link.ld" -o "$out/pa1q-$name.elf" \
        "$out/host-$name.o" "$out/payload-$name.o" "$out/entry.o"

    set +e
    timeout 30 "$qemu" -M virt -cpu cortex-a76 -m 1024 -smp 1 -nographic -no-reboot \
        -kernel "$out/pa1q-$name.elf" >"$out/serial-$name.log" 2>&1
    status=$?
    set -e

    # A PASS followed by a hang (timeout 124) or a crash is not a pass: the
    # payload switches QEMU off, so a clean run exits 0. The PASS must be
    # the payload's own anchored line, and no FAIL line may appear beside it.
    if grep -q '^PA1Q PASS:' "$out/serial-$name.log" &&
       ! grep -q '^PA1Q FAIL:' "$out/serial-$name.log" &&
       [ "$status" = 0 ]; then
        grep "PA1Q" "$out/serial-$name.log" | sed "s/^/[$name] /"
        echo "baremetal: $name: pass (qemu exit $status)"
    else
        cat "$out/serial-$name.log"
        echo "baremetal: FAIL ($name, qemu exit $status); log in $out/serial-$name.log" >&2
        # Accumulate, do not exit here: callers ignore run_case's status, so
        # an in-function exit was the only thing stopping later cases from
        # masking this failure (and it hid the remaining diagnostics).
        fail=1
    fi
}
fail=0

# The stub's own run: blue bar, painted by the stub, cleaned by the stub.
# The module's run: the host paints green, passes x4 = 0, and the payload wants
# green back -- so a stub that painted anyway (blue) fails.
run_case stub -DPA1Q_BAR_COLOR=0xFF0000FF
run_case module -DPA1Q_HOST_PAINTS -DPA1Q_BAR_COLOR=0xFF00FF00
# Edge shapes of the same contract: a frame too small for one bar pair (the
# stub must skip, not write), x3 = 0 (the caller cleaned the window itself),
# and sizes that are not multiples of the rounding the bar/window cleans use.
run_case tiny -DPA1Q_TINY_FB -DFB_BYTES=64 -DPA1Q_BAR_COLOR=0xFF0000FF
run_case cleaned -DPA1Q_HOST_CLEANED -DPA1Q_BAR_COLOR=0xFF0000FF
run_case unaligned -DFB_BYTES=0x10040 -DWINDOW_SIZE=0x100400 -DPA1Q_BAR_COLOR=0xFF0000FF

if [ "$fail" != 0 ]; then
    echo "baremetal: FAIL" >&2
    exit 1
fi
echo "baremetal: pass"
