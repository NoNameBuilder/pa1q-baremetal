#!/bin/sh
# Check the pa1q board overlay: compile it, read the numbers back, and assert them.
#
#   board/check.sh                     the overlay alone
#   board/check.sh --firmware FILE     also re-derive from the phone's firmware
#
# FILE is the partition that carries the Sun graphics DTB (the dump's
# `partitions/vm-bootsys_a`). The firmware mode finds the FDT that contains the
# PA1 panel string, extracts it, and checks that the overlay's panel facts come
# from it. It is optional because the dump is not in this repository.
#
# Needs dtc (DTC overrides it). OUT names the build directory. Nothing here
# touches a phone.
set -eu
# Byte-wise collation and ranges for every awk/grep/cut below: the numbers
# parsed here are ASCII, and a locale must not reorder digits against
# letters or fold case in a bracket range (mirrors qemu test.sh).
export LC_ALL=C

command -v dirname >/dev/null 2>&1 || { echo "board: missing dirname" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
dts="$here/pa1q-overlay.dts"
out=${OUT:-"$here/out"}
dtc=${DTC:-dtc}

# Every later external guarded by name up front: a missing dd/awk/cut
# otherwise surfaced as a bare 127 (or a misleading count FAIL) halfway
# through, after dtc had already compiled the overlay.
for tool in "$dtc" dirname mkdir rm cat awk cut wc tr grep od dd cmp; do
    command -v "$tool" >/dev/null 2>&1 || { echo "board: missing $tool" >&2; exit 1; }
done
# Only the documented forms run: a typoed first argument used to fall through
# to the overlay-only checks and print a pass for a firmware check that
# never happened.
case $# in
0) ;;
2) [ "$1" = "--firmware" ] || { echo "board: usage: check.sh [--firmware FILE]" >&2; exit 2; } ;;
*) echo "board: usage: check.sh [--firmware FILE]" >&2; exit 2 ;;
esac
mkdir -p "$out" 2>/dev/null ||
    { echo "board: cannot create OUT directory: $out" >&2; exit 1; }

rm -f "$out/pa1q-overlay.dtb" "$out/pa1q-overlay.check.dts"
"$dtc" -I dts -O dtb -o "$out/pa1q-overlay.dtb" "$dts" 2>"$out/dtc.log" || {
    cat "$out/dtc.log"
    echo "board: FAIL (the overlay does not compile)" >&2
    exit 1
}
"$dtc" -I dtb -O dts -o "$out/pa1q-overlay.check.dts" "$out/pa1q-overlay.dtb" 2>"$out/dtc-check.log" || {
    cat "$out/dtc-check.log"
    echo "board: FAIL (the compiled overlay does not decompile)" >&2
    exit 1
}

fail=0
# need PATTERN COUNT WHAT
# Trimmed-line equality: a pattern inside a string value (for example
# note = "qcom,mdss-dsi-panel-width = <0x438>;") is not the property.
need() {
    n=$(NEED_PAT="$1" awk '
        BEGIN { pat = ENVIRON["NEED_PAT"] }
        {
            sub(/\r$/, "")
            sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "")
            if ($0 == pat) c++
        }
        END { print c + 0 }
    ' "$out/pa1q-overlay.check.dts" 2>/dev/null || true)
    # A grep error (missing decompiled DTS) yields an empty count, and
    # `[ "" -ne N ]` errors false in the if below -- every need would pass.
    case $n in
    ''|*[!0-9]*)
        echo "FAIL: $3: cannot count '$1' in the decompiled overlay"
        fail=1
        return
        ;;
    esac
    if [ "$n" -ne "$2" ]; then
        echo "FAIL: $3: want $2 of '$1', found $n"
        fail=1
    fi
}

# Root compatible selects the base DTB this overlay applies to (firmware
# matches on it); a drift here silently targets another SoC's base tree.
need 'compatible = "samsung,pa1q", "qcom,sun";' 1 "root compatible pa1q/sun"

# Panel: the part number, the geometry, and all seven refresh rates.
need 'qcom,mdss-dsi-panel-name = "PA1_S6E3FAE_AMB616FL03";' 1 "panel name"
need 'qcom,mdss-dsi-panel-width = <0x438>;' 7 "panel width 1080"
need 'qcom,mdss-dsi-panel-height = <0x924>;' 7 "panel height 2340"
for hz in 0x78 0x50 0x3c 0x30 0x1e 0x18 0x0a; do
    need "qcom,mdss-dsi-panel-framerate = <$hz>;" 1 "refresh $hz Hz"
done
# DSC: two encoders, 540-pixel slices, 60-row slices.
need 'qcom,mdss-dsc-slice-width = <0x21c>;' 7 "DSC slice width 540"
need 'qcom,mdss-dsc-slice-height = <0x3c>;' 7 "DSC slice height 60"
need 'qcom,lm-split = <0x21c 0x21c>;' 7 "DSC split 540/540"
need 'qcom,mdss-dsc-encoders = <0x02>;' 7 "DSC encoders 2"
need 'qcom,mdss-dsi-panel-type = "dsi_cmd_mode";' 1 "command mode"

# Panel reset line: TLMM gpio 98, active low.
need 'qcom,platform-reset-gpio = <0x07 0x62 0x00>;' 1 "panel reset gpio 98"

# Backlight range: the DCS dbv maximum and the level the bootloader starts at.
need 'qcom,mdss-dsi-bl-max-level = <0xfff>;' 1 "backlight max 0xfff"
need 'qcom,mdss-brightness-default-level = <0x9f6>;' 1 "backlight default 0x9f6"

# Touch: STMicroelectronics on QUPv3 SE4 (io base 0xa90000), CS 51, irq 162.
need 'compatible = "stm_spi";' 1 "touch compatible stm_spi"
need 'trusted-touch-io-bases = <0xa90000>;' 1 "touch SE4 io base"
need 'gpio_spi_cs = <0x07 0x33 0x00>;' 1 "touch CS gpio 51"
need 'gpio_irq = <0x07 0xa2 0x2001>;' 1 "touch irq gpio 162"
need 'max_coords = <0x1000 0x1000>;' 1 "touch 4096x4096"

# Rails: vddio 1.8, vdd 1.0-1.1, vci 3.0, tvdd 1.8.
need 'qcom,supply-name = "vddio";' 1 "vddio rail"
need 'qcom,supply-name = "vdd";' 1 "vdd rail"
need 'qcom,supply-name = "vci";' 1 "vci rail"
need 'qcom,supply-name = "tvdd";' 1 "tvdd rail"
need 'qcom,supply-min-voltage = <0x1b7740>;' 2 "1.8 V rails"
need 'qcom,supply-min-voltage = <0xf4240>;' 1 "vdd 1.0 V min"
need 'qcom,supply-max-voltage = <0x10c8e0>;' 1 "vdd 1.1 V max"
need 'qcom,supply-min-voltage = <0x2dc6c0>;' 1 "vci 3.0 V"
need 'qcom,supply-max-voltage = <0x1b7740>;' 2 "1.8 V rails max"
need 'qcom,supply-max-voltage = <0x2dc6c0>;' 1 "vci 3.0 V max"
need 'spi-max-frequency = <0x989680>;' 1 "touch spi frequency"

# Count-greps cannot see which node a fact belongs to: swapping the
# vdd/vci voltage pairs, or moving one timing width onto the parent
# panel node, keeps every count above. Walk the decompiled tree by
# brace depth instead, anchored to the container nodes: only direct
# children of qcom,mdss-dsi-display-timings count as timing blocks
# (each must carry width plus its own height/rate/DSC facts), and
# only direct children of dsi_panel_pwr_supply count as supply
# entries (each must carry its rail's own name/min/max pair). An
# unanchored walk counted a complete block anywhere in the tree, so
# facts moved onto the panel parent, into a timing child, or an
# entry moved to the root all passed. Singleton panel/touch facts
# are anchored the same way: the panel type/reset/backlight facts
# must sit on the panel-name node itself, and the touch io/CS/irq/
# max/spi facts on the stm_spi node itself. The timings container
# must sit under that panel-name node, every direct child of it
# counts (a widthless child is a block, not invisible), and each
# block's framerate value must match the rate in its node name.
# Property tests are trimmed-line equalities (or anchored at the
# line start), so a pattern inside a string value never counts.
assoc=$(awk '
    function clear(dd) {
        w[dd] = h[dd] = sw[dd] = sh[dd] = lm[dd] = en[dd] = 0
        fr[dd] = ""
        sn[dd] = ""; smn[dd] = ""; smx[dd] = ""; nm[dd] = ""
        ptype[dd] = preset[dd] = pblmax[dd] = pbldef[dd] = 0
        tio[dd] = tcs[dd] = tirq[dd] = tmaxc[dd] = tspi[dd] = 0
    }
    function nodename(line,  parts, n) {
        sub(/[ \t]*\{[ \t]*$/, "", line)
        sub(/^[ \t]+/, "", line)
        n = split(line, parts, /[ \t]+/)
        return parts[n]
    }
    function expectedrate(name) {
        if (name == "fhd120hs") return "<0x78>"
        if (name == "fhd80hs") return "<0x50>"
        if (name == "fhd60hs") return "<0x3c>"
        if (name == "fhd48hs") return "<0x30>"
        if (name == "fhd30hs") return "<0x1e>"
        if (name == "fhd24hs") return "<0x18>"
        if (name == "fhd10hs") return "<0x0a>"
        return ""
    }
    function closeblk(  ok, exprate) {
        if (nm[d - 1] == "qcom,mdss-dsi-display-timings") {
            tnb++
            exprate = expectedrate(nm[d])
            ok = w[d] && h[d] && exprate != "" && fr[d] == exprate && sw[d] && sh[d] && lm[d] && en[d]
            if (!ok) tbad++
        }
        if (nm[d - 1] == "dsi_panel_pwr_supply" && sn[d] != "") {
            snb++
            if (sn[d] == "\"vddio\"" || sn[d] == "\"tvdd\"")
                ok = (smn[d] == "<0x1b7740>" && smx[d] == "<0x1b7740>")
            else if (sn[d] == "\"vdd\"")
                ok = (smn[d] == "<0xf4240>" && smx[d] == "<0x10c8e0>")
            else if (sn[d] == "\"vci\"")
                ok = (smn[d] == "<0x2dc6c0>" && smx[d] == "<0x2dc6c0>")
            else ok = 0
            if (!ok) sbad++
        }
        if (panelid && id[d] == panelid) {
            paneldone = 1
            panelbad = (ptype[d] && preset[d] && pblmax[d] && pbldef[d]) ? 0 : 1
        }
        if (touchid && id[d] == touchid) {
            touchdone = 1
            touchbad = (tio[d] && tcs[d] && tirq[d] && tmaxc[d] && tspi[d]) ? 0 : 1
        }
        d--
    }
    BEGIN {
        d = 0; tnb = 0; tbad = 0; snb = 0; sbad = 0
        nopen = 0; panelid = 0; touchid = 0; tnc = 0
        panelbad = 1; touchbad = 1; paneldone = 0; touchdone = 0
    }
    {
        sub(/\r$/, "")
        t = $0
        sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t)
        if ($0 ~ /\{[ \t]*$/) {
            d++; clear(d); id[d] = ++nopen; nm[d] = nodename($0)
            if (nm[d] == "qcom,mdss-dsi-display-timings") tpar[++tnc] = id[d - 1]
            next
        }
        if ($0 ~ /\};[ \t]*$/) { if (d > 0) closeblk(); next }
        if (t == "qcom,mdss-dsi-panel-name = \"PA1_S6E3FAE_AMB616FL03\";") panelid = id[d]
        if (t == "compatible = \"stm_spi\";") touchid = id[d]
        if (t == "qcom,mdss-dsi-panel-type = \"dsi_cmd_mode\";") ptype[d] = 1
        if (t == "qcom,platform-reset-gpio = <0x07 0x62 0x00>;") preset[d] = 1
        if (t == "qcom,mdss-dsi-bl-max-level = <0xfff>;") pblmax[d] = 1
        if (t == "qcom,mdss-brightness-default-level = <0x9f6>;") pbldef[d] = 1
        if (t == "trusted-touch-io-bases = <0xa90000>;") tio[d] = 1
        if (t == "gpio_spi_cs = <0x07 0x33 0x00>;") tcs[d] = 1
        if (t == "gpio_irq = <0x07 0xa2 0x2001>;") tirq[d] = 1
        if (t == "max_coords = <0x1000 0x1000>;") tmaxc[d] = 1
        if (t == "spi-max-frequency = <0x989680>;") tspi[d] = 1
        if (t == "qcom,mdss-dsi-panel-width = <0x438>;") w[d] = 1
        if (t == "qcom,mdss-dsi-panel-height = <0x924>;") h[d] = 1
        if (t ~ /^qcom,mdss-dsi-panel-framerate = <[^>]*>;$/ && match(t, /<[^>]*>/))
            fr[d] = substr(t, RSTART, RLENGTH)
        if (t == "qcom,mdss-dsc-slice-width = <0x21c>;") sw[d] = 1
        if (t == "qcom,mdss-dsc-slice-height = <0x3c>;") sh[d] = 1
        if (t == "qcom,lm-split = <0x21c 0x21c>;") lm[d] = 1
        if (t == "qcom,mdss-dsc-encoders = <0x02>;") en[d] = 1
        if (t ~ /^qcom,supply-name = "[^"]*";$/) {
            match(t, /"[^"]*"/); sn[d] = substr(t, RSTART, RLENGTH)
        }
        if (t ~ /^qcom,supply-min-voltage = <[^>]*>;$/ && match(t, /<[^>]*>/)) {
            smn[d] = substr(t, RSTART, RLENGTH)
        }
        if (t ~ /^qcom,supply-max-voltage = <[^>]*>;$/ && match(t, /<[^>]*>/)) {
            smx[d] = substr(t, RSTART, RLENGTH)
        }
    }
    END {
        if (tnc == 0) tparbad = 1
        for (i = 1; i <= tnc; i++) if (tpar[i] != panelid) tparbad = 1
        print tnb, tbad, snb, sbad, panelbad + 0, touchbad + 0, tparbad + 0
    }
' "$out/pa1q-overlay.check.dts" || true)
tnb=$(printf %s "$assoc" | cut -d" " -f1)
tbad=$(printf %s "$assoc" | cut -d" " -f2)
snb=$(printf %s "$assoc" | cut -d" " -f3)
sbad=$(printf %s "$assoc" | cut -d" " -f4)
panelbad=$(printf %s "$assoc" | cut -d" " -f5)
touchbad=$(printf %s "$assoc" | cut -d" " -f6)
tparbad=$(printf %s "$assoc" | cut -d" " -f7)
if [ "$tnb" != 7 ] || [ "$tbad" != 0 ]; then
    echo "FAIL: timing blocks: want 7 timing nodes each carrying width/height/rate/DSC, found $tnb ($tbad incomplete)"
    fail=1
fi
if [ "$snb" != 4 ] || [ "$sbad" != 0 ]; then
    echo "FAIL: supply entries: want 4 entries each carrying its own name/min/max, found $snb ($sbad mismatched)"
    fail=1
fi
if [ "$panelbad" != 0 ]; then
    echo "FAIL: panel node: want type/reset/bl-max/bl-default on the panel-name node"
    fail=1
fi
if [ "$touchbad" != 0 ]; then
    echo "FAIL: touch node: want io/CS/irq/max/spi on the stm_spi node"
    fail=1
fi
if [ "$tparbad" != 0 ]; then
    echo "FAIL: timings parent: want the timings container under the panel-name node"
    fail=1
fi

if [ "${1:-}" = "--firmware" ]; then
    src=${2:-}
    [ -f "$src" ] || { echo "board: --firmware needs a file" >&2; exit 1; }
    [ -r "$src" ] || { echo "board: --firmware needs a readable file" >&2; exit 1; }

    # The panel string also appears as a filename in a filesystem image inside the
    # same partition, so a string hit is not enough. Walk every FDT magic instead,
    # and take the tree whose own bytes contain the panel node.
    magic=$(printf '\320\015\376\355')
    # Anchored trimmed-line presence, the same rule need() uses: a
    # pattern carried inside a string value (width 0x439 real, the
    # 0x438 pattern only in an x-note string) must not accept the
    # candidate. Presence (>= 1 anchored line) is kept from the
    # grep -F walk below, per its contract comment -- for the panel
    # name and the refresh rates. Geometry is anchored tighter below:
    # presence anywhere accepted the right width under a wrong parent
    # (a root-level extra node, a sibling timing block) while the
    # panel-name node carried no width at all, which the overlay's
    # own anchored walk (above) would refuse.
    cand_has() {
        awk -v pat="$1" '
            { t = $0; sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t); if (t == pat) found = 1 }
            END { exit(found ? 0 : 1) }
        ' "$out/pa1q-candidate.dts"
    }
    # cand_panel_has PATTERN: PATTERN present as a trimmed line inside
    # the panel-name node's subtree (the node itself or a descendant,
    # e.g. a timings container under it). Two passes over the same
    # decompile: the first finds that node's open/close lines (the
    # name may sit after a height line in the same node, so a single
    # forward pass watching for the name would miss earlier lines);
    # the second counts only lines inside that span.
    cand_panel_has() {
        awk -v pat="$1" '
            FNR == NR {
                t = $0; sub(/\r$/, "", t)
                if (t ~ /\{[ \t]*$/) { d++; id[d] = ++n; openln[id[d]] = FNR; next }
                if (t ~ /\};[ \t]*$/) { if (d > 0) { closeln[id[d]] = FNR; d-- } next }
                sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t)
                if (t == "qcom,mdss-dsi-panel-name = \"PA1_S6E3FAE_AMB616FL03\";")
                    panel = id[d]
                next
            }
            {
                if (!panel) next
                if (FNR <= openln[panel] || FNR > closeln[panel]) next
                t = $0; sub(/\r$/, "", t)
                sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t)
                if (t == pat) found = 1
            }
            END { exit(found ? 0 : 1) }
        ' "$out/pa1q-candidate.dts" "$out/pa1q-candidate.dts"
    }
    best=""
    mismatch=""
    srcsize=$(wc -c <"$src" | tr -d ' ')
    for off in $(grep -aob -F -- "$magic" "$src" | cut -d: -f1); do
        size=$(od -An -tu4 --endian=big -j $((off + 4)) -N4 "$src" | tr -d ' \n')
        [ -n "$size" ] || continue
        [ "$size" -ge 8 ] && [ "$size" -le 50000000 ] || continue
        [ $((off + size)) -le "$srcsize" ] || continue
        dd if="$src" of="$out/pa1q-candidate.dtb" bs=1 skip="$off" count="$size" status=none
        rm -f "$out/pa1q-candidate.dts"
        "$dtc" -I dtb -O dts -o "$out/pa1q-candidate.dts" "$out/pa1q-candidate.dtb" 2>/dev/null || continue
        # The compiled overlay itself is not firmware evidence: a
        # candidate byte-identical to it (as DTB, or as decompiled
        # DTS under different padding) carries the panel facts
        # tautologically. Skip it so a partition holding only the
        # overlay refuses instead of passing on its own homework --
        # and so it cannot mask a genuine tree behind it.
        if cmp -s "$out/pa1q-candidate.dtb" "$out/pa1q-overlay.dtb" ||
           cmp -s "$out/pa1q-candidate.dts" "$out/pa1q-overlay.check.dts"; then
            continue
        fi
        cand_has 'qcom,mdss-dsi-panel-name = "PA1_S6E3FAE_AMB616FL03";' || continue
        # Panel name alone does not accept the candidate: an earlier FDT
        # carrying the name with wrong geometry must not mask a later
        # genuine tree. Accept only a candidate that carries the name,
        # geometry and every refresh rate (presence: a tree that also
        # names a wrong width still carries the right one); remember
        # the first mismatch so the refusal when no candidate matches
        # still names the geometry fact.
        cand_bad=""
        cand_panel_has 'qcom,mdss-dsi-panel-width = <0x438>;' ||
            cand_bad="FAIL: firmware panel is not 1080 wide"
        if [ -z "$cand_bad" ]; then
            cand_panel_has 'qcom,mdss-dsi-panel-height = <0x924>;' ||
                cand_bad="FAIL: firmware panel is not 2340 high"
        fi
        if [ -z "$cand_bad" ]; then
            for hz in 0x78 0x50 0x3c 0x30 0x1e 0x18 0x0a; do
                cand_has "qcom,mdss-dsi-panel-framerate = <$hz>;" ||
                    { cand_bad="FAIL: firmware panel has no $hz Hz mode"; break; }
            done
        fi
        if [ -n "$cand_bad" ]; then
            [ -n "$mismatch" ] || mismatch=$cand_bad
            continue
        fi
        best=$off
        bestsize=$size
        break
    done
    if [ -z "$best" ]; then
        if [ -n "$mismatch" ]; then
            echo "$mismatch"
        else
            echo "FAIL: no FDT carries the PA1 panel node"
        fi
        exit 1
    fi

    dd if="$src" of="$out/pa1q-firmware.dtb" bs=1 skip="$best" count="$bestsize" status=none
    rm -f "$out/pa1q-firmware.dts"
    # Same bytes, same decompile as the walk: set -e covers a failure
    # here, and the geometry/refresh acceptance already passed above.
    "$dtc" -I dtb -O dts -o "$out/pa1q-firmware.dts" "$out/pa1q-firmware.dtb" 2>/dev/null
    echo "board: firmware at offset $best ($bestsize bytes) carries the same panel"
fi

if [ "$fail" -ne 0 ]; then
    exit 1
fi
echo "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)"
