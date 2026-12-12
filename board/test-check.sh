#!/bin/sh
# Host test of board/check.sh modes: a typoed argument is a usage error (not
# an overlay-only pass), and --firmware takes the first FDT that parses and
# fully carries the panel (name, geometry, every refresh rate).
#
#   ./test-check.sh
#
# OUT names the work directory (default out/). The dtc-independent pins
# (usage forms, missing-dtc precedence) always run; the rest skips
# without dtc.
set -eu
command -v dirname >/dev/null 2>&1 || { echo "board-check-test: missing dirname" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
dtc=${DTC:-dtc}
work=$out/test-check
rm -rf "$work"
mkdir -p "$work"
trap 'rm -rf "$work"' EXIT INT TERM

fail=0

# A stub dtc satisfies check.sh's command -v gate without invoking dtc:
# the usage cases exit before any dtc call, so they can run (and fail)
# on a host with no dtc at all.
cat >"$work/stub-dtc.sh" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$work/stub-dtc.sh"

# A typoed mode must refuse, never print the overlay-only pass.
rc=0
OUT="$work/check-out" DTC="$work/stub-dtc.sh" "$here/check.sh" --firmwere "$work/x" >"$work/typo.log" 2>&1 || rc=$?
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

# --firmware alone (one argument) is the usage error, not the
# needs-a-file refusal: the argc case runs before the firmware branch.
rc=0
OUT="$work/alone-out" DTC="$work/stub-dtc.sh" "$here/check.sh" --firmware >"$work/alone.log" 2>&1 || rc=$?
if [ "$rc" != 2 ] || ! grep -qxF "board: usage: check.sh [--firmware FILE]" "$work/alone.log"; then
    echo "board-check-test: FAIL: --firmware alone gave rc $rc, not the rc2 usage refusal" >&2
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

# Everything below needs a real dtc to build fixtures. Skipping here is
# rc 0 only because test-all.sh runs this suite unconditionally and
# gates board/check.sh itself on dtc presence; the pins above already
# ran, so a dtc-less host no longer skips the usage/precedence checks.
if ! command -v "$dtc" >/dev/null 2>&1; then
    echo "board-check-test: skipped (no $dtc) after the dtc-independent pins"
    [ "$fail" -eq 0 ] || exit 1
    exit 0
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

# Round 5: the firmware walk matches anchored trimmed lines, not
# substrings. A candidate whose real width is 0x439 but whose string
# value carries the 0x438 pattern must refuse by name (the substring
# grep accepted it rc0 before the anchoring).
awk '{ if (index($0, "qcom,mdss-dsi-panel-width = <0x438>;")) {
          sub(/<0x438>/, "<0x439>");
          print;
          print "\t\tx-note = \"qcom,mdss-dsi-panel-width = <0x438>;\";";
          n = 1; next }
       print }' "$work/panel.dts" >"$work/panel-string.dts"
grep -qF 'x-note = "qcom,mdss-dsi-panel-width = <0x438>;";' "$work/panel-string.dts" ||
    { echo "board-check-test: FAIL: string-copy fixture lost the x-note line" >&2; exit 1; }
"$dtc" -I dts -O dtb -o "$work/panel-string.dtb" "$work/panel-string.dts" 2>/dev/null || {
    echo "board-check-test: FAIL: cannot build the string-copy DTB fixture" >&2
    exit 1
}
{
    printf 'junk-junk-junk'
    cat "$work/panel-string.dtb"
} >"$work/partition-string.bin"
rc=0
OUT="$work/string-out" "$here/check.sh" --firmware "$work/partition-string.bin" \
    >"$work/string.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "FAIL: firmware panel is not 1080 wide" "$work/string.log"; then
    echo "board-check-test: FAIL: string-carried width pattern gave rc $rc without the width refusal" >&2
    fail=1
fi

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
    if [ "$rc" != 1 ] || grep -qF "board: pass" "$work/bad-$badn.log"; then
        echo "board-check-test: FAIL: a wrong $what overlay gave rc $rc (want exactly 1) or printed the overlay-only pass" >&2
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
qcom,mdss-dsc-encoders = <0x02>;|qcom,mdss-dsc-encoders = <0x01>;|DSC encoders 2
qcom,mdss-dsi-panel-type = "dsi_cmd_mode";|qcom,mdss-dsi-panel-type = "dsi_vid_mode";|command mode
qcom,platform-reset-gpio = <0x07 0x62 0x00>;|qcom,platform-reset-gpio = <0x07 0x63 0x00>;|panel reset gpio 98
qcom,mdss-dsi-bl-max-level = <0xfff>;|qcom,mdss-dsi-bl-max-level = <0xffe>;|backlight max 0xfff
qcom,mdss-brightness-default-level = <0x9f6>;|qcom,mdss-brightness-default-level = <0x9f7>;|backlight default 0x9f6
compatible = "stm_spi";|compatible = "stm_spi_x";|touch compatible stm_spi
trusted-touch-io-bases = <0xa90000>;|trusted-touch-io-bases = <0xac0000>;|touch SE4 io base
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
# The needs-a-file refusal is stderr-only (split streams).
rc=0
OUT="$work/absent-out2" "$here/check.sh" --firmware "$work/absent.bin" \
    >"$work/absent.out" 2>"$work/absent.err" || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qF "board: --firmware needs a file" "$work/absent.err" ||
    grep -qF "board: --firmware needs a file" "$work/absent.out"; then
    echo "board-check-test: FAIL: the needs-a-file refusal is not stderr-only (rc $rc)" >&2
    fail=1
fi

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
# The dtc log itself reaches the operator (cat dtc.log), not just the
# FAIL line: a compile refusal with no dtc text would hide the cause.
grep -qF "syntax error" "$work/badsyntax.log" ||
    { echo "board-check-test: FAIL: a syntax-broken overlay printed no dtc error text" >&2; fail=1; }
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

# Geometry anchored to the panel-name node: the right width carried
# only under a wrong parent (a root-level extra node, the panel node
# itself widthless) must refuse on width, even though the anchored
# width line exists somewhere in the tree. Presence anywhere used to
# accept this.
sed -e '/qcom,mdss-dsi-panel-width = <0x438>;/d' \
    -e 's|    panel0 {|    extra { qcom,mdss-dsi-panel-width = <0x438>; };\n    panel0 {|' \
    "$work/panel.dts" >"$work/panel-wrongparent.dts"
grep -qF 'extra { qcom,mdss-dsi-panel-width = <0x438>; }' "$work/panel-wrongparent.dts" ||
    { echo "board-check-test: FAIL: wrong-parent fixture not built" >&2; exit 1; }
"$dtc" -I dts -O dtb -o "$work/panel-wrongparent.dtb" "$work/panel-wrongparent.dts" 2>/dev/null || {
    echo "board-check-test: FAIL: cannot build the wrong-parent DTB fixture" >&2
    exit 1
}
refuse_case wrongparent panel-wrongparent.dtb "FAIL: firmware panel is not 1080 wide"

# The compiled overlay itself is not firmware evidence: feeding the
# check its own pa1q-overlay.dtb as --firmware must refuse (no FDT
# carries the panel node), not pass tautologically on the overlay's
# own panel facts.
OUT="$work/selfout" "$here/check.sh" >"$work/self.log" 2>&1 || {
    echo "board-check-test: FAIL: the overlay-only run behind the self candidate failed" >&2
    exit 1
}
rc=0
OUT="$work/selfout2" "$here/check.sh" --firmware "$work/selfout/pa1q-overlay.dtb" \
    >"$work/self2.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/self2.log"; then
    echo "board-check-test: FAIL: the overlay itself as firmware gave rc $rc without the no-FDT refusal" >&2
    fail=1
fi

# An empty firmware file and a .dts text input carry no FDT: both
# refuse with the no-FDT line, never a pass.
: > "$work/empty.bin"
rc=0
OUT="$work/empty-out" "$here/check.sh" --firmware "$work/empty.bin" >"$work/empty.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/empty.log"; then
    echo "board-check-test: FAIL: an empty firmware file gave rc $rc without the no-FDT refusal" >&2
    fail=1
fi
rc=0
OUT="$work/dtsin-out" "$here/check.sh" --firmware "$work/panel.dts" >"$work/dtsin.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/dtsin.log"; then
    echo "board-check-test: FAIL: a .dts text firmware input gave rc $rc without the no-FDT refusal" >&2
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
# Every need refuses by name (40 FAIL lines: 35 needs, timing,
# supply, panel node, touch node, timings parent; not an early exit
# after the first), and the first names its pattern unswapped.
if [ "$(grep -c '^FAIL:' "$work/nowrite.log")" != 40 ] ||
    ! grep -qxF "FAIL: root compatible pa1q/sun: cannot count 'compatible = \"samsung,pa1q\", \"qcom,sun\";' in the decompiled overlay" "$work/nowrite.log" ||
    ! grep -qxF "FAIL: panel name: cannot count 'qcom,mdss-dsi-panel-name = \"PA1_S6E3FAE_AMB616FL03\";' in the decompiled overlay" "$work/nowrite.log"; then
    echo "board-check-test: FAIL: a no-write decompile did not refuse every need by name" >&2
    fail=1
fi

# Scratch-copy helper for the single-fact pins below.
mk_scratch() { # NAME
    rm -rf "$work/$1-src"
    mkdir -p "$work/$1-src"
    cp "$here/check.sh" "$work/$1-src/check.sh"
    cp "$here/pa1q-overlay.dts" "$work/$1-src/pa1q-overlay.dts"
}

# Over-count is a failure too (want 7, found 8): an eighth correct
# width line must refuse by the exact want/found line, rc 1.
mk_scratch overcount
awk '{ print; if (!d && index($0, "qcom,mdss-dsi-panel-name")) { print "\t\t\t\t\t\textra-width { qcom,mdss-dsi-panel-width = <0x438>; };"; d = 1 } }' \
    "$work/overcount-src/pa1q-overlay.dts" >"$work/overcount-src/tmp.dts"
mv "$work/overcount-src/tmp.dts" "$work/overcount-src/pa1q-overlay.dts"
rc=0
OUT="$work/overcount-out" "$work/overcount-src/check.sh" >"$work/overcount.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: panel width 1080: want 7 of 'qcom,mdss-dsi-panel-width = <0x438>;', found 8" "$work/overcount.log"; then
    echo "board-check-test: FAIL: an over-count width gave rc $rc without the exact want/found refusal" >&2
    fail=1
fi

# Under-count spells the exact suffix too (found 6, not just a prefix).
mk_scratch undercount
awk 'BEGIN { d = 0 } { if (!d && index($0, "qcom,mdss-dsi-panel-width = <0x438>;")) { sub(/<0x438>/, "<0x439>"); d = 1 } print }' \
    "$work/undercount-src/pa1q-overlay.dts" >"$work/undercount-src/tmp.dts"
mv "$work/undercount-src/tmp.dts" "$work/undercount-src/pa1q-overlay.dts"
rc=0
OUT="$work/undercount-out" "$work/undercount-src/check.sh" >"$work/undercount.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: panel width 1080: want 7 of 'qcom,mdss-dsi-panel-width = <0x438>;', found 6" "$work/undercount.log"; then
    echo "board-check-test: FAIL: an under-count width gave rc $rc without the exact want/found refusal" >&2
    fail=1
fi

# Needs accumulate: two wrong facts print both FAILs (no early exit).
mk_scratch twodefect
awk 'BEGIN { d = 0 } { if (!d && index($0, "qcom,mdss-dsi-panel-width = <0x438>;")) { sub(/<0x438>/, "<0x439>"); d = 1 } print }' \
    "$work/twodefect-src/pa1q-overlay.dts" >"$work/twodefect-src/tmp.dts"
mv "$work/twodefect-src/tmp.dts" "$work/twodefect-src/pa1q-overlay.dts"
awk 'BEGIN { d = 0 } { if (!d && index($0, "qcom,mdss-dsi-panel-height = <0x924>;")) { sub(/<0x924>/, "<0x925>"); d = 1 } print }' \
    "$work/twodefect-src/pa1q-overlay.dts" >"$work/twodefect-src/tmp.dts"
mv "$work/twodefect-src/tmp.dts" "$work/twodefect-src/pa1q-overlay.dts"
rc=0
OUT="$work/twodefect-out" "$work/twodefect-src/check.sh" >"$work/twodefect.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: panel width 1080: want 7 of 'qcom,mdss-dsi-panel-width = <0x438>;', found 6" "$work/twodefect.log" ||
    ! grep -qxF "FAIL: panel height 2340: want 7 of 'qcom,mdss-dsi-panel-height = <0x924>;', found 6" "$work/twodefect.log"; then
    echo "board-check-test: FAIL: a two-defect overlay did not print both FAILs (rc $rc)" >&2
    fail=1
fi

# A wrong overlay still runs the firmware walk (fail does not skip it):
# the FAIL line and the carries line both print, rc 1, no pass.
mk_scratch wrongfw
sed -i 's/qcom,mdss-dsi-panel-width = <0x438>;/qcom,mdss-dsi-panel-width = <0x439>;/g' \
    "$work/wrongfw-src/pa1q-overlay.dts"
rc=0
OUT="$work/wrongfw-out" "$work/wrongfw-src/check.sh" --firmware "$work/partition.bin" \
    >"$work/wrongfw.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qF "FAIL: panel width 1080:" "$work/wrongfw.log" ||
    ! grep -qF "carries the same panel" "$work/wrongfw.log" ||
    grep -qF "board: pass" "$work/wrongfw.log"; then
    echo "board-check-test: FAIL: wrong overlay + genuine firmware gave rc $rc (want FAIL + carries, rc 1, no pass)" >&2
    fail=1
fi

# Association blindness, supplies: swapping the vdd/vci voltage pairs
# keeps every global count, so only the per-entry walk can refuse.
mk_scratch supplyswap
sed -i \
    -e 's/qcom,supply-min-voltage = <0xf4240>;/qcom,supply-min-voltage = <0xaaaaa0>;/' \
    -e 's/qcom,supply-max-voltage = <0x10c8e0>;/qcom,supply-max-voltage = <0xaaaaa1>;/' \
    -e 's/qcom,supply-min-voltage = <0x2dc6c0>;/qcom,supply-min-voltage = <0xf4240>;/' \
    -e 's/qcom,supply-max-voltage = <0x2dc6c0>;/qcom,supply-max-voltage = <0x10c8e0>;/' \
    -e 's/qcom,supply-min-voltage = <0xaaaaa0>;/qcom,supply-min-voltage = <0x2dc6c0>;/' \
    -e 's/qcom,supply-max-voltage = <0xaaaaa1>;/qcom,supply-max-voltage = <0x2dc6c0>;/' \
    "$work/supplyswap-src/pa1q-overlay.dts"
grep -qF 'qcom,supply-name = "vdd";' "$work/supplyswap-src/pa1q-overlay.dts" ||
    { echo "board-check-test: FAIL: supply-swap fixture not built" >&2; exit 1; }
rc=0
OUT="$work/supplyswap-out" "$work/supplyswap-src/check.sh" >"$work/supplyswap.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qF "FAIL: supply entries:" "$work/supplyswap.log" ||
    grep -qF "board: pass" "$work/supplyswap.log"; then
    echo "board-check-test: FAIL: a vdd/vci voltage swap passed the supply counts (rc $rc)" >&2
    fail=1
fi
# The supply FAIL is stdout-only (split streams), like the timing FAIL.
rc=0
OUT="$work/supplyswap-out2" "$work/supplyswap-src/check.sh" \
    >"$work/supplyswap.out" 2>"$work/supplyswap.err" || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qF "FAIL: supply entries:" "$work/supplyswap.out" ||
    grep -qF "FAIL: supply entries:" "$work/supplyswap.err"; then
    echo "board-check-test: FAIL: the supply FAIL is not stdout-only (rc $rc)" >&2
    fail=1
fi

# Association blindness, timings: one timing width wrong, the correct
# width moved onto the parent panel node keeps the count at 7; only
# the per-timing-block walk refuses.
mk_scratch timecomp
awk 'BEGIN { d = 0 } { if (!d && index($0, "qcom,mdss-dsi-panel-width = <0x438>;")) { sub(/<0x438>/, "<0x439>"); d = 1 } print }' \
    "$work/timecomp-src/pa1q-overlay.dts" >"$work/timecomp-src/tmp.dts"
mv "$work/timecomp-src/tmp.dts" "$work/timecomp-src/pa1q-overlay.dts"
awk '{ print; if (!n && index($0, "qcom,mdss-dsi-panel-name")) { print "\t\t\t\t\t\tqcom,mdss-dsi-panel-width = <0x438>;"; n = 1 } }' \
    "$work/timecomp-src/pa1q-overlay.dts" >"$work/timecomp-src/tmp.dts"
mv "$work/timecomp-src/tmp.dts" "$work/timecomp-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,mdss-dsi-panel-width = <0x438>;' "$work/timecomp-src/pa1q-overlay.dts")" = 7 ] ||
    { echo "board-check-test: FAIL: timing-compensation fixture lost the width count" >&2; exit 1; }
rc=0
OUT="$work/timecomp-out" "$work/timecomp-src/check.sh" >"$work/timecomp.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qF "FAIL: timing blocks:" "$work/timecomp.log" ||
    grep -qF "board: pass" "$work/timecomp.log"; then
    echo "board-check-test: FAIL: a compensated timing width passed the width count (rc $rc)" >&2
    fail=1
fi

# A "};" inside a string value does not close the timing block: the
# walker close pattern is end-anchored. The note line sits inside the
# first timing block, after its framerate line.
mk_scratch noteclose
awk '{ print; if (!d && index($0, "qcom,mdss-dsi-panel-framerate = <0x78>;")) { print "\t\t\t\t\t\tnote = \"};\";"; d = 1 } }' \
    "$work/noteclose-src/pa1q-overlay.dts" >"$work/noteclose-src/tmp.dts"
mv "$work/noteclose-src/tmp.dts" "$work/noteclose-src/pa1q-overlay.dts"
grep -qF 'note = "};";' "$work/noteclose-src/pa1q-overlay.dts" ||
    { echo "board-check-test: FAIL: note-close fixture not built" >&2; exit 1; }
rc=0
OUT="$work/noteclose-out" "$work/noteclose-src/check.sh" >"$work/noteclose.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] ||
    ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/noteclose.log"; then
    echo "board-check-test: FAIL: a brace-in-string note gave rc $rc (want the pass)" >&2
    fail=1
fi

# A directory as the --firmware file is the needs-a-file refusal, not
# a walk over wc/grep noise.
rc=0
OUT="$work/dirfw-out" "$here/check.sh" --firmware "$work" >"$work/dirfw.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "board: --firmware needs a file" "$work/dirfw.log"; then
    echo "board-check-test: FAIL: a directory --firmware gave rc $rc without the needs-a-file refusal" >&2
    fail=1
fi

# An unreadable --firmware file refuses by name (rc 1), never the
# misleading no-FDT line. Non-root only: uid 0 reads a 000 file.
if [ "$(id -u)" != 0 ]; then
    cp "$work/partition.bin" "$work/unreadable.bin"
    chmod 000 "$work/unreadable.bin"
    rc=0
    OUT="$work/unreadable-out" "$here/check.sh" --firmware "$work/unreadable.bin" \
        >"$work/unreadable.log" 2>&1 || rc=$?
    chmod 644 "$work/unreadable.bin"
    if [ "$rc" != 1 ] ||
        ! grep -qxF "board: --firmware needs a readable file" "$work/unreadable.log" ||
        grep -qF "no FDT carries" "$work/unreadable.log"; then
        echo "board-check-test: FAIL: an unreadable --firmware gave rc $rc (want rc 1 readable refusal, no no-FDT line)" >&2
        fail=1
    fi
fi

# OUT naming an existing regular file refuses by name, not raw mkdir.
: >"$work/outfile"
rc=0
OUT="$work/outfile" "$here/check.sh" >"$work/outfile.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "board: cannot create OUT directory: $work/outfile" "$work/outfile.log"; then
    echo "board-check-test: FAIL: OUT as a file gave rc $rc without the cannot-create refusal" >&2
    fail=1
fi

# The default OUT is <board>/out (unset OUT, cwd elsewhere), and an
# explicitly empty OUT/DTC take the defaults (colon form).
mk_scratch defout
rc=0
(cd "$work" && env -u OUT "$work/defout-src/check.sh" >"$work/defout.log" 2>&1) || rc=$?
if [ "$rc" != 0 ] || ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/defout.log" ||
    [ ! -f "$work/defout-src/out/pa1q-overlay.dtb" ]; then
    echo "board-check-test: FAIL: the default OUT gave rc $rc or wrote outside <board>/out" >&2
    fail=1
fi
rc=0
OUT= DTC= "$here/check.sh" >"$work/emptyenv.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] || ! grep -qF "board: pass" "$work/emptyenv.log"; then
    echo "board-check-test: FAIL: empty OUT/DTC gave rc $rc, not the defaulted pass" >&2
    fail=1
fi

# Streams: usage and missing-dtc go to stderr only; the pass line is
# stdout only. (FAIL need lines stay on stdout by current design.)
OUT="$work/stream-out" DTC="$work/stub-dtc.sh" "$here/check.sh" --firmwere x \
    >"$work/stream-usage.out" 2>"$work/stream-usage.err" || true
if [ -s "$work/stream-usage.out" ] ||
    ! grep -qxF "board: usage: check.sh [--firmware FILE]" "$work/stream-usage.err"; then
    echo "board-check-test: FAIL: the usage line is not stderr-only" >&2
    fail=1
fi
OUT="$work/stream-out" DTC=dtc-missing-pa1q "$here/check.sh" \
    >"$work/stream-nodtc.out" 2>"$work/stream-nodtc.err" || true
if [ -s "$work/stream-nodtc.out" ] ||
    ! grep -qxF "board: missing dtc-missing-pa1q" "$work/stream-nodtc.err"; then
    echo "board-check-test: FAIL: the missing-dtc line is not stderr-only" >&2
    fail=1
fi
OUT="$work/stream-out" "$here/check.sh" \
    >"$work/stream-pass.out" 2>"$work/stream-pass.err" || true
if ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/stream-pass.out" ||
    [ -s "$work/stream-pass.err" ]; then
    echo "board-check-test: FAIL: the pass line is not stdout-only" >&2
    fail=1
fi

# Quiet walks: the happy firmware log carries no dd records chatter
# and no suppressed dtc Error text from the bogus candidate.
if grep -qE "records in|Error" "$work/firmware.log"; then
    echo "board-check-test: FAIL: the happy firmware log has dd/dtc walk noise" >&2
    fail=1
fi

# First genuine FDT wins even when a second genuine follows: offset
# stays at the first (14 = junk only).
{
    printf 'junk-junk-junk'
    cat "$work/panel.dtb"
    cat "$work/panel.dtb"
} >"$work/twogenuine.bin"
rc=0
OUT="$work/twogenuine-out" "$here/check.sh" --firmware "$work/twogenuine.bin" \
    >"$work/twogenuine.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] ||
    ! grep -qxF "board: firmware at offset 14 ($panel_bytes bytes) carries the same panel" "$work/twogenuine.log"; then
    echo "board-check-test: FAIL: two genuine FDTs gave rc $rc without the offset-14 selection" >&2
    fail=1
fi

# Two missing rates refuse on the first missing (0x78), not the last.
sed -e 's/qcom,mdss-dsi-panel-framerate = <0x78>/qcom,mdss-dsi-panel-framerate = <0x7f>/' \
    -e 's/qcom,mdss-dsi-panel-framerate = <0x50>/qcom,mdss-dsi-panel-framerate = <0x7f>/' \
    "$work/panel.dts" >"$work/panel-twomiss.dts"
grep -qF 'qcom,mdss-dsi-panel-framerate = <0x7f>' "$work/panel-twomiss.dts" ||
    { echo "board-check-test: FAIL: two-missing-rate fixture not built" >&2; exit 1; }
"$dtc" -I dts -O dtb -o "$work/panel-twomiss.dtb" "$work/panel-twomiss.dts" 2>/dev/null || {
    echo "board-check-test: FAIL: cannot build the two-missing-rate DTB fixture" >&2
    exit 1
}
refuse_case twomisshz panel-twomiss.dtb "FAIL: firmware panel has no 0x78 Hz mode"

# Width/height/rate all wrong refuse on width: the height and rate
# greps run only behind the earlier gates.
sed -e 's/qcom,mdss-dsi-panel-width = <0x438>/qcom,mdss-dsi-panel-width = <0x439>/' \
    -e 's/qcom,mdss-dsi-panel-height = <0x924>/qcom,mdss-dsi-panel-height = <0x925>/' \
    -e 's/qcom,mdss-dsi-panel-framerate = <0x78>/qcom,mdss-dsi-panel-framerate = <0x7f>/' \
    "$work/panel.dts" >"$work/panel-badall.dts"
grep -qF 'qcom,mdss-dsi-panel-width = <0x439>' "$work/panel-badall.dts" ||
    { echo "board-check-test: FAIL: bad-all fixture not built" >&2; exit 1; }
"$dtc" -I dts -O dtb -o "$work/panel-badall.dtb" "$work/panel-badall.dts" 2>/dev/null || {
    echo "board-check-test: FAIL: cannot build the bad-all DTB fixture" >&2
    exit 1
}
refuse_case badall panel-badall.dtb "FAIL: firmware panel is not 1080 wide"

# The final firmware decompile failing (dtc rc 3) aborts under set -e:
# rc 3, no carries line, and stderr suppressed so the log stays clean.
cat >"$work/dtc-fwfail.sh" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then
        case \$a in *pa1q-firmware.dts) exit 3 ;; esac
    fi
    prev=\$a
done
exec "$real_dtc" "\$@"
EOF
chmod +x "$work/dtc-fwfail.sh"
rc=0
OUT="$work/fwfail-out" DTC="$work/dtc-fwfail.sh" "$here/check.sh" --firmware "$work/partition.bin" \
    >"$work/fwfail.log" 2>&1 || rc=$?
if [ "$rc" != 3 ] ||
    grep -qF "carries the same panel" "$work/fwfail.log" ||
    grep -qE "records in|Error" "$work/fwfail.log"; then
    echo "board-check-test: FAIL: a failing firmware decompile gave rc $rc (want 3, no carries line, clean log)" >&2
    fail=1
fi

# Reused OUT with a no-write decompile: the stale check.dts from the
# first good run must be removed, not counted into a false pass.
OUT="$work/reuse-out" "$here/check.sh" >"$work/reuse1.log" 2>&1 ||
    { echo "board-check-test: FAIL: the reused-OUT first run was refused" >&2; fail=1; }
rc=0
OUT="$work/reuse-out" DTC="$work/dtc-nowrite.sh" "$here/check.sh" >"$work/reuse2.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qF "cannot count" "$work/reuse2.log" ||
    grep -qF "board: pass" "$work/reuse2.log"; then
    echo "board-check-test: FAIL: a reused OUT counted a stale decompiled overlay (rc $rc)" >&2
    fail=1
fi

# --- Round-3 pins: the walk must stay anchored to its containers.
# A complete block anywhere in the tree must not count: facts moved
# onto the panel parent (O1), into a child of a timing node (O2), or
# a supply entry moved to the root (O3) all kept every count and
# passed the depth-anonymous walk.
scratch_refuse() { # NAME, refusal substring
    rc=0
    OUT="$work/$1-out" "$work/$1-src/check.sh" >"$work/$1.log" 2>&1 || rc=$?
    if [ "$rc" != 1 ] || ! grep -qF "$2" "$work/$1.log" ||
        grep -qF "board: pass" "$work/$1.log"; then
        echo "board-check-test: FAIL: $1 gave rc $rc without '$2'" >&2
        sed -n '1,12p' "$work/$1.log" >&2
        fail=1
    fi
}

# O1: the seven walker facts of fhd120hs moved onto the panel
# parent (only those: the block's other properties already exist
# on the parent and would duplicate).
mk_scratch fhdmove
awk -v out="$work/fhdprops.txt" 'BEGIN { inb = 0 }
    function fact(s) {
        return index(s, "qcom,mdss-dsi-panel-width = <0x438>;") ||
               index(s, "qcom,mdss-dsi-panel-height = <0x924>;") ||
               index(s, "qcom,mdss-dsi-panel-framerate = <") ||
               index(s, "qcom,mdss-dsc-slice-width = <0x21c>;") ||
               index(s, "qcom,mdss-dsc-slice-height = <0x3c>;") ||
               index(s, "qcom,lm-split = <0x21c 0x21c>;") ||
               index(s, "qcom,mdss-dsc-encoders = <0x02>;") }
    { if (!inb && index($0, "fhd120hs {")) { inb = 1; next }
      if (inb == 1 && $0 ~ /\};[ \t]*$/) { inb = 2; next }
      if (inb == 1 && fact($0)) print > out }' "$work/fhdmove-src/pa1q-overlay.dts"
awk -v props="$work/fhdprops.txt" 'BEGIN { inb = 0; ins = 0; n = 0
        while ((getline l < props) > 0) lines[++n] = l
        close(props) }
    function fact(s) {
        return index(s, "qcom,mdss-dsi-panel-width = <0x438>;") ||
               index(s, "qcom,mdss-dsi-panel-height = <0x924>;") ||
               index(s, "qcom,mdss-dsi-panel-framerate = <") ||
               index(s, "qcom,mdss-dsc-slice-width = <0x21c>;") ||
               index(s, "qcom,mdss-dsc-slice-height = <0x3c>;") ||
               index(s, "qcom,lm-split = <0x21c 0x21c>;") ||
               index(s, "qcom,mdss-dsc-encoders = <0x02>;") }
    { if (!inb && index($0, "fhd120hs {")) inb = 1
      else if (inb == 1 && $0 ~ /\};[ \t]*$/) inb = 2
      if (inb == 1 && fact($0)) next
      print
      if (!ins && index($0, "qcom,mdss-dsi-panel-name")) {
          for (i = 1; i <= n; i++) print lines[i]
          ins = 1 } }' "$work/fhdmove-src/pa1q-overlay.dts" >"$work/fhdmove-src/tmp.dts"
mv "$work/fhdmove-src/tmp.dts" "$work/fhdmove-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,mdss-dsi-panel-width = <0x438>;' "$work/fhdmove-src/pa1q-overlay.dts")" = 7 ] ||
    { echo "board-check-test: FAIL: O1 fixture lost the width count" >&2; exit 1; }
scratch_refuse fhdmove "FAIL: timing blocks:"

# O2: every fhd120hs fact wrapped in a child node inside it.
mk_scratch fhdchild
awk 'BEGIN { inb = 0 }
    { if (!inb && index($0, "fhd120hs {")) { print; print "\t\t\t\t\t\tinner-timings {"; inb = 1; next }
      if (inb == 1 && $0 ~ /\};[ \t]*$/) { print "\t\t\t\t\t\t};"; print; inb = 2; next }
      print }' "$work/fhdchild-src/pa1q-overlay.dts" >"$work/fhdchild-src/tmp.dts"
mv "$work/fhdchild-src/tmp.dts" "$work/fhdchild-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,mdss-dsi-panel-width = <0x438>;' "$work/fhdchild-src/pa1q-overlay.dts")" = 7 ] ||
    { echo "board-check-test: FAIL: O2 fixture lost the width count" >&2; exit 1; }
scratch_refuse fhdchild "FAIL: timing blocks:"

# O3: the whole vdd supply entry moved to the root node.
mk_scratch entryroot
awk -v out="$work/entry1.txt" 'BEGIN { inb = 0 }
    { if (!inb && index($0, "qcom,panel-supply-entry@1 {")) inb = 1
      if (inb == 1) { print > out; if ($0 ~ /\};[ \t]*$/) inb = 2 } }' \
    "$work/entryroot-src/pa1q-overlay.dts"
awk 'BEGIN { inb = 0 }
    { if (!inb && index($0, "qcom,panel-supply-entry@1 {")) { inb = 1; next }
      if (inb == 1 && $0 ~ /\};[ \t]*$/) { inb = 2; next }
      if (inb == 1) next
      print }' "$work/entryroot-src/pa1q-overlay.dts" >"$work/entryroot-src/tmp.dts"
# Reinsert as the root node's last child (props must precede
# subnodes, so not right after the root opening line).
head -n -1 "$work/entryroot-src/tmp.dts" >"$work/entryroot-src/tmp2.dts"
cat "$work/entry1.txt" >>"$work/entryroot-src/tmp2.dts"
printf '};\n' >>"$work/entryroot-src/tmp2.dts"
mv "$work/entryroot-src/tmp2.dts" "$work/entryroot-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,supply-name = "vdd";' "$work/entryroot-src/pa1q-overlay.dts")" = 1 ] ||
    { echo "board-check-test: FAIL: O3 fixture lost the vdd entry" >&2; exit 1; }
scratch_refuse entryroot "FAIL: supply entries:"

# Per-fact compensation (the timecomp shape for every other fact):
# corrupt the first timing block's fact, move the correct line onto
# the panel parent. The global count is preserved; only the
# per-block walk can refuse. Dropping any one conjunct of the walk
# lets that block pass.
timing_comp() { # NAME PATTERN BAD GOOD INSERTLINE WANTCOUNT
    mk_scratch "tc$1"
    awk -v pat="$2" -v bad="$3" -v gud="$4" 'BEGIN { d = 0 }
        { if (!d && index($0, pat)) { sub(bad, gud); d = 1 } print }' \
        "$work/tc$1-src/pa1q-overlay.dts" >"$work/tc$1-src/tmp.dts"
    awk -v ins="$5" '{ print; if (!n && index($0, "qcom,mdss-dsi-panel-name")) { print ins; n = 1 } }' \
        "$work/tc$1-src/tmp.dts" >"$work/tc$1-src/tmp2.dts"
    mv "$work/tc$1-src/tmp2.dts" "$work/tc$1-src/pa1q-overlay.dts"
    [ "$(grep -c -F "$2" "$work/tc$1-src/pa1q-overlay.dts")" = "$6" ] ||
        { echo "board-check-test: FAIL: tc$1 fixture lost the count" >&2; exit 1; }
    scratch_refuse "tc$1" "FAIL: timing blocks:"
}
timing_comp height 'qcom,mdss-dsi-panel-height = <0x924>;' '<0x924>' '<0x925>' \
    '						qcom,mdss-dsi-panel-height = <0x924>;' 7
# The framerate case deletes the line instead of corrupting its
# value: the walk flags any framerate value, so only absence from
# the block (with the correct line compensated onto the parent,
# keeping the exact-value count at 1) isolates the conjunct.
mk_scratch tcrate
awk 'BEGIN { d = 0 }
    { if (!d && index($0, "qcom,mdss-dsi-panel-framerate = <0x78>;")) { d = 1; next } print }' \
    "$work/tcrate-src/pa1q-overlay.dts" >"$work/tcrate-src/tmp.dts"
awk '{ print; if (!n && index($0, "qcom,mdss-dsi-panel-name")) {
          print "\t\t\t\t\t\tqcom,mdss-dsi-panel-framerate = <0x78>;"; n = 1 } }' \
    "$work/tcrate-src/tmp.dts" >"$work/tcrate-src/tmp2.dts"
mv "$work/tcrate-src/tmp2.dts" "$work/tcrate-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,mdss-dsi-panel-framerate = <0x78>;' "$work/tcrate-src/pa1q-overlay.dts")" = 1 ] ||
    { echo "board-check-test: FAIL: tcrate fixture lost the 0x78 count" >&2; exit 1; }
scratch_refuse tcrate "FAIL: timing blocks:"
timing_comp swidth 'qcom,mdss-dsc-slice-width = <0x21c>;' '<0x21c>' '<0x21d>' \
    '						qcom,mdss-dsc-slice-width = <0x21c>;' 7
timing_comp sheight 'qcom,mdss-dsc-slice-height = <0x3c>;' '<0x3c>' '<0x3d>' \
    '						qcom,mdss-dsc-slice-height = <0x3c>;' 7
timing_comp lmsplit 'qcom,lm-split = <0x21c 0x21c>;' '<0x21c 0x21c>' '<0x21c 0x21d>' \
    '						qcom,lm-split = <0x21c 0x21c>;' 7
timing_comp encoders 'qcom,mdss-dsc-encoders = <0x02>;' '<0x02>' '<0x03>' \
    '						qcom,mdss-dsc-encoders = <0x02>;' 7

# Clearing on open: deleting the height from the SECOND timing block
# must refuse (a walk that never clears inherits the first block's
# height and passes the second block).
mk_scratch secondheight
awk 'BEGIN { d = 0 }
    { if (index($0, "qcom,mdss-dsi-panel-height = <0x924>;")) { d++; if (d == 2) next } print }' \
    "$work/secondheight-src/pa1q-overlay.dts" >"$work/secondheight-src/tmp.dts"
mv "$work/secondheight-src/tmp.dts" "$work/secondheight-src/pa1q-overlay.dts"
scratch_refuse secondheight "FAIL: timing blocks:"

# Supply clearing: tvdd's min line deleted, the correct min moved
# onto the supply container (count preserved). First move the tvdd
# entry to sit right after vddio (their mins are both 1.8 V): an
# unclear-at-open walk then lends tvdd vddio's min and passes it,
# while the clearing walk sees tvdd's own empty min and refuses.
mk_scratch tvddmin
awk -v out="$work/tvddentry.txt" 'BEGIN { inb = 0 }
    { if (!inb && index($0, "qcom,panel-supply-entry@3 {")) inb = 1
      if (inb == 1) { print > out; if ($0 ~ /\};[ \t]*$/) inb = 2 } }' \
    "$work/tvddmin-src/pa1q-overlay.dts"
awk -v ent="$work/tvddentry.txt" 'BEGIN { inb = 0; zero = 0; n = 0
        while ((getline l < ent) > 0) lines[++n] = l
        close(ent) }
    { if (!inb && index($0, "qcom,panel-supply-entry@3 {")) { inb = 1; next }
      if (inb == 1 && $0 ~ /\};[ \t]*$/) { inb = 2; next }
      if (inb == 1) next
      if (!zero && index($0, "qcom,panel-supply-entry@0 {")) zero = 1
      print
      if (zero == 1 && $0 ~ /\};[ \t]*$/) {
          for (i = 1; i <= n; i++) print lines[i]
          zero = 2 } }' "$work/tvddmin-src/pa1q-overlay.dts" >"$work/tvddmin-src/tmp.dts"
mv "$work/tvddmin-src/tmp.dts" "$work/tvddmin-src/pa1q-overlay.dts"
awk 'BEGIN { d = 0 }
    { if (index($0, "qcom,supply-min-voltage = <0x1b7740>;")) { d++; if (d == 2) next } print }' \
    "$work/tvddmin-src/pa1q-overlay.dts" >"$work/tvddmin-src/tmp.dts"
awk '{ print; if (!n && index($0, "dsi_panel_pwr_supply {")) {
          print "\t\t\t\tqcom,supply-min-voltage = <0x1b7740>;"; n = 1 } }' \
    "$work/tvddmin-src/tmp.dts" >"$work/tvddmin-src/tmp2.dts"
mv "$work/tvddmin-src/tmp2.dts" "$work/tvddmin-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,supply-min-voltage = <0x1b7740>;' "$work/tvddmin-src/pa1q-overlay.dts")" = 2 ] ||
    { echo "board-check-test: FAIL: tvddmin fixture lost the min count" >&2; exit 1; }
scratch_refuse tvddmin "FAIL: supply entries:"

# Single-field swaps: only the mins (or only the maxes) of vdd/vci
# trade places. Every global count survives; each entry then carries
# a min/max pair that is not its own.
mk_scratch minswap
sed -i \
    -e 's/qcom,supply-min-voltage = <0xf4240>;/qcom,supply-min-voltage = <0xaaaaa0>;/' \
    -e 's/qcom,supply-min-voltage = <0x2dc6c0>;/qcom,supply-min-voltage = <0xf4240>;/' \
    -e 's/qcom,supply-min-voltage = <0xaaaaa0>;/qcom,supply-min-voltage = <0x2dc6c0>;/' \
    "$work/minswap-src/pa1q-overlay.dts"
scratch_refuse minswap "FAIL: supply entries:"
mk_scratch maxswap
sed -i \
    -e 's/qcom,supply-max-voltage = <0x10c8e0>;/qcom,supply-max-voltage = <0xaaaaa0>;/' \
    -e 's/qcom,supply-max-voltage = <0x2dc6c0>;/qcom,supply-max-voltage = <0x10c8e0>;/' \
    -e 's/qcom,supply-max-voltage = <0xaaaaa0>;/qcom,supply-max-voltage = <0x2dc6c0>;/' \
    "$work/maxswap-src/pa1q-overlay.dts"
scratch_refuse maxswap "FAIL: supply entries:"

# Candidate decompile gate: a dtc that writes a panel-carrying
# candidate.dts but exits 1 must have the candidate skipped (the
# walk refuses no-FDT), and its stderr stays suppressed.
cat >"$work/dtc-candfail.sh" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then
        case \$a in
        *pa1q-candidate.dts) cp "$work/panel.dts" "\$a"; echo "Error: bogus candidate" >&2; exit 1 ;;
        esac
    fi
    prev=\$a
done
exec "$real_dtc" "\$@"
EOF
chmod +x "$work/dtc-candfail.sh"
rc=0
OUT="$work/candfail-out" DTC="$work/dtc-candfail.sh" "$here/check.sh" --firmware "$work/partition.bin" \
    >"$work/candfail.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/candfail.log" ||
    grep -qF "carries the same panel" "$work/candfail.log" ||
    grep -qF "Error" "$work/candfail.log"; then
    echo "board-check-test: FAIL: a failed candidate decompile gave rc $rc (want the no-FDT refusal, quiet)" >&2
    fail=1
fi

# The stale candidate is removed before each decompile: a reused OUT
# whose dtc exits 0 without writing must refuse, not count the stale
# genuine candidate.dts from the previous run.
OUT="$work/candreuse-out" "$here/check.sh" --firmware "$work/partition.bin" \
    >"$work/candreuse1.log" 2>&1 ||
    { echo "board-check-test: FAIL: the candidate-reuse first run was refused" >&2; fail=1; }
cat >"$work/dtc-candnowrite.sh" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then
        case \$a in *pa1q-candidate.dts) exit 0 ;; esac
    fi
    prev=\$a
done
exec "$real_dtc" "\$@"
EOF
chmod +x "$work/dtc-candnowrite.sh"
rc=0
OUT="$work/candreuse-out" DTC="$work/dtc-candnowrite.sh" "$here/check.sh" --firmware "$work/partition.bin" \
    >"$work/candreuse2.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/candreuse2.log" ||
    grep -qF "carries the same panel" "$work/candreuse2.log"; then
    echo "board-check-test: FAIL: a stale candidate.dts was counted (rc $rc)" >&2
    fail=1
fi

# The final firmware decompile stays quiet: a loud dtc failure there
# aborts rc3 with nothing on the log (stderr suppressed).
cat >"$work/dtc-fwfail-loud.sh" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then
        case \$a in
        *pa1q-firmware.dts) echo "FATAL ERROR: boom" >&2; exit 3 ;;
        esac
    fi
    prev=\$a
done
exec "$real_dtc" "\$@"
EOF
chmod +x "$work/dtc-fwfail-loud.sh"
rc=0
OUT="$work/fwfailloud-out" DTC="$work/dtc-fwfail-loud.sh" "$here/check.sh" --firmware "$work/partition.bin" \
    >"$work/fwfailloud.log" 2>&1 || rc=$?
if [ "$rc" != 3 ] ||
    grep -qF "carries the same panel" "$work/fwfailloud.log" ||
    grep -qF "FATAL" "$work/fwfailloud.log"; then
    echo "board-check-test: FAIL: a loud firmware decompile gave rc $rc (want 3, clean log)" >&2
    fail=1
fi

# Round-4 pins: the OUT-as-file refusal is the ONLY line (a raw
# mkdir error ahead of it still passes a line-presence grep).
if [ "$(wc -l <"$work/outfile.log" | tr -d ' ')" != 1 ]; then
    echo "board-check-test: FAIL: OUT as a file left more than the one named refusal" >&2
    fail=1
fi

# A failed overlay compile removes the stale dtb from a reused OUT.
rm -rf "$work/brokensrc" "$work/broken-out"
mkdir -p "$work/brokensrc" "$work/broken-out"
cp "$here/check.sh" "$work/brokensrc/check.sh"
printf 'STALE\n' >"$work/broken-out/pa1q-overlay.dtb"
printf '/dts-v1/;\n/ { broken syntax here };\n' >"$work/brokensrc/pa1q-overlay.dts"
rc=0
OUT="$work/broken-out" "$work/brokensrc/check.sh" >"$work/broken.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || [ -e "$work/broken-out/pa1q-overlay.dtb" ] ||
    ! grep -qxF "board: FAIL (the overlay does not compile)" "$work/broken.log"; then
    echo "board-check-test: FAIL: a broken overlay gave rc $rc or left its stale dtb" >&2
    fail=1
fi

# A decompile that writes nothing must hit the cannot-count guard,
# never an unguarded integer compare on every need.
cat >"$work/dtc-checknowrite.sh" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then
        case \$a in *pa1q-overlay.check.dts) exit 0 ;; esac
    fi
    prev=\$a
done
exec "$real_dtc" "\$@"
EOF
chmod +x "$work/dtc-checknowrite.sh"
rc=0
OUT="$work/checknowrite-out" DTC="$work/dtc-checknowrite.sh" "$here/check.sh" \
    >"$work/checknowrite.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || grep -qF "integer expected" "$work/checknowrite.log" ||
    ! grep -qF "cannot count" "$work/checknowrite.log"; then
    echo "board-check-test: FAIL: a no-write decompile gave rc $rc without the cannot-count guard" >&2
    fail=1
fi

# Firmware success stdout is exactly the two progress lines.
rc=0
OUT="$work/fwstdout-out" "$here/check.sh" --firmware "$work/partition.bin" \
    >"$work/fwstdout.out" 2>"$work/fwstdout.err" || rc=$?
if [ "$rc" != 0 ] || [ -s "$work/fwstdout.err" ] ||
    [ "$(wc -l <"$work/fwstdout.out" | tr -d ' ')" != 2 ] ||
    ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/fwstdout.out"; then
    echo "board-check-test: FAIL: firmware success stdout/stderr shape changed (rc $rc)" >&2
    fail=1
fi

# A name-less first FDT must not mask the genuine tree behind it.
{
    cat "$work/panel-wrongname.dtb"
    cat "$work/panel.dtb"
} >"$work/wrongname-genuine.bin"
wrongname_bytes=$(wc -c <"$work/panel-wrongname.dtb" | tr -d ' ')
rc=0
OUT="$work/wrongname-genuine-out" "$here/check.sh" --firmware "$work/wrongname-genuine.bin" \
    >"$work/wrongname-genuine.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] ||
    ! grep -qxF "board: firmware at offset $wrongname_bytes ($panel_bytes bytes) carries the same panel" "$work/wrongname-genuine.log"; then
    echo "board-check-test: FAIL: a name-less first FDT masked the genuine tree (rc $rc)" >&2
    fail=1
fi

# With two rates missing the refusal names the FIRST missing rate in
# check order (0x18 before 0x0a).
cat >"$work/panel-miss2.dts" <<'EOF'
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
};
EOF
"$dtc" -I dts -O dtb -o "$work/panel-miss2.dtb" "$work/panel-miss2.dts" 2>/dev/null ||
    { echo "board-check-test: FAIL: cannot build the two-missing-rates fixture" >&2; fail=1; }
rc=0
OUT="$work/miss2-out" "$here/check.sh" --firmware "$work/panel-miss2.dtb" \
    >"$work/miss2.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: firmware panel has no 0x18 Hz mode" "$work/miss2.log"; then
    echo "board-check-test: FAIL: two missing rates gave rc $rc without naming 0x18 first" >&2
    fail=1
fi

# The stale firmware dts is removed before the final decompile: a
# reused OUT whose dtc writes nothing must not keep the old tree.
OUT="$work/fwreuse-out" "$here/check.sh" --firmware "$work/partition.bin" \
    >"$work/fwreuse1.log" 2>&1 ||
    { echo "board-check-test: FAIL: the firmware-reuse first run was refused" >&2; fail=1; }
cat >"$work/dtc-fwinitnowrite.sh" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then
        case \$a in *pa1q-firmware.dts) exit 0 ;; esac
    fi
    prev=\$a
done
exec "$real_dtc" "\$@"
EOF
chmod +x "$work/dtc-fwinitnowrite.sh"
rc=0
OUT="$work/fwreuse-out" DTC="$work/dtc-fwinitnowrite.sh" "$here/check.sh" --firmware "$work/partition.bin" \
    >"$work/fwreuse2.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] || [ -e "$work/fwreuse-out/pa1q-firmware.dts" ]; then
    echo "board-check-test: FAIL: a stale firmware.dts survived a no-write final decompile (rc $rc)" >&2
    fail=1
fi

# --- Round-5 pins: path quoting, PATH lookup, exact walk counts,
# need order, loud decompile text, stale-file removal, size guards.
# A spaced script path resolves its overlay (quoted dirname).
mkdir -p "$work/spaced dir"
cp "$here/check.sh" "$here/pa1q-overlay.dts" "$work/spaced dir/"
rc=0
OUT="$work/spaced-out" "$work/spaced dir/check.sh" >"$work/spaced.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] ||
    ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/spaced.log"; then
    echo "board-check-test: FAIL: a spaced-path copy gave rc $rc without the pass line" >&2
    fail=1
fi

# dtc lookup needs no which binary: the builtin command -v suffices.
mkdir -p "$work/farm"
for t in dirname mkdir rm cat grep awk cut wc tr od dd cmp; do
    ln -sf "$(command -v "$t")" "$work/farm/$t" ||
        { echo "board-check-test: FAIL: cannot farm $t" >&2; exit 1; }
done
ln -sf "$real_dtc" "$work/farm/dtc"
rc=0
PATH="$work/farm" OUT="$work/farm-out" "$here/check.sh" >"$work/farm.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] || grep -qF "board: missing" "$work/farm.log" ||
    ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/farm.log"; then
    echo "board-check-test: FAIL: a PATH without which gave rc $rc (want the pass)" >&2
    fail=1
fi

# Each later external missing refuses by name up front (rc 1, exact
# line), never a bare 127 at first use: dd in the firmware walk, awk
# and cut in the overlay counts, grep/od/wc/tr in the FDT scan.
for t in mkdir rm cat grep awk cut wc tr od dd cmp; do
    farmx=$work/farm-no-$t
    rm -rf "$farmx"
    mkdir -p "$farmx"
    for u in dirname mkdir rm cat grep awk cut wc tr od dd cmp; do
        [ "$u" = "$t" ] && continue
        ln -sf "$(command -v "$u")" "$farmx/$u" ||
            { echo "board-check-test: FAIL: cannot farm $u" >&2; exit 1; }
    done
    ln -sf "$real_dtc" "$farmx/dtc"
    rc=0
    PATH="$farmx" OUT="$work/farm-no-$t-out" "$here/check.sh" \
        >"$work/farm-no-$t.log" 2>&1 || rc=$?
    if [ "$rc" != 1 ] || ! grep -qxF "board: missing $t" "$work/farm-no-$t.log"; then
        echo "board-check-test: FAIL: missing $t gave rc $rc without its exact refusal" >&2
        cat "$work/farm-no-$t.log" >&2
        fail=1
    fi
done

# Missing dirname refuses by name before here is computed (rc 1),
# never a bare 127 at the first line.
farmnd=$work/farm-no-dirname
rm -rf "$farmnd"
mkdir -p "$farmnd"
for t in mkdir rm cat grep awk cut wc tr od dd cmp; do
    ln -sf "$(command -v "$t")" "$farmnd/$t" ||
        { echo "board-check-test: FAIL: cannot farm $t" >&2; exit 1; }
done
ln -sf "$real_dtc" "$farmnd/dtc"
rc=0
PATH="$farmnd" OUT="$work/farm-no-dirname-out" "$here/check.sh" \
    >"$work/farm-no-dirname.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "board: missing dirname" "$work/farm-no-dirname.log"; then
    echo "board-check-test: FAIL: missing dirname gave rc $rc without its exact refusal" >&2
    cat "$work/farm-no-dirname.log" >&2
    fail=1
fi

# A read-only (444) firmware file is readable enough: the refusal is
# on unreadability, not writability. Non-root only: uid 0 writes anyway.
if [ "$(id -u)" != 0 ]; then
    cp "$work/panel.dtb" "$work/fw444.bin"
    chmod 444 "$work/fw444.bin"
    rc=0
    OUT="$work/fw444-out" "$here/check.sh" --firmware "$work/fw444.bin" \
        >"$work/fw444.log" 2>&1 || rc=$?
    chmod 644 "$work/fw444.bin"
    if [ "$rc" != 0 ] ||
        ! grep -qxF "board: firmware at offset 0 ($panel_bytes bytes) carries the same panel" "$work/fw444.log"; then
        echo "board-check-test: FAIL: a chmod-444 firmware gave rc $rc (want the offset-0 carries line)" >&2
        fail=1
    fi
fi

# Need order is pinned: on the two-defect overlay the width FAIL
# precedes the height FAIL (the block order in check.sh).
wn=$(grep -n -F "FAIL: panel width 1080:" "$work/twodefect.log" | cut -d: -f1)
hn=$(grep -n -F "FAIL: panel height 2340:" "$work/twodefect.log" | cut -d: -f1)
if [ -z "$wn" ] || [ -z "$hn" ] || [ "$wn" -ge "$hn" ]; then
    echo "board-check-test: FAIL: the two-defect FAILs are not in width-before-height order" >&2
    fail=1
fi

# A loud decompile failure puts the dtc text on stdout and the FAIL
# line on stderr (the cat of dtc-check.log), never a silent refusal.
cat >"$work/dtc-declloud.sh" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then
        case \$a in *pa1q-overlay.check.dts) echo "Error: decompile-boom" >&2; exit 1 ;; esac
    fi
    prev=\$a
done
exec "$real_dtc" "\$@"
EOF
chmod +x "$work/dtc-declloud.sh"
rc=0
OUT="$work/declloud-out" DTC="$work/dtc-declloud.sh" "$here/check.sh" \
    >"$work/declloud.out" 2>"$work/declloud.err" || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "Error: decompile-boom" "$work/declloud.out" ||
    ! grep -qxF "board: FAIL (the compiled overlay does not decompile)" "$work/declloud.err" ||
    grep -qF "board: pass" "$work/declloud.out"; then
    echo "board-check-test: FAIL: a loud decompile gave rc $rc without its text on stdout" >&2
    fail=1
fi

# The stale check.dts is removed before decompiling: a pre-seeded
# STALE line never reaches stdout, and a no-write decompile refuses
# cannot-count instead of counting the stale file.
mkdir -p "$work/stale-out"
printf 'STALE-CHECK-LINE\n' >"$work/stale-out/pa1q-overlay.check.dts"
rc=0
OUT="$work/stale-out" DTC="$work/dtc-checknowrite.sh" "$here/check.sh" \
    >"$work/stale.out" 2>"$work/stale.err" || rc=$?
if [ "$rc" != 1 ] || ! grep -qF "cannot count" "$work/stale.out" ||
    grep -qF "STALE-CHECK-LINE" "$work/stale.out"; then
    echo "board-check-test: FAIL: a stale check.dts survived or leaked (rc $rc)" >&2
    fail=1
fi

# Exact walk counts on the existing fixtures (a bare substring left
# the parenthesised counts free to drift).
if ! grep -qxF "FAIL: timing blocks: want 7 timing nodes each carrying width/height/rate/DSC, found 7 (1 incomplete)" "$work/tcheight.log"; then
    echo "board-check-test: FAIL: the tcheight timing line is not exactly found 7 (1 incomplete)" >&2
    fail=1
fi
if ! grep -qxF "FAIL: supply entries: want 4 entries each carrying its own name/min/max, found 4 (2 mismatched)" "$work/supplyswap.log"; then
    echo "board-check-test: FAIL: the supplyswap supply line is not exactly found 4 (2 mismatched)" >&2
    fail=1
fi

# Supply max clearing (the tvddmin shape for smx): tvdd moved after
# vddio, its max line deleted, the correct max compensated onto the
# container (count preserved). An unclear-at-open walk lends tvdd
# vddio's max and passes it.
mk_scratch tvddmax
awk -v out="$work/tvddentrymax.txt" 'BEGIN { inb = 0 }
    { if (!inb && index($0, "qcom,panel-supply-entry@3 {")) inb = 1
      if (inb == 1) { print > out; if ($0 ~ /\};[ \t]*$/) inb = 2 } }' \
    "$work/tvddmax-src/pa1q-overlay.dts"
awk -v ent="$work/tvddentrymax.txt" 'BEGIN { inb = 0; zero = 0; n = 0
        while ((getline l < ent) > 0) lines[++n] = l
        close(ent) }
    { if (!inb && index($0, "qcom,panel-supply-entry@3 {")) { inb = 1; next }
      if (inb == 1 && $0 ~ /\};[ \t]*$/) { inb = 2; next }
      if (inb == 1) next
      if (!zero && index($0, "qcom,panel-supply-entry@0 {")) zero = 1
      print
      if (zero == 1 && $0 ~ /\};[ \t]*$/) {
          for (i = 1; i <= n; i++) print lines[i]
          zero = 2 } }' "$work/tvddmax-src/pa1q-overlay.dts" >"$work/tvddmax-src/tmp.dts"
mv "$work/tvddmax-src/tmp.dts" "$work/tvddmax-src/pa1q-overlay.dts"
awk 'BEGIN { d = 0 }
    { if (index($0, "qcom,supply-max-voltage = <0x1b7740>;")) { d++; if (d == 2) next } print }' \
    "$work/tvddmax-src/pa1q-overlay.dts" >"$work/tvddmax-src/tmp.dts"
awk '{ print; if (!n && index($0, "dsi_panel_pwr_supply {")) {
          print "\t\t\t\tqcom,supply-max-voltage = <0x1b7740>;"; n = 1 } }' \
    "$work/tvddmax-src/tmp.dts" >"$work/tvddmax-src/tmp2.dts"
mv "$work/tvddmax-src/tmp2.dts" "$work/tvddmax-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,supply-max-voltage = <0x1b7740>;' "$work/tvddmax-src/pa1q-overlay.dts")" = 2 ] ||
    { echo "board-check-test: FAIL: tvddmax fixture lost the max count" >&2; exit 1; }
scratch_refuse tvddmax "FAIL: supply entries:"
if ! grep -qxF "FAIL: supply entries: want 4 entries each carrying its own name/min/max, found 4 (1 mismatched)" "$work/tvddmax.log"; then
    echo "board-check-test: FAIL: the tvddmax supply line is not exactly found 4 (1 mismatched)" >&2
    fail=1
fi

# Width clearing: the SECOND timing block's width deleted, the
# correct width compensated onto the panel parent (count preserved).
# An unclear-at-open walk inherits the first block's width, counts
# the block, and passes it.
mk_scratch widthclear
awk 'BEGIN { d = 0 }
    { if (index($0, "qcom,mdss-dsi-panel-width = <0x438>;")) { d++; if (d == 2) next } print }' \
    "$work/widthclear-src/pa1q-overlay.dts" >"$work/widthclear-src/tmp.dts"
awk '{ print; if (!n && index($0, "qcom,mdss-dsi-panel-name")) {
          print "\t\t\t\t\t\tqcom,mdss-dsi-panel-width = <0x438>;"; n = 1 } }' \
    "$work/widthclear-src/tmp.dts" >"$work/widthclear-src/tmp2.dts"
mv "$work/widthclear-src/tmp2.dts" "$work/widthclear-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,mdss-dsi-panel-width = <0x438>;' "$work/widthclear-src/pa1q-overlay.dts")" = 7 ] ||
    { echo "board-check-test: FAIL: widthclear fixture lost the width count" >&2; exit 1; }
scratch_refuse widthclear "FAIL: timing blocks:"
if ! grep -qxF "FAIL: timing blocks: want 7 timing nodes each carrying width/height/rate/DSC, found 7 (1 incomplete)" "$work/widthclear.log"; then
    echo "board-check-test: FAIL: the widthclear timing line is not exactly found 7 (1 incomplete)" >&2
    fail=1
fi

# A truncated size field (magic at EOF) is one quiet FAIL line:
# stdout carries only the refusal, stderr stays empty.
{
    printf 'junk-junk-junk'
    printf '\320\015\376\355'
} >"$work/trunc.bin"
rc=0
OUT="$work/trunc-out" "$here/check.sh" --firmware "$work/trunc.bin" \
    >"$work/trunc.out" 2>"$work/trunc.err" || rc=$?
if [ "$rc" != 1 ] || [ -s "$work/trunc.err" ] ||
    [ "$(wc -l <"$work/trunc.out" | tr -d ' ')" != 1 ] ||
    ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/trunc.out"; then
    echo "board-check-test: FAIL: a truncated magic gave rc $rc without the single quiet FAIL line" >&2
    fail=1
fi

# A genuine ~6 MB DTB is under the 50 MB candidate cap and accepted
# at its offset (a lowered cap would skip it and refuse no-FDT).
head -c 6000000 /dev/zero | tr '\000' 'a' >"$work/padchars.txt"
{ printf '\tpad = "'; cat "$work/padchars.txt"; printf '";\n'; } >"$work/padline.txt"
awk -v pad="$work/padline.txt" '{ print; if (!d && $0 ~ /^\/ \{/) {
         while ((getline l < pad) > 0) print l; d = 1 } }' \
    "$work/panel.dts" >"$work/panel-big.dts"
grep -qF 'pad = "' "$work/panel-big.dts" ||
    { echo "board-check-test: FAIL: big-DTB fixture not built" >&2; exit 1; }
"$dtc" -I dts -O dtb -o "$work/panel-big.dtb" "$work/panel-big.dts" 2>/dev/null ||
    { echo "board-check-test: FAIL: cannot build the big DTB fixture" >&2; exit 1; }
big_bytes=$(wc -c <"$work/panel-big.dtb" | tr -d ' ')
[ "$big_bytes" -gt 5000000 ] ||
    { echo "board-check-test: FAIL: big DTB fixture is only $big_bytes bytes" >&2; exit 1; }
{
    printf 'junk-junk-junk'
    cat "$work/panel-big.dtb"
} >"$work/bigfw.bin"
rc=0
OUT="$work/bigfw-out" "$here/check.sh" --firmware "$work/bigfw.bin" \
    >"$work/bigfw.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] ||
    ! grep -qxF "board: firmware at offset 14 ($big_bytes bytes) carries the same panel" "$work/bigfw.log"; then
    echo "board-check-test: FAIL: a ~6 MB genuine DTB gave rc $rc without the offset-14 carries line" >&2
    fail=1
fi

# A claimed 60 MB candidate over the cap is skipped before any dd:
# the refusal leaves no candidate.dtb behind.
truncate -s 61M "$work/sparse.bin"
printf '\320\015\376\355\003\223\207\000' | dd of="$work/sparse.bin" bs=1 conv=notrunc status=none
rc=0
OUT="$work/sparse-out" "$here/check.sh" --firmware "$work/sparse.bin" \
    >"$work/sparse.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/sparse.log" ||
    [ -e "$work/sparse-out/pa1q-candidate.dtb" ]; then
    echo "board-check-test: FAIL: a 60 MB claim gave rc $rc or left a candidate.dtb" >&2
    fail=1
fi

# The extracted firmware DTB is exactly the panel DTB bytes (not the
# whole file from the winning offset): cmp on the two-genuine run.
if ! cmp -s "$work/twogenuine-out/pa1q-firmware.dtb" "$work/panel.dtb"; then
    echo "board-check-test: FAIL: the extracted firmware DTB differs from the panel DTB" >&2
    fail=1
fi

# The decompiled firmware text is DTS text (a final -O dts), not a raw
# DTB re-dump: it starts with the /dts-v1/ header.
if [ "$(head -c 8 "$work/twogenuine-out/pa1q-firmware.dts")" != "/dts-v1/" ]; then
    echo "board-check-test: FAIL: the firmware decompile does not start with /dts-v1/" >&2
    fail=1
fi

# --- Round-7 pins: need order, candidate size bounds. ---

# Need order is the check.sh order: panel name before panel width.
mk_scratch needorder
sed -i \
    -e 's/qcom,mdss-dsi-panel-name = "PA1_S6E3FAE_AMB616FL03";/qcom,mdss-dsi-panel-name = "PA1_WRONG";/' \
    -e 's/qcom,mdss-dsi-panel-width = <0x438>;/qcom,mdss-dsi-panel-width = <0x439>;/g' \
    "$work/needorder-src/pa1q-overlay.dts"
rc=0
OUT="$work/needorder-out" "$work/needorder-src/check.sh" >"$work/needorder.log" 2>&1 || rc=$?
name_line=$(grep -n "FAIL: panel name:" "$work/needorder.log" | head -1 | cut -d: -f1)
width_line=$(grep -n "FAIL: panel width 1080:" "$work/needorder.log" | head -1 | cut -d: -f1)
if [ "$rc" != 1 ] || [ -z "$name_line" ] || [ -z "$width_line" ] ||
    [ "$name_line" -ge "$width_line" ]; then
    echo "board-check-test: FAIL: panel name/width FAILs are not in name,width order (rc $rc)" >&2
    fail=1
fi

# The spi need precedes the timing walker: with spi wrong and the
# second timing block's height deleted, touch spi FAILs first.
mk_scratch spiorder
sed -i 's/spi-max-frequency = <0x989680>;/spi-max-frequency = <0x989681>;/' \
    "$work/spiorder-src/pa1q-overlay.dts"
awk 'BEGIN { n = 0 } { if (index($0, "qcom,mdss-dsi-panel-height = <0x924>;")) { n++; if (n == 2) next } print }' \
    "$work/spiorder-src/pa1q-overlay.dts" >"$work/spiorder-src/tmp.dts"
mv "$work/spiorder-src/tmp.dts" "$work/spiorder-src/pa1q-overlay.dts"
rc=0
OUT="$work/spiorder-out" "$work/spiorder-src/check.sh" >"$work/spiorder.log" 2>&1 || rc=$?
spi_line=$(grep -n "FAIL: touch spi frequency:" "$work/spiorder.log" | head -1 | cut -d: -f1)
timing_line=$(grep -n "FAIL: timing blocks:" "$work/spiorder.log" | head -1 | cut -d: -f1)
if [ "$rc" != 1 ] || [ -z "$spi_line" ] || [ -z "$timing_line" ] ||
    [ "$spi_line" -ge "$timing_line" ]; then
    echo "board-check-test: FAIL: spi/timing FAILs are not in spi,timing order (rc $rc)" >&2
    fail=1
fi

# --- Round-6 pins: remaining walker clears, supply gates, stream
# splits, need order, and quoted/fresh paths.

# A spaced OUT directory is one quoted path to mkdir.
rc=0
OUT="$work/out dir" "$here/check.sh" >"$work/spacedout.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] ||
    ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/spacedout.log"; then
    echo "board-check-test: FAIL: a spaced OUT gave rc $rc without the pass line" >&2
    fail=1
fi

# Stream splits the merged logs above cannot see: a need FAIL is
# stdout-only, a compile refusal puts the dtc text on stdout and
# the FAIL line on stderr, a firmware mismatch is stdout-only.
rc=0
OUT="$work/needstream-out" "$work/undercount-src/check.sh" \
    >"$work/needstream.out" 2>"$work/needstream.err" || rc=$?
if [ "$rc" != 1 ] || [ -s "$work/needstream.err" ] ||
    ! grep -qxF "FAIL: panel width 1080: want 7 of 'qcom,mdss-dsi-panel-width = <0x438>;', found 6" "$work/needstream.out"; then
    echo "board-check-test: FAIL: a need failure gave rc $rc without the stdout-only FAIL line" >&2
    fail=1
fi
rc=0
OUT="$work/compstream-out" "$work/badsyntax/check.sh" \
    >"$work/compstream.out" 2>"$work/compstream.err" || rc=$?
if [ "$rc" != 1 ] || ! grep -qF "syntax error" "$work/compstream.out" ||
    ! grep -qxF "board: FAIL (the overlay does not compile)" "$work/compstream.err"; then
    echo "board-check-test: FAIL: a compile failure gave rc $rc without dtc text on stdout and the FAIL line on stderr" >&2
    fail=1
fi
rc=0
OUT="$work/mmstream-out" "$here/check.sh" --firmware "$work/twobad.bin" \
    >"$work/mmstream.out" 2>"$work/mmstream.err" || rc=$?
if [ "$rc" != 1 ] || [ -s "$work/mmstream.err" ] ||
    ! grep -qxF "FAIL: firmware panel is not 1080 wide" "$work/mmstream.out"; then
    echo "board-check-test: FAIL: a firmware mismatch gave rc $rc without the stdout-only FAIL line" >&2
    fail=1
fi
if [ "$(id -u)" != 0 ]; then
    chmod 000 "$work/unreadable.bin"
    rc=0
    OUT="$work/fwreadstream-out" "$here/check.sh" --firmware "$work/unreadable.bin" \
        >"$work/fwreadstream.out" 2>"$work/fwreadstream.err" || rc=$?
    chmod 644 "$work/unreadable.bin"
    if [ "$rc" != 1 ] || [ -s "$work/fwreadstream.out" ] ||
        ! grep -qxF "board: --firmware needs a readable file" "$work/fwreadstream.err"; then
        echo "board-check-test: FAIL: an unreadable firmware gave rc $rc without the stderr-only refusal" >&2
        fail=1
    fi
fi

# Need order beyond width/height: the refresh loop refuses 0x78
# before 0x50, and the backlight max before the default.
mk_scratch hzorder
sed -i -e 's/qcom,mdss-dsi-panel-framerate = <0x78>;/qcom,mdss-dsi-panel-framerate = <0x79>;/' \
    -e 's/qcom,mdss-dsi-panel-framerate = <0x50>;/qcom,mdss-dsi-panel-framerate = <0x51>;/' \
    "$work/hzorder-src/pa1q-overlay.dts"
rc=0
OUT="$work/hzorder-out" "$work/hzorder-src/check.sh" >"$work/hzorder.log" 2>&1 || rc=$?
hz78=$(grep -n -F "FAIL: refresh 0x78 Hz:" "$work/hzorder.log" | cut -d: -f1)
hz50=$(grep -n -F "FAIL: refresh 0x50 Hz:" "$work/hzorder.log" | cut -d: -f1)
if [ "$rc" != 1 ] || [ -z "$hz78" ] || [ -z "$hz50" ] || [ "$hz78" -ge "$hz50" ]; then
    echo "board-check-test: FAIL: the refresh FAILs are not in 0x78-before-0x50 order (rc $rc)" >&2
    fail=1
fi
mk_scratch blorder
sed -i -e 's/qcom,mdss-dsi-bl-max-level = <0xfff>;/qcom,mdss-dsi-bl-max-level = <0xffe>;/' \
    -e 's/qcom,mdss-brightness-default-level = <0x9f6>;/qcom,mdss-brightness-default-level = <0x9f7>;/' \
    "$work/blorder-src/pa1q-overlay.dts"
rc=0
OUT="$work/blorder-out" "$work/blorder-src/check.sh" >"$work/blorder.log" 2>&1 || rc=$?
blmax=$(grep -n -F "FAIL: backlight max 0xfff:" "$work/blorder.log" | cut -d: -f1)
bldef=$(grep -n -F "FAIL: backlight default 0x9f6:" "$work/blorder.log" | cut -d: -f1)
if [ "$rc" != 1 ] || [ -z "$blmax" ] || [ -z "$bldef" ] || [ "$blmax" -ge "$bldef" ]; then
    echo "board-check-test: FAIL: the backlight FAILs are not in max-before-default order (rc $rc)" >&2
    fail=1
fi

# Walker clears for the remaining timing facts: delete the fact
# from the SECOND timing block (fhd80hs) and compensate the correct
# line onto the panel parent (count preserved). Clearing the fact
# at block open refuses found 7 (1 incomplete); a walk that never
# clears lends the block the first block fact and passes it.
timing_clear2() { # NAME DELPAT COUNTPAT COUNT INS
    mk_scratch "$1"
    awk -v pat="$2" 'BEGIN { d = 0 }
        { if (index($0, pat)) { d++; if (d == 2) next } print }' \
        "$work/$1-src/pa1q-overlay.dts" >"$work/$1-src/tmp.dts"
    awk -v ins="$5" '{ print; if (!n && index($0, "qcom,mdss-dsi-panel-name")) { print "\t\t\t\t\t\t" ins; n = 1 } }' \
        "$work/$1-src/tmp.dts" >"$work/$1-src/tmp2.dts"
    mv "$work/$1-src/tmp2.dts" "$work/$1-src/pa1q-overlay.dts"
    [ "$(grep -c -F "$3" "$work/$1-src/pa1q-overlay.dts")" = "$4" ] ||
        { echo "board-check-test: FAIL: $1 fixture lost the count" >&2; exit 1; }
    scratch_refuse "$1" "FAIL: timing blocks:"
    if ! grep -qxF "FAIL: timing blocks: want 7 timing nodes each carrying width/height/rate/DSC, found 7 (1 incomplete)" "$work/$1.log"; then
        echo "board-check-test: FAIL: the $1 timing line is not exactly found 7 (1 incomplete)" >&2
        fail=1
    fi
}
timing_clear2 clearsw 'qcom,mdss-dsc-slice-width = <0x21c>;' \
    'qcom,mdss-dsc-slice-width = <0x21c>;' 7 'qcom,mdss-dsc-slice-width = <0x21c>;'
timing_clear2 clearsh 'qcom,mdss-dsc-slice-height = <0x3c>;' \
    'qcom,mdss-dsc-slice-height = <0x3c>;' 7 'qcom,mdss-dsc-slice-height = <0x3c>;'
timing_clear2 clearlm 'qcom,lm-split = <0x21c 0x21c>;' \
    'qcom,lm-split = <0x21c 0x21c>;' 7 'qcom,lm-split = <0x21c 0x21c>;'
timing_clear2 clearen 'qcom,mdss-dsc-encoders = <0x02>;' \
    'qcom,mdss-dsc-encoders = <0x02>;' 7 'qcom,mdss-dsc-encoders = <0x02>;'
timing_clear2 clearfr 'qcom,mdss-dsi-panel-framerate = <' \
    'qcom,mdss-dsi-panel-framerate = <0x50>;' 1 'qcom,mdss-dsi-panel-framerate = <0x50>;'

# Move the tvdd entry to sit right after vddio (the tvddmin shape),
# so a clear-less walk lends it the previous entry facts.
move_tvdd() { # NAME (scratch already made)
    awk -v out="$work/$1-entry.txt" 'BEGIN { inb = 0 }
        { if (!inb && index($0, "qcom,panel-supply-entry@3 {")) inb = 1
          if (inb == 1) { print > out; if ($0 ~ /\};[ \t]*$/) inb = 2 } }' \
        "$work/$1-src/pa1q-overlay.dts"
    awk -v ent="$work/$1-entry.txt" 'BEGIN { inb = 0; zero = 0; n = 0
            while ((getline l < ent) > 0) lines[++n] = l
            close(ent) }
        { if (!inb && index($0, "qcom,panel-supply-entry@3 {")) { inb = 1; next }
          if (inb == 1 && $0 ~ /\};[ \t]*$/) { inb = 2; next }
          if (inb == 1) next
          if (!zero && index($0, "qcom,panel-supply-entry@0 {")) zero = 1
          print
          if (zero == 1 && $0 ~ /\};[ \t]*$/) {
              for (i = 1; i <= n; i++) print lines[i]
              zero = 2 } }' "$work/$1-src/pa1q-overlay.dts" >"$work/$1-src/tmp.dts"
    mv "$work/$1-src/tmp.dts" "$work/$1-src/pa1q-overlay.dts"
}

# Supply name clearing: tvdd moved after vddio, its supply-name
# deleted, the correct name compensated onto the container (count
# preserved). Clearing refuses found 3 (0 mismatched); a walk that
# never clears lends tvdd the vddio name (and its 1.8 V pair fits).
mk_scratch clearsn
move_tvdd clearsn
sed -i '/qcom,supply-name = "tvdd";/d' "$work/clearsn-src/pa1q-overlay.dts"
awk '{ print; if (!n && index($0, "dsi_panel_pwr_supply {")) {
          print "\t\t\t\tqcom,supply-name = \"tvdd\";"; n = 1 } }' \
    "$work/clearsn-src/pa1q-overlay.dts" >"$work/clearsn-src/tmp.dts"
mv "$work/clearsn-src/tmp.dts" "$work/clearsn-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,supply-name = "tvdd";' "$work/clearsn-src/pa1q-overlay.dts")" = 1 ] ||
    { echo "board-check-test: FAIL: clearsn fixture lost the tvdd name count" >&2; exit 1; }
scratch_refuse clearsn "FAIL: supply entries:"
if ! grep -qxF "FAIL: supply entries: want 4 entries each carrying its own name/min/max, found 3 (0 mismatched)" "$work/clearsn.log"; then
    echo "board-check-test: FAIL: the clearsn supply line is not exactly found 3 (0 mismatched)" >&2
    fail=1
fi

# The supply gate needs a name: an unnamed fifth entry (only a
# min/max pair) is not a supply entry and must not refuse.
mk_scratch unnamed
awk 'BEGIN { inb = 0 }
    { print
      if (!inb && index($0, "qcom,panel-supply-entry@3 {")) inb = 1
      else if (inb == 1 && $0 ~ /\};[ \t]*$/) {
          print "\t\t\tqcom,panel-supply-entry@4 {"
          print "\t\t\t\tqcom,supply-min-voltage = <0x1111>;"
          print "\t\t\t\tqcom,supply-max-voltage = <0x2222>;"
          print "\t\t\t};"
          inb = 2 } }' "$work/unnamed-src/pa1q-overlay.dts" >"$work/unnamed-src/tmp.dts"
mv "$work/unnamed-src/tmp.dts" "$work/unnamed-src/pa1q-overlay.dts"
rc=0
OUT="$work/unnamed-out" "$work/unnamed-src/check.sh" >"$work/unnamed.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] ||
    ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/unnamed.log"; then
    echo "board-check-test: FAIL: an unnamed supply entry gave rc $rc (want the pass)" >&2
    fail=1
fi

# An unknown rail name mismatches: vdd renamed to vddx with the
# correct vdd name compensated onto the container (count preserved).
mk_scratch vddx
sed -i 's/qcom,supply-name = "vdd";/qcom,supply-name = "vddx";/' "$work/vddx-src/pa1q-overlay.dts"
awk '{ print; if (!n && index($0, "dsi_panel_pwr_supply {")) {
          print "\t\t\t\tqcom,supply-name = \"vdd\";"; n = 1 } }' \
    "$work/vddx-src/pa1q-overlay.dts" >"$work/vddx-src/tmp.dts"
mv "$work/vddx-src/tmp.dts" "$work/vddx-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,supply-name = "vdd";' "$work/vddx-src/pa1q-overlay.dts")" = 1 ] ||
    { echo "board-check-test: FAIL: vddx fixture lost the vdd name count" >&2; exit 1; }
scratch_refuse vddx "FAIL: supply entries:"
if ! grep -qxF "FAIL: supply entries: want 4 entries each carrying its own name/min/max, found 4 (1 mismatched)" "$work/vddx.log"; then
    echo "board-check-test: FAIL: the vddx supply line is not exactly found 4 (1 mismatched)" >&2
    fail=1
fi

# Node-name anchoring takes the LAST whitespace field: a wrapper
# dtc labelling the timings container (labels never survive a
# decompile, so the label is added after it) still counts 7.
cat >"$work/dtc-label.sh" <<EOF
#!/bin/sh
out=
prev=
for a in "\$@"; do
    if [ "\$prev" = "-o" ]; then out=\$a; fi
    prev=\$a
done
"$real_dtc" "\$@"
rc=\$?
if [ "\$rc" = 0 ]; then
    case \$out in
    *.check.dts) sed -i 's|qcom,mdss-dsi-display-timings {|timings: qcom,mdss-dsi-display-timings {|' "\$out" ;;
    esac
fi
exit \$rc
EOF
chmod +x "$work/dtc-label.sh"
rc=0
OUT="$work/label-out" DTC="$work/dtc-label.sh" "$here/check.sh" >"$work/label.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] ||
    ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/label.log"; then
    echo "board-check-test: FAIL: a labelled timings container gave rc $rc (want the pass)" >&2
    fail=1
fi

# The block-open pattern is anchored at the line end: a brace
# inside a string value in the first timing block opens nothing.
mk_scratch bracenote
awk '{ print; if (!n && index($0, "fhd120hs {")) { print "\t\t\t\t\t\tnote = \"a{b\";"; n = 1 } }' \
    "$work/bracenote-src/pa1q-overlay.dts" >"$work/bracenote-src/tmp.dts"
mv "$work/bracenote-src/tmp.dts" "$work/bracenote-src/pa1q-overlay.dts"
grep -qF 'note = "a{b";' "$work/bracenote-src/pa1q-overlay.dts" ||
    { echo "board-check-test: FAIL: bracenote fixture not built" >&2; exit 1; }
rc=0
OUT="$work/bracenote-out" "$work/bracenote-src/check.sh" >"$work/bracenote.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] ||
    ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/bracenote.log"; then
    echo "board-check-test: FAIL: a brace in a string value gave rc $rc (want the pass)" >&2
    fail=1
fi

# A claimed candidate size past the file end is skipped before any
# dd: in a fresh OUT the refusal leaves no candidate.dtb behind.
{
    printf 'junk-junk-junk'
    printf '\320\015\376\355\002bZ\000'
} >"$work/fwbound.bin"
rc=0
OUT="$work/fwbound-out" "$here/check.sh" --firmware "$work/fwbound.bin" \
    >"$work/fwbound.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/fwbound.log" ||
    [ -e "$work/fwbound-out/pa1q-candidate.dtb" ]; then
    echo "board-check-test: FAIL: an over-file-size claim gave rc $rc or left a candidate.dtb" >&2
    fail=1
fi

# A zero-claim candidate (size field 0) is skipped before any dd: no
# candidate.dtb is left behind.
{
    printf 'junk-junk-junk'
    printf '\320\015\376\355\000\000\000\000'
} >"$work/fwzero.bin"
rc=0
OUT="$work/fwzero-out" "$here/check.sh" --firmware "$work/fwzero.bin" \
    >"$work/fwzero.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/fwzero.log" ||
    [ -e "$work/fwzero-out/pa1q-candidate.dtb" ]; then
    echo "board-check-test: FAIL: a zero-size claim gave rc $rc or left a candidate.dtb" >&2
    fail=1
fi

# A claim of 50,000,001 bytes is over the 50,000,000 cap even when the
# (sparse) file is big enough to hold it: skipped before any dd.
truncate -s 50000015 "$work/fwcap.bin"
printf '\320\015\376\355\002\372\360\201' | dd of="$work/fwcap.bin" bs=1 conv=notrunc status=none
rc=0
OUT="$work/fwcap-out" "$here/check.sh" --firmware "$work/fwcap.bin" \
    >"$work/fwcap.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/fwcap.log" ||
    [ -e "$work/fwcap-out/pa1q-candidate.dtb" ]; then
    echo "board-check-test: FAIL: a 50000001-byte claim gave rc $rc or left a candidate.dtb" >&2
    fail=1
fi

# A claim that fits the cap but overruns the file end (20 bytes at
# offset 14 of a 22-byte file) is skipped before any dd.
{
    printf 'junk-junk-junk'
    printf '\320\015\376\355\000\000\000\024'
} >"$work/fwfit.bin"
rc=0
OUT="$work/fwfit-out" "$here/check.sh" --firmware "$work/fwfit.bin" \
    >"$work/fwfit.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] ||
    ! grep -qxF "FAIL: no FDT carries the PA1 panel node" "$work/fwfit.log" ||
    [ -e "$work/fwfit-out/pa1q-candidate.dtb" ]; then
    echo "board-check-test: FAIL: an over-file-end claim gave rc $rc or left a candidate.dtb" >&2
    fail=1
fi

# --- boardcheck2 pins: singleton facts belong to their anchor node,
# the timings container belongs under the panel-name node, every
# direct timings child counts, each block's framerate matches its
# node-name rate, and a pattern inside a string value never counts.

# Move one property line to another node, keeping its global count
# at 1: delete the first occurrence, reinsert after the anchor line.
move_line() { # NAME PATTERN ANCHOR REFUSAL
    mk_scratch "$1"
    awk -v pat="$2" 'BEGIN { d = 0 }
        { if (!d && index($0, pat)) { d = 1; next } print }' \
        "$work/$1-src/pa1q-overlay.dts" >"$work/$1-src/tmp.dts"
    awk -v pat="$2" -v anch="$3" '{ print; if (!n && index($0, anch)) { print pat; n = 1 } }' \
        "$work/$1-src/tmp.dts" >"$work/$1-src/tmp2.dts"
    mv "$work/$1-src/tmp2.dts" "$work/$1-src/pa1q-overlay.dts"
    [ "$(grep -c -F -- "$2" "$work/$1-src/pa1q-overlay.dts")" = 1 ] ||
        { echo "board-check-test: FAIL: $1 fixture lost the count" >&2; exit 1; }
    scratch_refuse "$1" "$4"
}

# D1 panel: each singleton moved off the panel-name node (type and
# reset onto the touch node, bl-max and bl-default into a timing
# child) keeps its count but must refuse on the panel node.
move_line paneltype 'qcom,mdss-dsi-panel-type = "dsi_cmd_mode";' \
    'touchscreen@0 {' "FAIL: panel node:"
move_line panelreset 'qcom,platform-reset-gpio = <0x07 0x62 0x00>;' \
    'touchscreen@0 {' "FAIL: panel node:"
move_line panelblmax 'qcom,mdss-dsi-bl-max-level = <0xfff>;' \
    'fhd120hs {' "FAIL: panel node:"
move_line panelbldef 'qcom,mdss-brightness-default-level = <0x9f6>;' \
    'fhd120hs {' "FAIL: panel node:"

# D1 touch: each singleton moved onto the panel node (count kept)
# must refuse on the stm_spi node.
move_line touchio 'trusted-touch-io-bases = <0xa90000>;' \
    'qcom,mdss-dsi-panel-name' "FAIL: touch node:"
move_line touchcs 'gpio_spi_cs = <0x07 0x33 0x00>;' \
    'qcom,mdss-dsi-panel-name' "FAIL: touch node:"
move_line touchirq 'gpio_irq = <0x07 0xa2 0x2001>;' \
    'qcom,mdss-dsi-panel-name' "FAIL: touch node:"
move_line touchmaxc 'max_coords = <0x1000 0x1000>;' \
    'qcom,mdss-dsi-panel-name' "FAIL: touch node:"
move_line touchspi 'spi-max-frequency = <0x989680>;' \
    'qcom,mdss-dsi-panel-name' "FAIL: touch node:"

# D2a: the whole timings container moved under the touchscreen
# node. Counts and per-block facts survive; only the parent refuses.
mk_scratch timingsparent
awk -v out="$work/timingsparent-block.txt" 'BEGIN { inb = 0; dep = 0 }
    { if (!inb && index($0, "qcom,mdss-dsi-display-timings {")) { inb = 1; dep = 1; print > out; next }
      if (inb == 1) { print > out
          if ($0 ~ /\{[ \t]*$/) dep++
          else if ($0 ~ /\};[ \t]*$/) dep--
          if (dep == 0) inb = 2 } }' "$work/timingsparent-src/pa1q-overlay.dts"
awk 'BEGIN { inb = 0; dep = 0 }
    { if (!inb && index($0, "qcom,mdss-dsi-display-timings {")) { inb = 1; dep = 1; next }
      if (inb == 1) {
          if ($0 ~ /\{[ \t]*$/) dep++
          else if ($0 ~ /\};[ \t]*$/) dep--
          if (dep == 0) inb = 2
          next }
      print }' "$work/timingsparent-src/pa1q-overlay.dts" >"$work/timingsparent-src/tmp.dts"
awk -v blk="$work/timingsparent-block.txt" 'BEGIN { n = 0
        while ((getline l < blk) > 0) lines[++n] = l
        close(blk) }
    { print; if (!d && index($0, "status = \"ok\";")) {
          for (i = 1; i <= n; i++) print lines[i]
          d = 1 } }' "$work/timingsparent-src/tmp.dts" >"$work/timingsparent-src/tmp2.dts"
mv "$work/timingsparent-src/tmp2.dts" "$work/timingsparent-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,mdss-dsi-panel-width = <0x438>;' "$work/timingsparent-src/pa1q-overlay.dts")" = 7 ] ||
    { echo "board-check-test: FAIL: timingsparent fixture lost the width count" >&2; exit 1; }
scratch_refuse timingsparent "FAIL: timings parent:"
if grep -qF "FAIL: timing blocks:" "$work/timingsparent.log"; then
    echo "board-check-test: FAIL: the timingsparent fixture also tripped timing blocks (parent not isolated)" >&2
    fail=1
fi

# D2b: swapping the 0x78/0x50 framerate values keeps both counts;
# only the per-block name/rate match refuses (2 incomplete).
mk_scratch rateswap
sed -i \
    -e 's/qcom,mdss-dsi-panel-framerate = <0x78>;/qcom,mdss-dsi-panel-framerate = <0xaaaa>;/' \
    -e 's/qcom,mdss-dsi-panel-framerate = <0x50>;/qcom,mdss-dsi-panel-framerate = <0x78>;/' \
    -e 's/qcom,mdss-dsi-panel-framerate = <0xaaaa>;/qcom,mdss-dsi-panel-framerate = <0x50>;/' \
    "$work/rateswap-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,mdss-dsi-panel-framerate = <0x78>;' "$work/rateswap-src/pa1q-overlay.dts")" = 1 ] &&
[ "$(grep -c -F 'qcom,mdss-dsi-panel-framerate = <0x50>;' "$work/rateswap-src/pa1q-overlay.dts")" = 1 ] ||
    { echo "board-check-test: FAIL: rateswap fixture lost a framerate count" >&2; exit 1; }
scratch_refuse rateswap "FAIL: timing blocks:"
if ! grep -qxF "FAIL: timing blocks: want 7 timing nodes each carrying width/height/rate/DSC, found 7 (2 incomplete)" "$work/rateswap.log"; then
    echo "board-check-test: FAIL: the rateswap timing line is not exactly found 7 (2 incomplete)" >&2
    fail=1
fi

# D2c: a widthless eighth child of the timings container counts as
# a block (found 8), never invisible.
mk_scratch widthless
awk 'BEGIN { inb = 0 }
    { print
      if (!inb && index($0, "fhd10hs {")) inb = 1
      else if (inb == 1 && $0 ~ /\};[ \t]*$/) {
          print "\t\t\t\t\tspare {"
          print "\t\t\t\t\t\tqcom,default-topology-index = <0x00>;"
          print "\t\t\t\t\t};"
          inb = 2 } }' "$work/widthless-src/pa1q-overlay.dts" >"$work/widthless-src/tmp.dts"
mv "$work/widthless-src/tmp.dts" "$work/widthless-src/pa1q-overlay.dts"
grep -qF 'spare {' "$work/widthless-src/pa1q-overlay.dts" ||
    { echo "board-check-test: FAIL: widthless fixture not built" >&2; exit 1; }
scratch_refuse widthless "FAIL: timing blocks:"
if ! grep -qxF "FAIL: timing blocks: want 7 timing nodes each carrying width/height/rate/DSC, found 8 (1 incomplete)" "$work/widthless.log"; then
    echo "board-check-test: FAIL: the widthless timing line is not exactly found 8 (1 incomplete)" >&2
    fail=1
fi

# D3 need(): the first timing width corrupted, the correct pattern
# supplied only inside a string value in the same block. The width
# need must refuse by name (and the walker too).
mk_scratch widthnote
awk 'BEGIN { d = 0 } { if (!d && index($0, "qcom,mdss-dsi-panel-width = <0x438>;")) { sub(/<0x438>/, "<0x439>"); d = 1 } print }' \
    "$work/widthnote-src/pa1q-overlay.dts" >"$work/widthnote-src/tmp.dts"
awk '{ print; if (!d && index($0, "qcom,mdss-dsi-panel-framerate = <0x78>;")) { print "\t\t\t\t\t\tnote = \"qcom,mdss-dsi-panel-width = <0x438>;\";"; d = 1 } }' \
    "$work/widthnote-src/tmp.dts" >"$work/widthnote-src/tmp2.dts"
mv "$work/widthnote-src/tmp2.dts" "$work/widthnote-src/pa1q-overlay.dts"
grep -qF 'note = "qcom,mdss-dsi-panel-width = <0x438>;"' "$work/widthnote-src/pa1q-overlay.dts" ||
    { echo "board-check-test: FAIL: widthnote fixture not built" >&2; exit 1; }
scratch_refuse widthnote "FAIL: panel width 1080:"

# D3 walker only: the second block's width deleted, the correct
# width compensated onto the panel parent (need count kept), and
# the pattern supplied inside a string in that block. Only the
# walker refuses, exactly found 7 (1 incomplete).
mk_scratch notewidth
awk 'BEGIN { d = 0 }
    { if (index($0, "qcom,mdss-dsi-panel-width = <0x438>;")) { d++; if (d == 2) next } print }' \
    "$work/notewidth-src/pa1q-overlay.dts" >"$work/notewidth-src/tmp.dts"
awk '{ print; if (!n && index($0, "qcom,mdss-dsi-panel-name")) {
          print "\t\t\t\t\t\tqcom,mdss-dsi-panel-width = <0x438>;"; n = 1 } }' \
    "$work/notewidth-src/tmp.dts" >"$work/notewidth-src/tmp2.dts"
awk '{ print; if (!d && index($0, "qcom,mdss-dsi-panel-framerate = <0x50>;")) { print "\t\t\t\t\t\tnote = \"qcom,mdss-dsi-panel-width = <0x438>;\";"; d = 1 } }' \
    "$work/notewidth-src/tmp2.dts" >"$work/notewidth-src/tmp3.dts"
mv "$work/notewidth-src/tmp3.dts" "$work/notewidth-src/pa1q-overlay.dts"
[ "$(grep -c -F 'qcom,mdss-dsi-panel-width = <0x438>;' "$work/notewidth-src/pa1q-overlay.dts")" = 8 ] ||
    { echo "board-check-test: FAIL: notewidth fixture lost the width count" >&2; exit 1; }
scratch_refuse notewidth "FAIL: timing blocks:"
if ! grep -qxF "FAIL: timing blocks: want 7 timing nodes each carrying width/height/rate/DSC, found 7 (1 incomplete)" "$work/notewidth.log" ||
    grep -qF "FAIL: panel width 1080:" "$work/notewidth.log"; then
    echo "board-check-test: FAIL: the notewidth timing line is not exactly found 7 (1 incomplete) alone" >&2
    fail=1
fi

# Round-3 robustness: brace/quote bait inside string values in a
# timing block changes nothing (dtc emits them escaped on the
# property line, never as structure), and a CRLF or
# no-trailing-newline decompile still parses (trailing \r trimmed
# in both parsers; awk reads an unterminated final record).
mk_scratch bracenote
awk '{ print; if (!n && index($0, "qcom,mdss-dsi-panel-framerate = <0x78>;")) {
          print "\t\t\t\t\t\tx-note = \"{ }; not a node\";";
          print "\t\t\t\t\t\tx-note2 = \"};\";";
          print "\t\t\t\t\t\tx-note3 = \"qcom,mdss-dsi-panel-width = <0x438>;\";"; n = 1 } }' \
    "$work/bracenote-src/pa1q-overlay.dts" >"$work/bracenote-src/tmp.dts"
mv "$work/bracenote-src/tmp.dts" "$work/bracenote-src/pa1q-overlay.dts"
rc=0
OUT="$work/bracenote-out" "$work/bracenote-src/check.sh" >"$work/bracenote.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] ||
    ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/bracenote.log"; then
    echo "board-check-test: FAIL: brace bait in strings gave rc $rc" >&2
    cat "$work/bracenote.log" >&2
    fail=1
fi
for _mode in crlf nonl; do
    cat >"$work/dtc-$_mode.sh" <<EOF
#!/bin/sh
"$real_dtc" "\$@"
_rc=\$?
_prev=; _out=; _omode=
for _a in "\$@"; do
    case \$_prev in -o) _out=\$_a ;; -O) _omode=\$_a ;; esac
    _prev=\$_a
done
if [ \$_rc -eq 0 ] && [ "\$_omode" = dts ] && [ -n "\$_out" ]; then
    case $_mode in
    crlf)
        awk '{ printf "%s\\r\\n", \$0 }' "\$_out" >"\$_out.x" && mv "\$_out.x" "\$_out" ;;
    nonl)
        _c=\$(cat "\$_out"); printf %s "\$_c" >"\$_out" ;;
    esac
fi
exit \$_rc
EOF
    chmod +x "$work/dtc-$_mode.sh"
    rc=0
    OUT="$work/$_mode-out" DTC="$work/dtc-$_mode.sh" "$here/check.sh" \
        >"$work/$_mode.log" 2>&1 || rc=$?
    if [ "$rc" != 0 ] ||
        ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/$_mode.log"; then
        echo "board-check-test: FAIL: a $_mode decompile gave rc $rc" >&2
        cat "$work/$_mode.log" >&2
        fail=1
    fi
done

# Locale lattice: check.sh pins LC_ALL=C itself, so the overlay verdict
# and its exact pass line are identical under a UTF-8 locale, en_US, and
# POSIX (tr_TR added only when the host has it built). A locale-folded
# range in an awk/grep pattern would otherwise change a count, not the
# exit code alone.
_locales='C.utf8 en_US.utf8 POSIX'
if locale -a 2>/dev/null | grep -qi '^tr[_TR]'; then
    _locales="$_locales tr_TR.utf8"
fi
for _loc in $_locales; do
    rc=0
    LC_ALL=$_loc OUT="$work/locale-out" "$here/check.sh" >"$work/locale.log" 2>&1 || rc=$?
    if [ "$rc" != 0 ] ||
        ! grep -qxF "board: pass (panel 1080x2340, 7 modes, DSC 540/60, touch SE4, 4 rails)" "$work/locale.log"; then
        echo "board-check-test: FAIL: $_loc overlay check gave rc $rc" >&2
        cat "$work/locale.log" >&2
        fail=1
    fi
done

[ "$fail" -eq 0 ] || exit 1
echo "board-check-test: pass"
