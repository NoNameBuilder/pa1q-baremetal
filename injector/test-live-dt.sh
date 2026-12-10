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
    # A sed script that stopped matching must fail here, not silently
    # re-test the good tree under a variant name.
    if cmp -s "$work/$1.dts" "$work/tree.dts"; then
        echo "live-dt-test: FAIL: variant $1 did not change the tree" >&2
        exit 1
    fi
    "$dtc" -I dts -O dtb -o "$work/$1.dtb" "$work/$1.dts" 2>/dev/null ||
        { echo "live-dt-test: FAIL: variant $1 does not compile" >&2; exit 1; }
    [ -s "$work/$1.dtb" ] ||
        { echo "live-dt-test: FAIL: variant $1 produced no dtb" >&2; exit 1; }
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
# Detection spellings the bindings allow: substring matches inside a
# compatible list, every fixed PSCI spelling, and probe sources.
variant giclist 's/compatible = "arm,gic-v3"/compatible = "qcom,x", "arm,gic-v3"/'
variant pscilist 's/compatible = "arm,psci-1.0"/compatible = "qcom,x", "arm,psci-1.0"/'
variant barepsci 's/compatible = "arm,psci-1.0"/compatible = "arm,psci"/'
variant psci02 's/compatible = "arm,psci-1.0"/compatible = "arm,psci-0.2"/'
# /psci by path alone: the soc psci node (a compatible source) is gone,
# so only the path clause can find this one.
variant rootpsci '/^        psci {$/,/^        };$/d
s/    soc {/    psci {\n        method = "smc";\n    };\n    soc {/'
# A non-binding method spelling the handoff still reads as SMC.
variant psciweird 's/method = "smc"/method = "sio"/'
variant pscishort 's/method = "smc"/method = "s"/'
# Watchdog by compatible, by list entry, and by @unit name alone.
variant wdtcompat 's/qcom,gh-watchdog {/watchdog@0 {\n            compatible = "qcom,gh-watchdog";/'
variant wdtlist 's/qcom,gh-watchdog {/watchdog@0 {\n            compatible = "qcom,x", "qcom,gh-watchdog";/'
variant wdtat 's/qcom,gh-watchdog {/qcom,gh-watchdog@0 {/'
variant wdtabsent 's/qcom,gh-watchdog {/other-watchdog {/'
# Timer reached through a compatible list.
variant timlist 's/        timebase-frequency = <0x124f800>;//
s/    soc {/    soc {\n        timer {\n            compatible = "qcom,x", "arm,armv8-timer";\n            clock-frequency = <0x124f800>;\n        };/' 
# device_type must be the exact memory string, and must exist.
variant memtypex 's/device_type = "memory"/device_type = "memoryx"/'
variant memnotype '/device_type = "memory";/d'
# GIC cell-width sources: node, then root, then the 2/1 defaults. The
# absent-all reg is 2/1-encoded, so a width of 1 anywhere refuses it.
variant gicnode2 's/^            #address-cells = <1>;/            #address-cells = <2>;/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x17100000 0x10000 0x0 0x17180000 0x200000>/'
variant gicroot2 '/^            #address-cells/d
/^            #size-cells/d
s/^    #address-cells = <1>;/    #address-cells = <2>;/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x17100000 0x10000 0x0 0x17180000 0x200000>/'
variant gicroot12 '/^            #address-cells/d
/^            #size-cells/d
s/^    #size-cells = <1>;/    #size-cells = <2>;/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x0 0x10000 0x17180000 0x0 0x200000>/'
variant gicabsent '/^            #address-cells/d
/^            #size-cells/d
/^    #address-cells/d
/^    #size-cells/d
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x17100000 0x10000 0x0 0x17180000 0x200000>/'
# An explicit parent #size-cells = <0> wins over the node's <1>.
variant gicsc0 's/    soc {/    soc {\n        #size-cells = <0>;/'
variant gicnoreg '/reg = <0x17100000/d'
# Window 1 address zero with a nonzero size (not only both-zero).
variant giczeroaddr1 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x10000 0x17180000 0x200000>/'
# Adjacent windows (second starts exactly where the first ends) pass;
# start inside the first window refuses. The adjacent case also pins
# the overlap size to window 1's, not window 2's.
variant gicadjacent 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x80000 0x17180000 0x200000>/'
variant gicfwdovl 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x100000 0x17108000 0x200000>/'
# High cells swapped in a 2/1 encoding: only the x2^32 compose refuses.
variant gichiswap 's/    soc {/    soc {\n        #address-cells = <2>;\n        #size-cells = <1>;/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x0 0x10000 0x0 0x17180000 0x200000>/'
# Only the first #cells cell is read, from either side.
variant gicacfirst 's/^            #address-cells = <1>;/            #address-cells = <1 9>;/' 
variant gicacfirst2 's/^            #address-cells = <1>;/            #address-cells = <2 1>;/' 
# A zero third window is never read by the handoff.
variant gicthirdzero 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x10000 0x17180000 0x200000 0x0 0x0>/'
variant nogic 's/compatible = "arm,gic-v3"/compatible = "arm,gic-v2"/'
variant stridegone '/redistributor-stride/d'
variant stridehi 's/redistributor-stride = <0x00 0x40000>/redistributor-stride = <0x1 0x40000>/'
# Memory width sources. The 2/1 reg below has a zero low address cell:
# decoded at the wrong width its only full window has size 0, so the
# placeholder note (not a pass line) exposes a wrong-width decode.
variant memnoreg '/reg = <0x80000000 0x80000000>/d'
variant memparent 's/^    #address-cells = <1>;/    #address-cells = <2>;/
s/        device_type = "memory";/        device_type = "memory";\n        #address-cells = <1>;\n        #size-cells = <1>;/
s/reg = <0x80000000 0x80000000>/reg = <0x80000000 0x0 0x80000000>/'
variant memrootac '/^    memory@80000000 {$/,/^    };$/d
s/^    #address-cells = <1>;/    #address-cells = <2>;/
s/    soc {/    soc {\n        memory@80000000 {\n            device_type = "memory";\n            reg = <0x80000000 0x0 0x80000000>;\n        };/' 
variant memrootsc '/^    memory@80000000 {$/,/^    };$/d
s/^    #size-cells = <1>;/    #size-cells = <2>;/
s/    soc {/    soc {\n        memory@80000000 {\n            device_type = "memory";\n            reg = <0x80000000 0x0 0x80000000>;\n        };/' 
variant memabsent '/^    #address-cells/d
/^    #size-cells/d
s/reg = <0x80000000 0x80000000>/reg = <0x80000000 0x0 0x80000000>/'
# An explicit root #address-cells = <0> leaves no usable memory width.
variant memac0 's/^    #address-cells = <1>;/    #address-cells = <0>;/' 
# A usable second window carries a size-0 first window.
variant memsecond 's/reg = <0x80000000 0x80000000>/reg = <0x80000000 0x0 0x90000000 0x10000000>/'
# Model sources: absent, soc-only, and the empty byte form.
variant nomodel '/model = "Test | SoC";/d'
variant socmodel '/model = "Test | SoC";/d
s/    soc {/    soc {\n        model = "SocModel";/'
variant emptymodel 's/model = "Test | SoC"/model = ""/' 
# Timebase sources: a nonzero second cell cannot save a zero first,
# a soc-local timebase is not a source, and /cpus wins the refusal
# message when every source is zero.
variant timersec 's/        timebase-frequency = <0x124f800>;//
s/    soc {/    soc {\n        timer {\n            compatible = "arm,armv8-timer";\n            clock-frequency = <0x0 0x124f800>;\n        };/' 
variant soctb 's/        timebase-frequency = <0x124f800>;//
s/    soc {/    soc {\n        timebase-frequency = <0x124f800>;/' 
variant bothtbzero 's/timebase-frequency = <0x124f800>/timebase-frequency = <0x0>/
s/    soc {/    soc {\n        timer {\n            compatible = "arm,armv8-timer";\n            clock-frequency = <0x0>;\n        };/' 
# Two timers: only the first (zero) is read, the second cannot save it.
variant twotimers 's/        timebase-frequency = <0x124f800>;//
s/    soc {/    soc {\n        timer@1 {\n            compatible = "arm,armv8-timer";\n            clock-frequency = <0x0>;\n        };\n        timer@2 {\n            compatible = "arm,armv8-timer";\n            clock-frequency = <0x124f800>;\n        };/'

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
    # Exit 0 alone is blind to a pass downgraded to a note: the final
    # line must be the pass verdict (per-fixture greps below pin the
    # specific pass lines a width or source mistake would lose).
    grep -qxF "live-dt: pass" "$work/$1.log" ||
        { echo "live-dt-test: FAIL: the $1 tree did not end in the pass verdict" >&2; fail=1; }
}
refused() { # NAME, refusal text
    if OUT="$work" "$here/check-live-dt.sh" "$work/$1.dtb" >"$work/$1.log" 2>&1; then
        echo "live-dt-test: FAIL: the $1 tree was accepted" >&2
        fail=1
    fi
    grep -qF "$2" "$work/$1.log" ||
        { echo "live-dt-test: FAIL: the $1 tree was not refused on: $2" >&2; fail=1; }
    grep -qxF "live-dt: FAIL" "$work/$1.log" ||
        { echo "live-dt-test: FAIL: the $1 tree did not end in the FAIL verdict" >&2; fail=1; }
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
# Detection spellings (see the variant definitions): each accepted
# spelling must be seen by its own clause, so the pass line is grepped,
# not just the exit code. The final verdict lines are exact too.
grep -qxF "live-dt: pass" "$work/good.log" ||
    { echo "live-dt-test: FAIL: the good tree did not end in the pass verdict" >&2; fail=1; }
grep -qxF "live-dt: FAIL" "$work/bad.log" ||
    { echo "live-dt-test: FAIL: the bad tree did not end in the FAIL verdict" >&2; fail=1; }
accepted giclist
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/giclist.log" ||
    { echo "live-dt-test: FAIL: a list GIC compatible was not seen" >&2; fail=1; }
accepted pscilist
accepted barepsci
accepted psci02
accepted rootpsci
grep -qF 'pass: /psci method "smc"' "$work/rootpsci.log" ||
    { echo "live-dt-test: FAIL: a root /psci method was not seen" >&2; fail=1; }
accepted psciweird
grep -qF 'method "sio"' "$work/psciweird.log" ||
    { echo "live-dt-test: FAIL: a non-binding PSCI method was not read as usable" >&2; fail=1; }
refused pscishort "no usable PSCI method"
accepted wdtcompat
grep -qF "live-dt: pass: qcom,gh-watchdog present" "$work/wdtcompat.log" ||
    { echo "live-dt-test: FAIL: a compatible-only watchdog was not seen" >&2; fail=1; }
accepted wdtlist
grep -qF "live-dt: pass: qcom,gh-watchdog present" "$work/wdtlist.log" ||
    { echo "live-dt-test: FAIL: a list-compatible watchdog was not seen" >&2; fail=1; }
accepted wdtat
grep -qF "live-dt: pass: qcom,gh-watchdog present" "$work/wdtat.log" ||
    { echo "live-dt-test: FAIL: a qcom,gh-watchdog@0 node was not seen" >&2; fail=1; }
accepted wdtabsent
grep -qF "live-dt: note: no qcom,gh-watchdog; --wdt 1 will skip the SMC" "$work/wdtabsent.log" ||
    { echo "live-dt-test: FAIL: a missing watchdog was not noted" >&2; fail=1; }
accepted timlist
grep -qF "clock-frequency" "$work/timlist.log" ||
    { echo "live-dt-test: FAIL: a list-compatible timer was not seen" >&2; fail=1; }
refused memtypex "no memory node"
refused memnotype "no memory node"
# GIC width sources and window rules.
accepted gicnode2
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/gicnode2.log" ||
    { echo "live-dt-test: FAIL: the node-width GIC reg was not passed" >&2; fail=1; }
accepted gicroot2
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/gicroot2.log" ||
    { echo "live-dt-test: FAIL: the root-width GIC reg was not passed" >&2; fail=1; }
accepted gicroot12
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/gicroot12.log" ||
    { echo "live-dt-test: FAIL: the root-size-width GIC reg was not passed" >&2; fail=1; }
accepted gicabsent
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/gicabsent.log" ||
    { echo "live-dt-test: FAIL: the default-width GIC reg was not passed" >&2; fail=1; }
refused gicsc0 "has no usable address/size windows"
refused gicnoreg "has no reg"
refused giczeroaddr1 "has no usable address/size windows"
accepted gicadjacent
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/gicadjacent.log" ||
    { echo "live-dt-test: FAIL: adjacent GIC windows were not passed" >&2; fail=1; }
refused gicfwdovl "windows are not distributor-then-redistributor"
refused gichiswap "windows are not distributor-then-redistributor"
accepted gicacfirst
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/gicacfirst.log" ||
    { echo "live-dt-test: FAIL: a first-cell #address-cells was not read first" >&2; fail=1; }
refused gicacfirst2 "has no usable address/size windows"
accepted gicthirdzero
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/gicthirdzero.log" ||
    { echo "live-dt-test: FAIL: a zero third GIC window refused the tree" >&2; fail=1; }
refused nogic "no arm,gic-v3 node"
accepted stridegone
grep -qF "has no redistributor-stride" "$work/stridegone.log" ||
    { echo "live-dt-test: FAIL: a missing stride was not noted" >&2; fail=1; }
refused stridehi "is not a usable value"
# Memory width sources: a wrong width reads the placeholder note, so
# the pass line (not the exit code) is the assertion.
refused memnoreg "has no reg"
accepted memparent
grep -qF "pass: /memory@80000000 reg" "$work/memparent.log" ||
    { echo "live-dt-test: FAIL: the parent-width memory reg was a placeholder" >&2; fail=1; }
accepted memrootac
grep -qF "pass: /soc/memory@80000000 reg" "$work/memrootac.log" ||
    { echo "live-dt-test: FAIL: the root-fallback memory reg was a placeholder" >&2; fail=1; }
accepted memrootsc
grep -qF "pass: /soc/memory@80000000 reg" "$work/memrootsc.log" ||
    { echo "live-dt-test: FAIL: the root-size-fallback memory reg was a placeholder" >&2; fail=1; }
accepted memabsent
grep -qF "pass: /memory@80000000 reg" "$work/memabsent.log" ||
    { echo "live-dt-test: FAIL: the default-width memory reg was a placeholder" >&2; fail=1; }
accepted memac0
grep -qF "is a placeholder" "$work/memac0.log" ||
    { echo "live-dt-test: FAIL: a zero-width memory reg was not noted as a placeholder" >&2; fail=1; }
accepted memsecond
grep -qF "pass: /memory@80000000 reg" "$work/memsecond.log" ||
    { echo "live-dt-test: FAIL: a usable second memory window was not passed" >&2; fail=1; }
# Model and timebase sources.
refused nomodel "root has no model"
refused socmodel "root has no model"
refused emptymodel "root has no model"
refused timersec "is zero"
refused soctb "no timebase source"
refused bothtbzero "cpus timebase-frequency"
refused twotimers "is zero"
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
grep -qF "usage:" "$work/argc2.log" ||
    { echo "live-dt-test: FAIL: two tree arguments gave no usage line" >&2; fail=1; }
grep -qF "empty tree path" "$work/argcempty.log" ||
    { echo "live-dt-test: FAIL: an empty tree argument gave no refusal by name" >&2; fail=1; }
# Tree selection: no argument and no env skips rc0; the env alone
# names the tree; an explicit empty argument refuses even with the
# env set; a missing file and a missing dtc refuse by name; a text
# file refuses as undecompilable.
rc=0; env -u PA1Q_LIVE_DTB OUT="$work" "$here/check-live-dt.sh" >"$work/skip.log" 2>&1 || rc=$?
if [ "$rc" != 0 ]; then
    echo "live-dt-test: FAIL: a no-tree run gave rc $rc, not the rc0 skip" >&2; fail=1
fi
grep -qF "live-dt: skipped (set PA1Q_LIVE_DTB to a phone DTB)" "$work/skip.log" ||
    { echo "live-dt-test: FAIL: a no-tree run gave no skip line" >&2; fail=1; }
rc=0; PA1Q_LIVE_DTB="$work/good.dtb" OUT="$work" "$here/check-live-dt.sh" >"$work/envonly.log" 2>&1 || rc=$?
if [ "$rc" != 0 ]; then
    echo "live-dt-test: FAIL: an env-named tree gave rc $rc, not 0" >&2; fail=1
fi
grep -qxF "live-dt: pass" "$work/envonly.log" ||
    { echo "live-dt-test: FAIL: an env-named tree did not pass" >&2; fail=1; }
rc=0; PA1Q_LIVE_DTB="$work/good.dtb" OUT="$work" "$here/check-live-dt.sh" "" >"$work/emptyenv.log" 2>&1 || rc=$?
if [ "$rc" != 2 ] || ! grep -qF "empty tree path" "$work/emptyenv.log"; then
    echo "live-dt-test: FAIL: an empty argument with the env set gave rc $rc, want 2 by name" >&2; fail=1
fi
rc=0; OUT="$work" "$here/check-live-dt.sh" "$work/nope.dtb" >"$work/missing.log" 2>&1 || rc=$?
if [ "$rc" != 2 ] || ! grep -qF "live-dt: no such file: $work/nope.dtb" "$work/missing.log"; then
    echo "live-dt-test: FAIL: a missing tree file gave rc $rc, want 2 by name" >&2; fail=1
fi
rc=0; DTC=/nonexistent-dtc OUT="$work" "$here/check-live-dt.sh" "$work/good.dtb" >"$work/nodtc.log" 2>&1 || rc=$?
if [ "$rc" != 1 ] || ! grep -qF "live-dt: missing /nonexistent-dtc" "$work/nodtc.log"; then
    echo "live-dt-test: FAIL: a missing dtc gave rc $rc, want 1 by name" >&2; fail=1
fi
rc=0; OUT="$work" "$here/check-live-dt.sh" "$work/tree.dts" >"$work/garbage.log" 2>&1 || rc=$?
if [ "$rc" != 2 ] || ! grep -qF "live-dt: cannot decompile $work/tree.dts" "$work/garbage.log"; then
    echo "live-dt-test: FAIL: a text tree gave rc $rc, want 2 cannot-decompile" >&2; fail=1
fi
# OUT is created (nested) when absent, honoured when set, and the
# decompiled files are kept only on failure.
rc=0; OUT="$work/fresh/sub" "$here/check-live-dt.sh" "$work/good.dtb" >"$work/fresh.log" 2>&1 || rc=$?
if [ "$rc" != 0 ]; then
    echo "live-dt-test: FAIL: a fresh nested OUT gave rc $rc, not 0" >&2; fail=1
fi
if OUT="$work/custom" "$here/check-live-dt.sh" "$work/bad.dtb" >"$work/custombad.log" 2>&1; then
    echo "live-dt-test: FAIL: the bad tree passed under a custom OUT" >&2; fail=1
fi
[ -f "$work/custom/live-dt.dts" ] && [ -f "$work/custom/live-dt.table" ] ||
    { echo "live-dt-test: FAIL: a failing run under a custom OUT kept neither file" >&2; fail=1; }
if ! OUT="$work/custom" "$here/check-live-dt.sh" "$work/good.dtb" >"$work/customgood.log" 2>&1; then
    echo "live-dt-test: FAIL: the good tree was refused under a custom OUT" >&2; fail=1
fi
[ ! -e "$work/custom/live-dt.dts" ] && [ ! -e "$work/custom/live-dt.table" ] ||
    { echo "live-dt-test: FAIL: a passing run left the decompiled files behind" >&2; fail=1; }
[ "$fail" = 0 ] || { echo "live-dt-test: FAIL" >&2; exit 1; }
rm -rf "$work"
echo "live-dt-test: pass"
