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

here=$(cd "$(dirname "$0")" && pwd)
dts="$here/pa1q-overlay.dts"
out=${OUT:-"$here/out"}
dtc=${DTC:-dtc}

command -v "$dtc" >/dev/null 2>&1 || { echo "board: missing $dtc" >&2; exit 1; }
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
need() {
    n=$(grep -c -F -- "$1" "$out/pa1q-overlay.check.dts" || true)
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
# entry moved to the root all passed.
assoc=$(awk '
    function clear(dd) {
        w[dd] = h[dd] = f[dd] = sw[dd] = sh[dd] = lm[dd] = en[dd] = 0
        sn[dd] = ""; smn[dd] = ""; smx[dd] = ""; nm[dd] = ""
    }
    function nodename(line,  parts, n) {
        sub(/[ \t]*\{[ \t]*$/, "", line)
        sub(/^[ \t]+/, "", line)
        n = split(line, parts, /[ \t]+/)
        return parts[n]
    }
    function closeblk(  ok) {
        if (nm[d - 1] == "qcom,mdss-dsi-display-timings" && w[d]) {
            tnb++
            ok = h[d] && f[d] && sw[d] && sh[d] && lm[d] && en[d]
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
        d--
    }
    BEGIN { d = 0; tnb = 0; tbad = 0; snb = 0; sbad = 0 }
    {
        if ($0 ~ /\{[ \t]*$/) { d++; clear(d); nm[d] = nodename($0); next }
        if ($0 ~ /\};[ \t]*$/) { if (d > 0) closeblk(); next }
        if (index($0, "qcom,mdss-dsi-panel-width = <0x438>;")) w[d] = 1
        if (index($0, "qcom,mdss-dsi-panel-height = <0x924>;")) h[d] = 1
        if (index($0, "qcom,mdss-dsi-panel-framerate = <")) f[d] = 1
        if (index($0, "qcom,mdss-dsc-slice-width = <0x21c>;")) sw[d] = 1
        if (index($0, "qcom,mdss-dsc-slice-height = <0x3c>;")) sh[d] = 1
        if (index($0, "qcom,lm-split = <0x21c 0x21c>;")) lm[d] = 1
        if (index($0, "qcom,mdss-dsc-encoders = <0x02>;")) en[d] = 1
        if (index($0, "qcom,supply-name")) {
            match($0, /"[^"]*"/); sn[d] = substr($0, RSTART, RLENGTH)
        }
        if (index($0, "qcom,supply-min-voltage = <")) {
            match($0, /<[^>]*>/); smn[d] = substr($0, RSTART, RLENGTH)
        }
        if (index($0, "qcom,supply-max-voltage = <")) {
            match($0, /<[^>]*>/); smx[d] = substr($0, RSTART, RLENGTH)
        }
    }
    END { print tnb, tbad, snb, sbad }
' "$out/pa1q-overlay.check.dts" || true)
tnb=$(printf %s "$assoc" | cut -d" " -f1)
tbad=$(printf %s "$assoc" | cut -d" " -f2)
snb=$(printf %s "$assoc" | cut -d" " -f3)
sbad=$(printf %s "$assoc" | cut -d" " -f4)
if [ "$tnb" != 7 ] || [ "$tbad" != 0 ]; then
    echo "FAIL: timing blocks: want 7 timing nodes each carrying width/height/rate/DSC, found $tnb ($tbad incomplete)"
    fail=1
fi
if [ "$snb" != 4 ] || [ "$sbad" != 0 ]; then
    echo "FAIL: supply entries: want 4 entries each carrying its own name/min/max, found $snb ($sbad mismatched)"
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
        grep -q -F 'qcom,mdss-dsi-panel-name = "PA1_S6E3FAE_AMB616FL03";' "$out/pa1q-candidate.dts" || continue
        # Panel name alone does not accept the candidate: an earlier FDT
        # carrying the name with wrong geometry must not mask a later
        # genuine tree. Accept only a candidate that carries the name,
        # geometry and every refresh rate (presence: a tree that also
        # names a wrong width still carries the right one); remember
        # the first mismatch so the refusal when no candidate matches
        # still names the geometry fact.
        cand_bad=""
        grep -q -F 'qcom,mdss-dsi-panel-width = <0x438>;' "$out/pa1q-candidate.dts" ||
            cand_bad="FAIL: firmware panel is not 1080 wide"
        if [ -z "$cand_bad" ]; then
            grep -q -F 'qcom,mdss-dsi-panel-height = <0x924>;' "$out/pa1q-candidate.dts" ||
                cand_bad="FAIL: firmware panel is not 2340 high"
        fi
        if [ -z "$cand_bad" ]; then
            for hz in 0x78 0x50 0x3c 0x30 0x1e 0x18 0x0a; do
                grep -q -F "qcom,mdss-dsi-panel-framerate = <$hz>;" "$out/pa1q-candidate.dts" ||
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
