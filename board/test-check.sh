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

# A wrong overlay must FAIL the needs, and a 1-arg or 3-arg call is a usage
# error: the overlay-only pass must never mask either (check.sh argc case).
# check.sh resolves its overlay next to itself, so drive a scratch copy whose
# one supply-max-voltage was changed: that need must fail and exit 1.
mkdir -p "$work/badsoc"
cp "$here/check.sh" "$work/badsoc/check.sh"
cp "$here/pa1q-overlay.dts" "$work/badsoc/pa1q-overlay.dts"
grep -qF 'qcom,supply-max-voltage = <0x10c8e0>' "$work/badsoc/pa1q-overlay.dts" ||
    { echo "board-check-test: FAIL: overlay fixture lacks the expected rail line" >&2; exit 1; }
sed -i 's/qcom,supply-max-voltage = <0x10c8e0>/qcom,supply-max-voltage = <0x10c8e1>/' "$work/badsoc/pa1q-overlay.dts"
rc=0
OUT="$work/bad-out" "$work/badsoc/check.sh" >"$work/bad.log" 2>&1 || rc=$?
if [ "$rc" = 0 ] || grep -qF "board: pass" "$work/bad.log"; then
    echo "board-check-test: FAIL: a wrong overlay printed the overlay-only pass (rc $rc)" >&2
    fail=1
fi
grep -q "FAIL:" "$work/bad.log" ||
    { echo "board-check-test: FAIL: a wrong overlay reported no FAIL line" >&2; fail=1; }

# One or three arguments are usage errors, never an implicit mode.
for argc in 1 3; do
    if [ "$argc" = 1 ]; then
        set -- "$work/x"
    else
        set -- --firmware "$work/x" extra
    fi
    rc=0
    OUT="$work/argc-out" "$here/check.sh" "$@" >"$work/argc.log" 2>&1 || rc=$?
    if [ "$rc" != 2 ]; then
        echo "board-check-test: FAIL: $argc-arg call gave rc $rc, not 2" >&2
        fail=1
    fi
done

# A firmware FDT carrying the panel name but wrong geometry must be refused:
# the width/height/framerate greps in the firmware branch are load-bearing.
# Build the bad DTB from a DTS with width 0x439 (not 0x438) so the value the
# branch greps for is genuinely absent, unlike a strings-block byte flip.
sed 's/qcom,mdss-dsi-panel-width = <0x438>/qcom,mdss-dsi-panel-width = <0x439>/' \
    "$work/panel.dts" >"$work/panel-bad.dts"
grep -qF 'qcom,mdss-dsi-panel-width = <0x439>' "$work/panel-bad.dts" ||
    { echo "board-check-test: FAIL: bad-geometry fixture not built" >&2; exit 1; }
"$dtc" -I dts -O dtb -o "$work/panel-bad.dtb" "$work/panel-bad.dts" 2>/dev/null || {
    echo "board-check-test: FAIL: cannot build the bad-geometry DTB fixture" >&2
    exit 1
}
{
    printf 'junk-junk-junk'
    cat "$work/panel-bad.dtb"
} >"$work/badgeom.bin"
rc=0
OUT="$work/geom-out" "$here/check.sh" --firmware "$work/badgeom.bin" >"$work/geom.log" 2>&1 || rc=$?
if [ "$rc" = 0 ]; then
    echo "board-check-test: FAIL: a wrong panel geometry passed the firmware check" >&2
    fail=1
fi
grep -q "FAIL:" "$work/geom.log" ||
    { echo "board-check-test: FAIL: wrong panel geometry reported no FAIL line" >&2; fail=1; }

[ "$fail" -eq 0 ] || exit 1
echo "board-check-test: pass"
