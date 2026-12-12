#!/bin/sh
# Preflight a phone device tree against the properties injector/handoff.c reads
# before it builds the handoff. It catches a firmware update that moves or
# re-encodes one of them while the change is still offline.
#
#   ./check-live-dt.sh PHONE.dtb
#   PA1Q_LIVE_DTB=PHONE.dtb ./check-live-dt.sh
#
# Needs dtc (DTC overrides it). Skips (exit 0) when no tree is named, so it
# can sit in test-all.sh without one.
set -eu
# Exactly zero or one argument names the tree (env fallback at zero). An
# explicit empty first argument used to skip rc 0 via ${1:-...}, and extra
# arguments were silently ignored after the first file.
if [ $# -gt 1 ]; then
    echo "usage: $0 [PHONE.dtb]" >&2
    exit 2
fi
if [ $# -eq 1 ] && [ -z "$1" ]; then
    echo "live-dt: empty tree path" >&2
    exit 2
fi
dtb=${1:-${PA1Q_LIVE_DTB:-}}
[ -n "$dtb" ] || { echo "live-dt: skipped (set PA1Q_LIVE_DTB to a phone DTB)"; exit 0; }
[ -f "$dtb" ] || { echo "live-dt: no such file: $dtb" >&2; exit 2; }
dtc=${DTC:-dtc}
# A named tree with no dtc is a failed preflight, not a skip: test-all sets
# PA1Q_LIVE_DTB only when the operator asked for exactly this check.
command -v "$dtc" >/dev/null 2>&1 ||
    { echo "live-dt: missing $dtc (set DTC to a dtc path)" >&2; exit 1; }

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
mkdir -p "$out"
dts=$out/live-dt.dts
table=$out/live-dt.table
"$dtc" -I dtb -O dts "$dtb" >"$dts" 2>/dev/null ||
    { echo "live-dt: cannot decompile $dtb" >&2; exit 2; }

# Flatten the tree to PATH|PROPERTY|VALUE, one property per line. The reader
# below rejoins fields 3..NF, so a pipe inside a string value is safe too.
awk '
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
{
    line = $0
    if (line ~ /^[ \t]*\/dts-v1\/;/ || line ~ /^[ \t]*\/memreserve\//) next
    if (line ~ /^[ \t]*\/[ \t]*\{/) { depth++; stack[depth] = "/"; next }
    if (line ~ /\{[ \t]*$/) {
        name = line
        sub(/\{[ \t]*$/, "", name)
        name = trim(name)
        while (sub(/^[A-Za-z0-9_]+:[ \t]*/, "", name)) { }
        depth++
        stack[depth] = trim(name)
        # A node row per se: an empty node (the watchdog often has no
        # properties at all) emits no property row, and presence checks by
        # node name would never see it.
        path = ""
        for (i = 1; i <= depth; i++) {
            if (stack[i] == "/") continue
            path = path "/" stack[i]
        }
        if (path == "") path = "/"
        print path "|<node>|"
        next
    }
    if (line ~ /^[ \t]*\}/) { if (depth > 0) depth--; next }
    if (depth > 0 && match(line, /^[ \t]*[A-Za-z0-9_,.#@-]+[ \t]*=/)) {
        text = line
        sub(/^[ \t]*/, "", text)
        eq = index(text, "=")
        prop = trim(substr(text, 1, eq - 1))
        val = substr(text, eq + 1)
        sub(/;[ \t]*$/, "", val)
        path = ""
        for (i = 1; i <= depth; i++) {
            if (stack[i] == "/") continue
            path = path "/" stack[i]
        }
        if (path == "") path = "/"
        print path "|" prop "|" trim(val)
    }
}' "$dts" >"$table"

status=0
awk -F'|' '
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function cells(v, a,   s) {
    s = v
    sub(/^</, "", s)
    sub(/>$/, "", s)
    return split(trim(s), a, /[ \t]+/)
}
function zero(v) { return v ~ /^0[xX]0*$/ || v ~ /^0+$/ }
function last(path,   a, n) { n = split(path, a, "/"); return a[n] }
function parent_of(path,   s) { s = path; sub(/\/[^\/]*$/, "", s); return s == "" ? "/" : s }
# The kernel encodes the reg of a node with the PARENT #address-cells /
# #size-cells, walking up the ancestors when the parent defines none
# (of_n_addr_cells/of_n_size_cells); the own cells of a node govern its
# children, and absent everywhere the binding defaults are 2/1.
function anc_prop(path, prop,   p, v) {
    p = parent_of(path)
    for (;;) {
        v = P[p, prop]
        if (v != "") return v
        if (p == "/") return ""
        p = parent_of(p)
    }
}
function smallnum(v,   t, i, d, c, n) {
    t = v; n = 0
    if (t ~ /^0[xX]/) {
        sub(/^0[xX]/, "", t)
        for (i = 1; i <= length(t); i++) {
            d = index("0123456789abcdef", tolower(substr(t, i, 1))) - 1
            if (d < 0) return -1
            n = n * 16 + d
        }
    } else {
        for (i = 1; i <= length(t); i++) {
            d = index("0123456789", substr(t, i, 1)) - 1
            if (d < 0) return -1
            n = n * 10 + d
        }
    }
    return n
}
BEGIN { fail = 0; n_gic = 0; n_psci = 0; have_wdt = 0; have_mem = 0;
        have_timebase = 0; first_timer = ""; first_gic = "";
        rootpsci = 0; psci_f10 = ""; psci_f02 = ""; psci_fbare = "" }
{
    v = $3
    for (i = 4; i <= NF; i++) v = v "|" $i
    P[$1, $2] = v
    # of_find_compatible_node returns the first match in tree order; the
    # handoff evaluates that one GIC node and ignores any later ones.
    if ($2 == "compatible" && v ~ /"arm,gic-v3"/) {
        gic[$1] = 1
        if (first_gic == "") first_gic = $1
    }
    # Mirror the handoff sources exactly, in its search order: the /psci
    # path, then the first node per fixed binding compatible. A prefix
    # match would pass "arm,psci-9.9", which the exact handoff list
    # ignores; a bare node named psci somewhere other than /psci is
    # likewise not a source.
    if ($1 == "/psci") rootpsci = 1
    if ($2 == "compatible") {
        if (v ~ /"arm,psci-1\.0"/ && psci_f10 == "") psci_f10 = $1
        if (v ~ /"arm,psci-0\.2"/ && psci_f02 == "") psci_f02 = $1
        if (v ~ /"arm,psci"/ && psci_fbare == "") psci_fbare = $1
    }
    # of_find_node_by_name matches the name before any @unit suffix, so a
    # qcom,gh-watchdog@0 node counts even with no compatible.
    if ($2 == "<node>") {
        wname = last($1); sub(/@.*$/, "", wname)
        if (wname == "qcom,gh-watchdog") have_wdt = 1
    }
    if ($2 == "compatible" && v ~ /"qcom,gh-watchdog"/) have_wdt = 1
    if ($2 == "device_type" && v ~ /^"memory"([, \t]|$)/) mem[$1] = 1
    if ($2 == "compatible" && v ~ /"arm,armv8-timer"/) {
        if (first_timer == "") first_timer = $1
    }
}
END {
    for (p in gic) {
        if (p != first_gic) continue
        n_gic++
        reg = P[p, "reg"]
        if (reg == "") { print "live-dt: FAIL: " p " has no reg"; fail = 1; continue }
        n = cells(reg, c)
        # Window width from the ancestor cell counts (see anc_prop). A
        # zero address or size window is not a GIC: cell count alone used
        # to pass an all-zero reg. Only the first two windows are
        # zero-checked: the handoff reads windows 0 and 1 only, so a zero
        # or ragged third window changes nothing it consumes.
        acv = anc_prop(p, "#address-cells")
        scv = anc_prop(p, "#size-cells")
        ac = sc = -1
        if (acv != "" && cells(acv, av) >= 1) ac = smallnum(av[1])
        if (scv != "" && cells(scv, sv) >= 1) sc = smallnum(sv[1])
        # Absent defaults to 2 (the binding encoding); an explicit
        # #address-cells = <0> on any ancestor is not absent -- defaulting
        # it to 2 let a 2/1-encoded reg pass a tree the handoff cannot
        # decode at all. (#size-cells explicit 0 already fails below via
        # size_zero.)
        if (acv == "" && ac < 1) ac = 2
        if (sc < 0) sc = 1
        width = ac + sc
        badwin = 0
        if (ac < 1 || n < 2 * width) {
            badwin = 1
        } else {
            for (w = 1; w + width - 1 <= n && w <= 2 * width; w += width) {
                addr_zero = 1; size_zero = 1
                for (i = 0; i < ac; i++) if (!zero(c[w + i])) addr_zero = 0
                for (i = 0; i < sc; i++) if (!zero(c[w + ac + i])) size_zero = 0
                if (addr_zero || size_zero) badwin = 1
            }
            # The handoff reads window 0 as the distributor and window 1 as
            # the redistributor and refuses a pair where the second does not
            # start at or after the first ends. Compose both addresses (and
            # the first size) as numbers and compare; cell-count checks alone
            # pass a swapped pair.
            if (!badwin) {
                a1 = 0; s1 = 0; a2 = 0
                for (i = 0; i < ac; i++) a1 = a1 * 4294967296 + smallnum(c[1 + i])
                for (i = 0; i < sc; i++) s1 = s1 * 4294967296 + smallnum(c[1 + ac + i])
                for (i = 0; i < ac; i++) a2 = a2 * 4294967296 + smallnum(c[width + 1 + i])
                if (a2 < a1 + s1) badwin = 2
            }
        }
        if (badwin == 2) {
            print "live-dt: FAIL: " p " reg " reg " windows are not distributor-then-redistributor"
            fail = 1
        } else if (badwin) {
            print "live-dt: FAIL: " p " reg " reg " has no usable address/size windows"
            fail = 1
        } else {
            print "live-dt: pass: " p " reg " reg
        }
        stride = P[p, "redistributor-stride"]
        if (stride == "") {
            print "live-dt: note: " p " has no redistributor-stride; the generated value is kept"
        } else {
            n = cells(stride, s)
            # The handoff reads at least the first two cells (length >= 8)
            # as the 64-bit stride and ignores any later cells.
            if (n >= 2 && zero(s[1]) && !zero(s[2])) {
                print "live-dt: pass: " p " redistributor-stride " stride " (two cells)"
            } else if (n == 1 && !zero(s[1])) {
                print "live-dt: pass: " p " redistributor-stride " stride
            } else {
                print "live-dt: FAIL: " p " redistributor-stride " stride " is not a usable value"
                fail = 1
            }
        }
    }
    # No GIC node: the handoff keeps the generated GIC (gic_present
    # unset), so this is a note, not a refusal. A present-but-unusable
    # node still refuses above, exactly as the handoff refuses the jump.
    if (n_gic == 0) { print "live-dt: note: no arm,gic-v3 node; the generated GIC is kept" }

    # Mirror the handoff: any method of at least 2 visible characters is
    # usable (an "hvc" prefix selects HVC, anything else is read as SMC),
    # so the exact binding spellings are not the acceptance test. Sources
    # are tried in handoff order (/psci, then the first node per
    # compatible string), and a source with no usable method falls
    # through to the next; with none usable the generated conduit is
    # kept, so this is a note, not a refusal.
    ncand = 0
    if (rootpsci) cand[++ncand] = "/psci"
    if (psci_f10 != "") cand[++ncand] = psci_f10
    if (psci_f02 != "") cand[++ncand] = psci_f02
    if (psci_fbare != "") cand[++ncand] = psci_fbare
    for (ci = 1; ci <= ncand && !n_psci; ci++) {
        p = cand[ci]
        m = P[p, "method"]
        if (length(m) >= 4 && substr(m, 1, 1) == "\"" &&
            substr(m, length(m), 1) == "\"") {
            n_psci = 1
            print "live-dt: pass: " p " method " m
        }
    }
    if (!n_psci) { print "live-dt: note: no usable PSCI method; the generated conduit is kept" }

    if (have_wdt) {
        print "live-dt: pass: qcom,gh-watchdog present"
    } else {
        print "live-dt: note: no qcom,gh-watchdog; --wdt 1 will skip the SMC"
    }

    for (p in mem) {
        have_mem++
        reg = P[p, "reg"]
        # A memory node with no reg contributes no range; the handoff
        # moves on and the iomem fallback carries memory.
        if (reg == "") { print "live-dt: note: " p " has no reg; the iomem fallback carries memory"; continue }
        n = cells(reg, c)
        # The handoff skips size-0 windows entirely (dram_bounds), so a reg
        # whose every window has size 0 yields no range at all -- the
        # placeholder case, whatever the addresses say. Decode window
        # sizes in the ancestor cell counts (absent defaults 2/1 like the
        # GIC path) instead of only all-zero cells.
        macv = anc_prop(p, "#address-cells")
        mscv = anc_prop(p, "#size-cells")
        mac = msc = -1
        if (macv != "" && cells(macv, av) >= 1) mac = smallnum(av[1])
        if (mscv != "" && cells(mscv, sv) >= 1) msc = smallnum(sv[1])
        if (macv == "" && mac < 1) mac = 2
        if (msc < 0) msc = 1
        usable = 0
        if (mac >= 1) {
            mwidth = mac + msc
            for (w = 1; w + mwidth - 1 <= n; w += mwidth) {
                size_zero = 1
                for (i = 0; i < msc; i++) if (!zero(c[w + mac + i])) size_zero = 0
                if (!size_zero) usable = 1
            }
            if (msc == 0) usable = 0
        }
        if (!usable) {
            print "live-dt: note: " p " reg is a placeholder; the bootloader fills it at runtime"
        } else {
            print "live-dt: pass: " p " reg " reg
        }
    }
    # No memory node at all: the handoff falls back to iomem ranges.
    if (have_mem == 0) { print "live-dt: note: no memory node; the iomem fallback carries memory" }

    # dtc decompiles a stringless model to the byte form ([00] for "",
    # [01] for a stray byte). of_property_read_string fails on both, so
    # neither counts as the root model the handoff reads.
    mv = P["/", "model"]
    if (mv ~ /^".+"$/) {
        print "live-dt: pass: root model " mv
    } else {
        print "live-dt: FAIL: root has no model"
        fail = 1
    }

    # Presence is not enough: a zero timebase divides by zero in the module.
    # The handoff reads cell 0 only, so a nonzero later cell cannot save a
    # zero first cell. But the handoff also falls through: CNTFRQ, then
    # /cpus, then the timer -- a zero source only fails the tree when no
    # other source carries a nonzero value. Failing on any zero source
    # refused trees whose fallback the module happily uses.
    zero_tb = ""
    tb = P["/cpus", "timebase-frequency"]
    if (tb != "") {
        tn = cells(tb, tc)
        if (tn == 0 || zero(tc[1])) {
            zero_tb = "/cpus timebase-frequency " tb " is zero"
        } else {
            have_timebase = 1
            print "live-dt: pass: /cpus timebase-frequency " tb
        }
    }
    # The handoff reads the first arm,armv8-timer node only
    # (of_find_compatible_node), so later timers cannot carry a zero
    # first clock: evaluate that one node, in tree order.
    if (first_timer != "") {
        p = first_timer
        tb = P[p, "clock-frequency"]
        if (tb != "") {
            tn = cells(tb, tc)
            if (tn == 0 || zero(tc[1])) {
                if (zero_tb == "") zero_tb = p " clock-frequency " tb " is zero"
            } else {
                have_timebase = 1
                print "live-dt: pass: " p " clock-frequency " tb
            }
        }
    }
    if (!have_timebase) {
        if (zero_tb != "") { print "live-dt: FAIL: " zero_tb; fail = 1 }
        # No tree source at all: the handoff reads CNTFRQ_EL0 first, which
        # an offline dtb cannot show, so absence is a note, not a refusal.
        else print "live-dt: note: no timebase source; CNTFRQ_EL0 carries it"
    } else if (zero_tb != "") {
        print "live-dt: note: " zero_tb "; another source carries it"
    }

    if (fail) { print "live-dt: FAIL" }
    else { print "live-dt: pass" }
    exit fail
}' "$table" || status=$?
# Keep the decompiled tree only when something failed, for the message to point
# at a real node.
if [ "$status" -eq 0 ]; then
    rm -f "$dts" "$table"
fi
exit "$status"
