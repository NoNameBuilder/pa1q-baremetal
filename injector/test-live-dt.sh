#!/bin/sh
# Host test of injector/check-live-dt.sh: a tree shaped like the phone passes,
# and the two-cell stride written the wrong way is refused. Skips without dtc
# (DTC overrides the name).
#
#   ./test-live-dt.sh
#
# OUT names the build directory (default out/).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
dtc=${DTC:-dtc}
command -v "$dtc" >/dev/null 2>&1 ||
    { echo "live-dt-test: skipped (no $dtc)"; exit 0; }
work=$out/live-dt-test
rm -rf "$work"
mkdir -p "$work"

cat >"$work/tree.dts" <<'EOF'
/dts-v1/;
/ {
    model = "Test | SoC";
    #address-cells = <1>;
    #size-cells = <1>;
    memory@80000000 {
        device_type = "memory";
        reg = <0x80000000 0x80000000>;
    };
    cpus {
        timebase-frequency = <0x124f800>;
    };
    soc {
        interrupt-controller@17100000 {
            compatible = "arm,gic-v3";
            #address-cells = <1>;
            #size-cells = <1>;
            reg = <0x17100000 0x10000 0x17180000 0x200000>;
            redistributor-stride = <0x00 0x40000>;
        };
        psci {
            compatible = "arm,psci-1.0";
            method = "smc";
        };
        qcom,gh-watchdog {
        };
    };
};
EOF
"$dtc" -I dts -O dtb -o "$work/good.dtb" "$work/tree.dts" 2>/dev/null

sed 's/redistributor-stride = <0x00 0x40000>/redistributor-stride = <0x40000 0x00>/' \
    "$work/tree.dts" >"$work/bad.dts"
"$dtc" -I dts -O dtb -o "$work/bad.dtb" "$work/bad.dts" 2>/dev/null

# An all-zero GIC reg has the right cell count and no usable window.
sed 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x0 0x0 0x0>/' \
    "$work/tree.dts" >"$work/zerogic.dts"
"$dtc" -I dts -O dtb -o "$work/zerogic.dtb" "$work/zerogic.dts" 2>/dev/null

# A zero timebase is present but divides by zero in the module.
sed 's/timebase-frequency = <0x124f800>/timebase-frequency = <0x0>/' \
    "$work/tree.dts" >"$work/zerotb.dts"
"$dtc" -I dts -O dtb -o "$work/zerotb.dtb" "$work/zerotb.dts" 2>/dev/null

fail=0
if ! OUT="$work" "$here/check-live-dt.sh" "$work/good.dtb" >"$work/good.log" 2>&1; then
    echo "live-dt-test: FAIL: a good tree was refused" >&2
    sed -n '1,20p' "$work/good.log" >&2
    fail=1
fi
if OUT="$work" "$here/check-live-dt.sh" "$work/bad.dtb" >"$work/bad.log" 2>&1; then
    echo "live-dt-test: FAIL: a reversed stride was accepted" >&2
    fail=1
fi
# Refused for the stride, not for some incidental earlier check: the tree is
# otherwise the good one, so the refusal must name the stride value.
grep -qF "redistributor-stride <0x40000 0x00> is not a usable value" "$work/bad.log" ||
    { echo "live-dt-test: FAIL: the bad tree was not refused on its stride" >&2; fail=1; }
grep -qF "redistributor-stride <0x00 0x40000> (two cells)" "$work/good.log" ||
    { echo "live-dt-test: FAIL: the good tree's stride was not accepted as two cells" >&2; fail=1; }
# The table separator can appear inside a string value: the printed model
# must be the whole value, not the part before the pipe.
grep -qF 'root model "Test | SoC"' "$work/good.log" ||
    { echo "live-dt-test: FAIL: a pipe in the model string truncated it" >&2; fail=1; }
if OUT="$work" "$here/check-live-dt.sh" "$work/zerogic.dtb" >"$work/zerogic.log" 2>&1; then
    echo "live-dt-test: FAIL: an all-zero GIC reg was accepted" >&2
    fail=1
fi
grep -qF "has no usable address/size windows" "$work/zerogic.log" ||
    { echo "live-dt-test: FAIL: the zero-GIC tree was not refused on its reg" >&2; fail=1; }
if OUT="$work" "$here/check-live-dt.sh" "$work/zerotb.dtb" >"$work/zerotb.log" 2>&1; then
    echo "live-dt-test: FAIL: a zero timebase-frequency was accepted" >&2
    fail=1
fi
grep -qF "timebase-frequency <0x00> is zero" "$work/zerotb.log" ||
    { echo "live-dt-test: FAIL: the zero-timebase tree was not refused on its value" >&2; fail=1; }
[ "$fail" = 0 ] || { echo "live-dt-test: FAIL" >&2; exit 1; }
rm -rf "$work"
echo "live-dt-test: pass"
