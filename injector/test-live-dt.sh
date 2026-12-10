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

# Variants pinning one checker rule each (built from the good tree).
variant() { # NAME, sed script
    sed "$2" "$work/tree.dts" >"$work/$1.dts"
    "$dtc" -I dts -O dtb -o "$work/$1.dtb" "$work/$1.dts" 2>/dev/null
}
# Parent /soc carries 2/1 cells; the node and root keep 1/1, so only the
# parent-first width reads this 2/1-encoded reg correctly.
variant wide2 's/    soc {/    soc {\n        #address-cells = <2>;\n        #size-cells = <1>;/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x17100000 0x10000 0x0 0x17180000 0x200000>/'
# One zero component in one window must refuse (not only both-zero windows).
variant zerosize 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x0 0x17180000 0x200000>/'
variant zerosecond 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x10000 0x0 0x0>/'
# Fewer than the two windows the handoff reads, and a ragged trailing cell.
variant onewindow 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x10000>/'
variant fivecell 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x10000 0x17180000 0x200000 0x1>/'
# Redistributor window before the distributor window.
variant swappedreg 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17180000 0x200000 0x17100000 0x10000>/'
# First timebase cell zero, second nonzero: the handoff reads cell 0 only.
variant tbsecond 's/timebase-frequency = <0x124f800>/timebase-frequency = <0x0 0x124f800>/'
# Stride shapes: one usable cell passes; zero and three-cell values refuse.
variant stride1 's/redistributor-stride = <0x00 0x40000>/redistributor-stride = <0x40000>/'
variant stride00 's/redistributor-stride = <0x00 0x40000>/redistributor-stride = <0x00 0x00>/'
variant stride3 's/redistributor-stride = <0x00 0x40000>/redistributor-stride = <0x0 0x40000 0x1>/'
# The hvc conduit is usable too.
variant hvc 's/method = "smc"/method = "hvc"/'
# No /cpus timebase: the armv8-timer clock-frequency carries it.
variant timeronly 's/        timebase-frequency = <0x124f800>;//
s/    soc {/    soc {\n        timer {\n            compatible = "arm,armv8-timer";\n            clock-frequency = <0x124f800>;\n        };/' 
# An all-zero memory reg is the bootloader placeholder note, not a failure.
variant zeromem 's/reg = <0x80000000 0x80000000>/reg = <0x0 0x0>/'
# A compatible outside the binding's exact list is not a PSCI source.
variant psci99 's/compatible = "arm,psci-1.0"/compatible = "arm,psci-9.9"/'
# A zero /cpus timebase falls through to a valid timer clock-frequency.
variant tbzerotimer 's/timebase-frequency = <0x124f800>/timebase-frequency = <0x0>/
s/    soc {/    soc {\n        timer {\n            compatible = "arm,armv8-timer";\n            clock-frequency = <0x124f800>;\n        };/'
# A zero timer clock-frequency is never read when /cpus carries the value.
variant timerzero 's/    soc {/    soc {\n        timer {\n            compatible = "arm,armv8-timer";\n            clock-frequency = <0x0>;\n        };/'
# Explicit parent #address-cells = <0> over a 2/1-encoded reg: absent would
# default to 2, explicit zero must refuse like the handoff's no-pair.
variant aczero 's/    soc {/    soc {\n        #address-cells = <0>;\n        #size-cells = <1>;/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x17100000 0x10000 0x0 0x17180000 0x200000>/'
# A size-0 memory window yields no usable range: placeholder, not a pass.
variant memsize0 's/reg = <0x80000000 0x80000000>/reg = <0x80000000 0x0>/'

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
# The empty watchdog node in the good tree is present by name alone.
grep -qF "live-dt: pass: qcom,gh-watchdog present" "$work/good.log" ||
    { echo "live-dt-test: FAIL: the empty watchdog node was not seen" >&2; fail=1; }

accepted() { # NAME
    if ! OUT="$work" "$here/check-live-dt.sh" "$work/$1.dtb" >"$work/$1.log" 2>&1; then
        echo "live-dt-test: FAIL: the $1 tree was refused" >&2
        sed -n '1,20p' "$work/$1.log" >&2
        fail=1
    fi
}
refused() { # NAME, refusal text
    if OUT="$work" "$here/check-live-dt.sh" "$work/$1.dtb" >"$work/$1.log" 2>&1; then
        echo "live-dt-test: FAIL: the $1 tree was accepted" >&2
        fail=1
    fi
    grep -qF "$2" "$work/$1.log" ||
        { echo "live-dt-test: FAIL: the $1 tree was not refused on: $2" >&2; fail=1; }
}
accepted wide2
refused zerosize "has no usable address/size windows"
refused zerosecond "has no usable address/size windows"
refused onewindow "has no usable address/size windows"
refused fivecell "has no usable address/size windows"
refused swappedreg "windows are not distributor-then-redistributor"
refused tbsecond "is zero"
accepted stride1
refused stride00 "redistributor-stride"
refused stride3 "is not a usable value"
accepted hvc
accepted timeronly
accepted zeromem
grep -qF "is a placeholder" "$work/zeromem.log" ||
    { echo "live-dt-test: FAIL: the all-zero memory placeholder was not noted" >&2; fail=1; }
refused psci99 "no usable PSCI method"
accepted tbzerotimer
grep -qF "another source carries it" "$work/tbzerotimer.log" ||
    { echo "live-dt-test: FAIL: the zero /cpus timebase was not noted as carried by the timer" >&2; fail=1; }
accepted timerzero
refused aczero "has no usable address/size windows"
accepted memsize0
grep -qF "is a placeholder" "$work/memsize0.log" ||
    { echo "live-dt-test: FAIL: a size-0 memory window was not noted as a placeholder" >&2; fail=1; }
# Argument count is exact: an explicit empty path is an error (2), not the
# no-tree skip, and a second argument is never silently ignored.
rc=0; OUT="$work" "$here/check-live-dt.sh" "" >"$work/argcempty.log" 2>&1 || rc=$?
if [ "$rc" != 2 ]; then
    echo "live-dt-test: FAIL: an empty tree argument gave rc $rc, not 2" >&2; fail=1
fi
rc=0; OUT="$work" "$here/check-live-dt.sh" "$work/good.dtb" "$work/good.dtb" >"$work/argc2.log" 2>&1 || rc=$?
if [ "$rc" != 2 ]; then
    echo "live-dt-test: FAIL: two tree arguments gave rc $rc, not 2" >&2; fail=1
fi
[ "$fail" = 0 ] || { echo "live-dt-test: FAIL" >&2; exit 1; }
rm -rf "$work"
echo "live-dt-test: pass"
