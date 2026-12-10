#!/bin/sh
# Host test of board/check.sh modes: a typoed argument is a usage error (not
# an overlay-only pass), and --firmware takes the first FDT that parses and
# carries the panel node, bounded by the file size.
#
#   ./test-check.sh
#
# OUT names the work directory (default out/). Skips without dtc.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
dtc=${DTC:-dtc}
command -v "$dtc" >/dev/null 2>&1 ||
    { echo "board-check-test: skipped (no $dtc)"; exit 0; }
work=$out/test-check
rm -rf "$work"
mkdir -p "$work"
trap 'rm -rf "$work"' EXIT INT TERM

fail=0

# A typoed mode must refuse, never print the overlay-only pass.
rc=0
OUT="$work/check-out" "$here/check.sh" --firmwere "$work/x" >"$work/typo.log" 2>&1 || rc=$?
if [ "$rc" != 2 ]; then
    echo "board-check-test: FAIL: a typoed mode gave rc $rc, not 2" >&2
    fail=1
fi
grep -q "usage:" "$work/typo.log" ||
    { echo "board-check-test: FAIL: a typoed mode was not refused by name" >&2; fail=1; }
if grep -qF "board: pass" "$work/typo.log"; then
    echo "board-check-test: FAIL: a typoed mode still printed the overlay pass" >&2
    fail=1
fi

# A partition-shaped file: junk, the genuine panel DTB, then a bogus FDT
# magic whose claimed span holds the panel string but which does not parse.
# The old last-match-wins walk picked the bogus candidate and failed.
cat >"$work/panel.dts" <<'EOF'
/dts-v1/;
/ {
    panel {
        qcom,mdss-dsi-panel-name = "PA1_S6E3FAE_AMB616FL03";
        qcom,mdss-dsi-panel-width = <0x438>;
        qcom,mdss-dsi-panel-height = <0x924>;
    };
    panel0 { qcom,mdss-dsi-panel-framerate = <0x78>; };
    panel1 { qcom,mdss-dsi-panel-framerate = <0x50>; };
    panel2 { qcom,mdss-dsi-panel-framerate = <0x3c>; };
    panel3 { qcom,mdss-dsi-panel-framerate = <0x30>; };
    panel4 { qcom,mdss-dsi-panel-framerate = <0x1e>; };
    panel5 { qcom,mdss-dsi-panel-framerate = <0x18>; };
    panel6 { qcom,mdss-dsi-panel-framerate = <0x0a>; };
};
EOF
"$dtc" -I dts -O dtb -o "$work/panel.dtb" "$work/panel.dts" 2>/dev/null || {
    echo "board-check-test: FAIL: cannot build the panel DTB fixture" >&2
    exit 1
}
{
    printf 'junk-junk-junk'
    cat "$work/panel.dtb"
    printf '\320\015\376\355\000\000\010\000'
    printf 'PA1_S6E3FAE_AMB616FL03 bogus candidate padding here'
} >"$work/partition.bin"

if ! OUT="$work/check-out" "$here/check.sh" --firmware "$work/partition.bin" \
        >"$work/firmware.log" 2>&1; then
    echo "board-check-test: FAIL: the genuine FDT was not selected" >&2
    sed -n '1,20p' "$work/firmware.log" >&2
    fail=1
fi
grep -q "carries the same panel" "$work/firmware.log" ||
    { echo "board-check-test: FAIL: firmware mode did not confirm the panel" >&2; fail=1; }

[ "$fail" -eq 0 ] || exit 1
echo "board-check-test: pass"
