#!/bin/sh
# Host test of board/check.sh modes: a typoed argument is a usage error (not
# an overlay-only pass), and --firmware takes the first FDT that parses and
# fully carries the panel (name, geometry, every refresh rate).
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
grep -qxF "board: usage: check.sh [--firmware FILE]" "$work/typo.log" ||
    { echo "board-check-test: FAIL: a typoed mode was not refused by name" >&2; fail=1; }
if grep -qF "board: pass" "$work/typo.log"; then
    echo "board-check-test: FAIL: a typoed mode still printed the overlay pass" >&2
    fail=1
fi

# A missing dtc is a failure (rc 1), never a skipped pass: check.sh needs
# dtc to compile or decompile anything, so silently skipping here would
# let a host with no dtc report the overlay checked when it never ran.
rc=0
OUT="$work/nodtc-out" DTC=dtc-missing-pa1q "$here/check.sh" >"$work/nodtc.log" 2>&1 || rc=$?
if [ "$rc" != 1 ]; then
    echo "board-check-test: FAIL: a missing dtc gave rc $rc, not 1" >&2
    fail=1
fi
grep -qF "board: missing dtc-missing-pa1q" "$work/nodtc.log" ||
    { echo "board-check-test: FAIL: a missing dtc was not refused by name" >&2; fail=1; }
if grep -qF "board: pass" "$work/nodtc.log"; then
    echo "board-check-test: FAIL: a missing dtc still printed the pass" >&2
    fail=1
fi

# A partition-shaped file: junk, a bogus FDT whose claimed 59-byte span
# fits the file (so it is actually extracted and fails to parse), then the
# genuine panel DTB. The walk must skip the parse failure and select the
# genuine tree.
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
    printf '\320\015\376\355\000\000\000\073'
    printf 'PA1_S6E3FAE_AMB616FL03 bogus candidate padding here'
    cat "$work/panel.dtb"
} >"$work/partition.bin"

if ! OUT="$work/check-out" "$here/check.sh" --firmware "$work/partition.bin" \
        >"$work/firmware.log" 2>&1; then
    echo "board-check-test: FAIL: the genuine FDT was not selected" >&2
    sed -n '1,20p' "$work/firmware.log" >&2
    fail=1
fi
grep -q "carries the same panel" "$work/firmware.log" ||
    { echo "board-check-test: FAIL: firmware mode did not confirm the panel" >&2; fail=1; }
# Exact selection line: junk 14 + bogus header 8 + bogus padding 51 puts
# the genuine FDT at offset 73, and its size is the panel DTB's size.
panel_bytes=$(wc -c <"$work/panel.dtb" | tr -d ' ')
grep -qxF "board: firmware at offset 73 ($panel_bytes bytes) carries the same panel" "$work/firmware.log" ||
    { echo "board-check-test: FAIL: firmware selection offset/size line is wrong" >&2; fail=1; }
grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/firmware.log" ||
    { echo "board-check-test: FAIL: the pass line text changed" >&2; fail=1; }

# A wrong overlay must FAIL the needs, and a 1-arg or 3-arg call is a usage
# error: the overlay-only pass must never mask either (check.sh argc case).
# check.sh resolves its overlay next to itself, so drive a scratch copy whose
# one supply-max-voltage was changed: that need must fail and exit 1.
# Every need() in check.sh is load-bearing: mutate its one distinctive
# overlay line in a scratch copy and require the refusal to name that very
# need. Mutating only one rail previously let deleting any other need pass.
badn=0
while IFS='|' read -r old new what; do
    badn=$((badn + 1))
    rm -rf "$work/badone"
    mkdir -p "$work/badone"
    cp "$here/check.sh" "$work/badone/check.sh"
    cp "$here/pa1q-overlay.dts" "$work/badone/pa1q-overlay.dts"
    grep -qF -- "$old" "$work/badone/pa1q-overlay.dts" ||
        { echo "board-check-test: FAIL: overlay fixture lacks the $what line: $old" >&2; exit 1; }
    sed -i "s#$old#$new#g" "$work/badone/pa1q-overlay.dts"
    rc=0
    OUT="$work/badone-out" "$work/badone/check.sh" >"$work/bad-$badn.log" 2>&1 || rc=$?
    if [ "$rc" = 0 ] || grep -qF "board: pass" "$work/bad-$badn.log"; then
        echo "board-check-test: FAIL: a wrong $what overlay printed the overlay-only pass (rc $rc)" >&2
        fail=1
    fi
    grep -qF "FAIL: $what:" "$work/bad-$badn.log" ||
        { echo "board-check-test: FAIL: the $what need was not refused by name" >&2; fail=1; }
done <<'EOF'
qcom,mdss-dsi-panel-name = "PA1_S6E3FAE_AMB616FL03";|qcom,mdss-dsi-panel-name = "PA1_WRONG";|panel name
qcom,mdss-dsi-panel-width = <0x438>;|qcom,mdss-dsi-panel-width = <0x439>;|panel width 1080
qcom,mdss-dsi-panel-height = <0x924>;|qcom,mdss-dsi-panel-height = <0x925>;|panel height 2340
qcom,mdss-dsi-panel-framerate = <0x78>;|qcom,mdss-dsi-panel-framerate = <0x79>;|refresh 0x78 Hz
qcom,mdss-dsi-panel-framerate = <0x50>;|qcom,mdss-dsi-panel-framerate = <0x51>;|refresh 0x50 Hz
qcom,mdss-dsi-panel-framerate = <0x3c>;|qcom,mdss-dsi-panel-framerate = <0x3d>;|refresh 0x3c Hz
qcom,mdss-dsi-panel-framerate = <0x30>;|qcom,mdss-dsi-panel-framerate = <0x31>;|refresh 0x30 Hz
qcom,mdss-dsi-panel-framerate = <0x1e>;|qcom,mdss-dsi-panel-framerate = <0x1f>;|refresh 0x1e Hz
qcom,mdss-dsi-panel-framerate = <0x18>;|qcom,mdss-dsi-panel-framerate = <0x19>;|refresh 0x18 Hz
qcom,mdss-dsi-panel-framerate = <0x0a>;|qcom,mdss-dsi-panel-framerate = <0x0b>;|refresh 0x0a Hz
qcom,mdss-dsc-slice-width = <0x21c>;|qcom,mdss-dsc-slice-width = <0x21d>;|DSC slice width 540
qcom,mdss-dsc-slice-height = <0x3c>;|qcom,mdss-dsc-slice-height = <0x3d>;|DSC slice height 60
qcom,lm-split = <0x21c 0x21c>;|qcom,lm-split = <0x21c 0x21d>;|DSC split 540/540
qcom,mdss-dsi-panel-type = "dsi_cmd_mode";|qcom,mdss-dsi-panel-type = "dsi_vid_mode";|command mode
qcom,platform-reset-gpio = <0x07 0x62 0x00>;|qcom,platform-reset-gpio = <0x07 0x63 0x00>;|panel reset gpio 98
qcom,mdss-dsi-bl-max-level = <0xfff>;|qcom,mdss-dsi-bl-max-level = <0xffe>;|backlight max 0xfff
qcom,mdss-brightness-default-level = <0x9f6>;|qcom,mdss-brightness-default-level = <0x9f7>;|backlight default 0x9f6
compatible = "stm_spi";|compatible = "stm_spi_x";|touch compatible stm_spi
gpio_spi_cs = <0x07 0x33 0x00>;|gpio_spi_cs = <0x07 0x34 0x00>;|touch CS gpio 51
gpio_irq = <0x07 0xa2 0x2001>;|gpio_irq = <0x07 0xa3 0x2001>;|touch irq gpio 162
max_coords = <0x1000 0x1000>;|max_coords = <0x1001 0x1000>;|touch 4096x4096
qcom,supply-name = "vddio";|qcom,supply-name = "vddiox";|vddio rail
qcom,supply-name = "vdd";|qcom,supply-name = "vddx";|vdd rail
qcom,supply-name = "vci";|qcom,supply-name = "vcix";|vci rail
qcom,supply-name = "tvdd";|qcom,supply-name = "tvddx";|tvdd rail
qcom,supply-min-voltage = <0x1b7740>;|qcom,supply-min-voltage = <0x1b7741>;|1.8 V rails
qcom,supply-min-voltage = <0xf4240>;|qcom,supply-min-voltage = <0xf4241>;|vdd 1.0 V min
qcom,supply-max-voltage = <0x10c8e0>;|qcom,supply-max-voltage = <0x10c8e1>;|vdd 1.1 V max
qcom,supply-min-voltage = <0x2dc6c0>;|qcom,supply-min-voltage = <0x2dc6c1>;|vci 3.0 V
qcom,supply-max-voltage = <0x1b7740>;|qcom,supply-max-voltage = <0x1b7741>;|1.8 V rails max
qcom,supply-max-voltage = <0x2dc6c0>;|qcom,supply-max-voltage = <0x2dc6c1>;|vci 3.0 V max
spi-max-frequency = <0x989680>;|spi-max-frequency = <0x989681>;|touch spi frequency
EOF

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
    grep -qF "board: usage: check.sh [--firmware FILE]" "$work/argc.log" ||
        { echo "board-check-test: FAIL: $argc-arg call was not refused by name" >&2; fail=1; }
done

# A --firmware file that does not exist is refused by name (rc 1), never
# reported as a firmware pass.
rc=0
OUT="$work/absent-out" "$here/check.sh" --firmware "$work/absent.bin" >"$work/absent.log" 2>&1 || rc=$?
if [ "$rc" != 1 ]; then
    echo "board-check-test: FAIL: a missing --firmware file gave rc $rc, not 1" >&2
    fail=1
fi
grep -qF "board: --firmware needs a file" "$work/absent.log" ||
    { echo "board-check-test: FAIL: a missing --firmware file was not refused by name" >&2; fail=1; }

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
if [ "$rc" != 1 ]; then
    echo "board-check-test: FAIL: a wrong panel geometry passed the firmware check" >&2
    fail=1
fi
grep -qF "FAIL: firmware panel is not 1080 wide" "$work/geom.log" ||
    { echo "board-check-test: FAIL: wrong panel width was not refused by name" >&2; fail=1; }

# Height and each refresh rate are load-bearing too: refusing on width
# alone must not let a wrong height or a missing mode pass.
sed 's/qcom,mdss-dsi-panel-height = <0x924>/qcom,mdss-dsi-panel-height = <0x925>/' \
    "$work/panel.dts" >"$work/panel-badheight.dts"
grep -qF 'qcom,mdss-dsi-panel-height = <0x925>' "$work/panel-badheight.dts" ||
    { echo "board-check-test: FAIL: bad-height fixture not built" >&2; exit 1; }
"$dtc" -I dts -O dtb -o "$work/panel-badheight.dtb" "$work/panel-badheight.dts" 2>/dev/null || {
    echo "board-check-test: FAIL: cannot build the bad-height DTB fixture" >&2
    exit 1
}
refuse_case() { # NAME, DTB, refusal text
    {
        printf 'junk-junk-junk'
        cat "$work/$2"
    } >"$work/$1.bin"
    rc=0
    OUT="$work/$1-out" "$here/check.sh" --firmware "$work/$1.bin" >"$work/$1.log" 2>&1 || rc=$?
    if [ "$rc" != 1 ]; then
        echo "board-check-test: FAIL: the $1 firmware DTB passed the firmware check" >&2
        fail=1
    fi
    grep -qF "$3" "$work/$1.log" ||
        { echo "board-check-test: FAIL: the $1 firmware DTB was not refused on: $3" >&2; fail=1; }
}
refuse_case badheight panel-badheight.dtb "FAIL: firmware panel is not 2340 high"

# Every refresh rate is load-bearing: a firmware DTB missing any one mode
# (here: its rate replaced by 0x7f) must be refused naming that rate.
for hz in 0x78 0x50 0x3c 0x30 0x1e 0x18 0x0a; do
    sed "s/qcom,mdss-dsi-panel-framerate = <$hz>/qcom,mdss-dsi-panel-framerate = <0x7f>/" \
        "$work/panel.dts" >"$work/panel-badhz$hz.dts"
    grep -qF 'qcom,mdss-dsi-panel-framerate = <0x7f>' "$work/panel-badhz$hz.dts" ||
        { echo "board-check-test: FAIL: bad-framerate ($hz) fixture not built" >&2; exit 1; }
    "$dtc" -I dts -O dtb -o "$work/panel-badhz$hz.dtb" "$work/panel-badhz$hz.dts" 2>/dev/null || {
        echo "board-check-test: FAIL: cannot build the bad-framerate ($hz) DTB fixture" >&2
        exit 1
    }
    refuse_case "badhz$hz" "panel-badhz$hz.dtb" "FAIL: firmware panel has no $hz Hz mode"
done

# The panel-name gate is load-bearing: an FDT with correct geometry and
# rates but a wrong panel name alone must refuse (no FDT carries the PA1
# node), not be accepted on geometry.
sed 's/PA1_S6E3FAE_AMB616FL03/PA1_WRONGNAME/' \
    "$work/panel.dts" >"$work/panel-wrongname.dts"
grep -qF 'PA1_WRONGNAME' "$work/panel-wrongname.dts" ||
    { echo "board-check-test: FAIL: wrong-name fixture not built" >&2; exit 1; }
"$dtc" -I dts -O dtb -o "$work/panel-wrongname.dtb" "$work/panel-wrongname.dts" 2>/dev/null || {
    echo "board-check-test: FAIL: cannot build the wrong-name DTB fixture" >&2
    exit 1
}
refuse_case wrongname panel-wrongname.dtb "FAIL: no FDT carries the PA1 panel node"

# An earlier FDT with the panel name but wrong width must not mask the
# genuine tree behind it: acceptance is a full panel match, not the name.
{
    printf 'junk-junk-junk'
    cat "$work/panel-bad.dtb"
    cat "$work/panel.dtb"
} >"$work/badfirst.bin"
if ! OUT="$work/badfirst-out" "$here/check.sh" --firmware "$work/badfirst.bin" \
        >"$work/badfirst.log" 2>&1; then
    echo "board-check-test: FAIL: a wrong-width FDT masked the genuine FDT behind it" >&2
    sed -n '1,20p' "$work/badfirst.log" >&2
    fail=1
fi
grep -q "carries the same panel" "$work/badfirst.log" ||
    { echo "board-check-test: FAIL: the genuine FDT behind a bad-width FDT was not selected" >&2; fail=1; }

# The need() empty-count guard is load-bearing: a wrapper dtc that makes
# the decompiled overlay unreadable (chmod 000 on the *.check.dts output)
# must turn every need into a "cannot count" FAIL, never a pass. Root can
# read a 000 file regardless, so this pin runs non-root only.
if [ "$(id -u)" != 0 ]; then
    real_dtc=$(command -v "$dtc") || { echo "board-check-test: FAIL: cannot resolve $dtc" >&2; exit 1; }
    cat >"$work/dtc-wrapper.sh" <<EOF
#!/bin/sh
"$real_dtc" "\$@"
rc=\$?
prev=
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then
        case \$a in *.check.dts) chmod 000 "\$a" ;; esac
    fi
    prev=\$a
done
exit \$rc
EOF
    chmod +x "$work/dtc-wrapper.sh"
    rc=0
    OUT="$work/nocount-out" DTC="$work/dtc-wrapper.sh" "$here/check.sh" >"$work/nocount.log" 2>&1 || rc=$?
    if [ "$rc" != 1 ]; then
        echo "board-check-test: FAIL: an unreadable decompiled overlay gave rc $rc, not 1" >&2
        fail=1
    fi
    grep -qF "cannot count" "$work/nocount.log" ||
        { echo "board-check-test: FAIL: an unreadable decompiled overlay was not refused by name" >&2; fail=1; }
    if grep -qF "board: pass" "$work/nocount.log"; then
        echo "board-check-test: FAIL: an unreadable decompiled overlay still printed the pass" >&2
        fail=1
    fi
fi

# Compile/decompile guards name their failure (rc 1, never dtc's own rc
# or a silent exit): a syntax-broken overlay in a scratch copy, and a
# wrapper dtc that fails only the decompile step.
rm -rf "$work/badsyntax"
mkdir -p "$work/badsyntax"
cp "$here/check.sh" "$work/badsyntax/check.sh"
cp "$here/pa1q-overlay.dts" "$work/badsyntax/pa1q-overlay.dts"
printf '\nthis is not dts at all ;;;\n' >>"$work/badsyntax/pa1q-overlay.dts"
rc=0
OUT="$work/badsyntax-out" "$work/badsyntax/check.sh" >"$work/badsyntax.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "board: FAIL (the overlay does not compile)" "$work/badsyntax.log"; then
    echo "board-check-test: FAIL: a syntax-broken overlay gave rc $rc without the compile refusal" >&2
    fail=1
fi
real_dtc=$(command -v "$dtc") || { echo "board-check-test: FAIL: cannot resolve $dtc" >&2; exit 1; }
cat >"$work/dtc-decfail.sh" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
    if [ "\$prev" = "-O" ] && [ "\$a" = "dts" ]; then exit 3; fi
    prev=\$a
done
exec "$real_dtc" "\$@"
EOF
chmod +x "$work/dtc-decfail.sh"
rc=0
OUT="$work/decfail-out" DTC="$work/dtc-decfail.sh" "$here/check.sh" >"$work/decfail.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "board: FAIL (the compiled overlay does not decompile)" "$work/decfail.log"; then
    echo "board-check-test: FAIL: a decompile failure gave rc $rc without the decompile refusal" >&2
    fail=1
fi

# Missing dtc masks a typoed mode (rc 1 missing, not rc 2 usage): the
# dtc check runs before the argc case, pinned so reordering is visible.
rc=0
OUT="$work/prec-out" DTC=dtc-missing-pa1q "$here/check.sh" --firmwere "$work/x" >"$work/prec.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "board: missing dtc-missing-pa1q" "$work/prec.log"; then
    echo "board-check-test: FAIL: missing-dtc+typo gave rc $rc without the missing refusal" >&2
    fail=1
fi

# First mismatch wins: bad-width then bad-height, no genuine tree, must
# refuse on width (the remembered mismatch is not overwritten).
{
    printf 'junk-junk-junk'
    cat "$work/panel-bad.dtb"
    cat "$work/panel-badheight.dtb"
} >"$work/twobad.bin"
rc=0
OUT="$work/twobad-out" "$here/check.sh" --firmware "$work/twobad.bin" >"$work/twobad.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "FAIL: firmware panel is not 1080 wide" "$work/twobad.log"; then
    echo "board-check-test: FAIL: two bad candidates gave rc $rc without the width refusal" >&2
    fail=1
fi

# Presence semantics, pinned: a candidate carrying both the right and a
# wrong width is accepted (the check greps for the right facts; it does
# not exclude wrong ones).
sed 's|    panel6 { qcom,mdss-dsi-panel-framerate = <0x0a>; };|&\n    extra { qcom,mdss-dsi-panel-width = <0x439>; };|' \
    "$work/panel.dts" >"$work/panel-bothwidth.dts"
grep -qF 'qcom,mdss-dsi-panel-width = <0x439>' "$work/panel-bothwidth.dts" ||
    { echo "board-check-test: FAIL: both-width fixture not built" >&2; exit 1; }
"$dtc" -I dts -O dtb -o "$work/panel-bothwidth.dtb" "$work/panel-bothwidth.dts" 2>/dev/null || {
    echo "board-check-test: FAIL: cannot build the both-width DTB fixture" >&2
    exit 1
}
{
    printf 'junk-junk-junk'
    cat "$work/panel-bothwidth.dtb"
} >"$work/bothwidth.bin"
rc=0
OUT="$work/bothwidth-out" "$here/check.sh" --firmware "$work/bothwidth.bin" >"$work/bothwidth.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] || ! grep -q "carries the same panel" "$work/bothwidth.log"; then
    echo "board-check-test: FAIL: a both-width candidate was not accepted (presence semantics)" >&2
    fail=1
fi

# Root-proof cannot-count: a wrapper dtc exiting 0 without writing the
# decompiled overlay, into a fresh OUT (no stale file to count), must
# refuse by name even for uid 0.
cat >"$work/dtc-nowrite.sh" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
    if [ "\$prev" = "-O" ] && [ "\$a" = "dts" ]; then exit 0; fi
    prev=\$a
done
exec "$real_dtc" "\$@"
EOF
chmod +x "$work/dtc-nowrite.sh"
rc=0
OUT="$work/nowrite-out" DTC="$work/dtc-nowrite.sh" "$here/check.sh" >"$work/nowrite.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qF "cannot count" "$work/nowrite.log" || grep -qF "board: pass" "$work/nowrite.log"; then
    echo "board-check-test: FAIL: a no-write decompile gave rc $rc without the cannot-count refusal" >&2
    fail=1
fi

[ "$fail" -eq 0 ] || exit 1
echo "board-check-test: pass"
