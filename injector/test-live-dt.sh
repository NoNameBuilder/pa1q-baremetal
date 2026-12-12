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

# A zero timebase is present; CNTFRQ_EL0 carries it, so it is a note.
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
# Large-count variants: generated sed replacements (literal \n between
# one-line nodes; dtc expands them in the dtb the checker decompiles).
memcells_for() { # N -> $memcells, N addr/size pairs
    memcells=""; _i=0
    while [ "$_i" -lt "$1" ]; do
        memcells="${memcells}0x80000000 0x10000 "
        _i=$((_i + 1))
    done
}
memcells_for 60; mem60cells=$memcells
memcells_for 48; mem48cells=$memcells
resnodes_for() { # N -> $resnodes, N one-line reserved-memory children
    resnodes=""; _i=0
    while [ "$_i" -lt "$1" ]; do
        resnodes="${resnodes}        region$_i { reg = <0x10000000 0x1000>; };\n"
        _i=$((_i + 1))
    done
}
resnodes_for 126; res126nodes=$resnodes
resnodes_for 125; res125nodes=$resnodes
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
# Stride shapes: one usable cell passes; a zero value is a note (the
# generated stride is kept); a reversed/high-nonzero value refuses.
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
# device_type is read as its first string (a list headed "memory" counts);
# the handoff falls back to iomem rows, so a wrong or missing type is a
# note, not a refusal. A root model of "memory" is not a device_type.
variant memtypex 's/device_type = "memory"/device_type = "memoryx"/'
variant memnotype '/device_type = "memory";/d'
variant memlist 's/device_type = "memory";/device_type = "memory", "rescue";/'
variant memmodeltype '/device_type = "memory";/d
s/model = "Test | SoC"/model = "memory"/'
# GIC width sources: ancestors only (the kernel encodes a node's reg with
# its parent's cells, walking up; the node's own cells govern children).
# The absent-all reg is 2/1-encoded, so a width of 1 anywhere refuses it.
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
# Only the first #cells cell is read, from either side: the ancestor
# /soc carries <1 9> over a <2> root (a second-cell read sees width 10),
# and <2 1> (a second-cell read sees the passing width 2).
variant gicacfirst 's/    soc {/    soc {\n        #address-cells = <1 9>;/
s/^    #address-cells = <1>;/    #address-cells = <2>;/' 
variant gicacfirst2 's/    soc {/    soc {\n        #address-cells = <2 1>;/' 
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
s/    soc {/    soc {\n        #address-cells = <1>;\n        #size-cells = <1>;/
s/reg = <0x80000000 0x80000000>/reg = <0x80000000 0x0 0x80000000>/'
variant memrootac '/^    memory@80000000 {$/,/^    };$/d
s/^    #address-cells = <1>;/    #address-cells = <2>;/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x17100000 0x10000 0x0 0x17180000 0x200000>/
s/    soc {/    soc {\n        memory@80000000 {\n            device_type = "memory";\n            reg = <0x80000000 0x0 0x80000000>;\n        };/' 
variant memrootsc '/^    memory@80000000 {$/,/^    };$/d
s/^    #size-cells = <1>;/    #size-cells = <2>;/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x0 0x10000 0x17180000 0x0 0x200000>/
s/    soc {/    soc {\n        memory@80000000 {\n            device_type = "memory";\n            reg = <0x80000000 0x0 0x80000000>;\n        };/' 
variant memabsent '/^    #address-cells/d
/^    #size-cells/d
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x17100000 0x10000 0x0 0x17180000 0x200000>/
s/reg = <0x80000000 0x80000000>/reg = <0x80000000 0x0 0x80000000>/'
# An explicit root #address-cells = <0> leaves no usable memory width.
# (/soc keeps 1/1 so the GIC decode is unaffected by the root change.)
variant memac0 's/^    #address-cells = <1>;/    #address-cells = <0>;/
s/    soc {/    soc {\n        #address-cells = <1>;\n        #size-cells = <1>;/' 
# A usable second window carries a size-0 first window.
variant memsecond 's/reg = <0x80000000 0x80000000>/reg = <0x80000000 0x0 0x90000000 0x10000000>/'
# Model sources: absent, soc-only, and the empty byte form.
variant nomodel '/model = "Test | SoC";/d'
variant socmodel '/model = "Test | SoC";/d
s/    soc {/    soc {\n        model = "SocModel";/'
variant emptymodel 's/model = "Test | SoC"/model = ""/' 
# Timebase sources: a nonzero second cell cannot save a zero first,
# a soc-local timebase is not a source, and /cpus wins the note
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
# Round-2 pins: byte-form model, string-internal semicolon, @unit suffix
# with hex letters, two-char PSCI method, one-cell zero stride, detection
# strings appearing only inside the model value, near-miss PSCI spelling.
variant bytemodel 's/model = "Test | SoC"/model = [01]/'
variant semimodel 's/model = "Test | SoC"/model = "a;b"/'
variant wdtat1f 's/qcom,gh-watchdog {/qcom,gh-watchdog@1f {/'
variant psci2char 's/method = "smc"/method = "sm"/'
variant stridezero 's/redistributor-stride = <0x00 0x40000>/redistributor-stride = <0x0>/'
variant gicfake 's/compatible = "arm,gic-v3"/compatible = "arm,gic-v2"/
s/model = "Test | SoC"/model = "arm,gic-v3"/'
variant psicfake 's/compatible = "arm,psci-1.0"/compatible = "arm,psci-9.9"/
s/model = "Test | SoC"/model = "arm,psci-1.0"/'
variant psci1x0 's/compatible = "arm,psci-1.0"/compatible = "arm,psci-1x0"/'
# Overlap boundaries: one cell inside the first window refuses; the
# f/digit and hex-vs-decimal compose cases refuse only when the full
# hex value is composed (a dropped or base-10 digit passes them).
variant gicovl1 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x80000 0x1717ffff 0x200000>/'
variant gichibnd 's/    soc {/    soc {\n        #address-cells = <2>;\n        #size-cells = <1>;/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x1 0x80000000 0x10000 0x0 0x90000000 0x200000>/'
variant gicfoverlap 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x1f0000 0x17180000 0x200000>/'
variant gicdecoverlap 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x17100000 0x100000 0x17180000 0x200000>/'
# Grandparent cells: /soc carries 2/1, the /soc/bus parent carries none,
# so only the ancestor walk decodes this reg at the right width.
variant gicgrand 's/    soc {/    soc {\n        #address-cells = <2>;\n        #size-cells = <1>;\n        bus {/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x17100000 0x10000 0x0 0x17180000 0x200000>/
s/redistributor-stride = <0x00 0x40000>;/redistributor-stride = <0x00 0x40000>;\n        };/' 
# Memory: node-own cells do not encode the node's reg (root 1/1 width
# makes this reg a placeholder), an explicit root #size-cells = <0>
# leaves no usable size, and a straddling final cell is not a window.
variant memnodeonly 's/        device_type = "memory";/        device_type = "memory";\n        #address-cells = <2>;\n        #size-cells = <1>;/
s/reg = <0x80000000 0x80000000>/reg = <0x80000000 0x0 0x80000000>/'
variant memsc0root 's/^    #size-cells = <1>;/    #size-cells = <0>;/
s/    soc {/    soc {\n        #address-cells = <1>;\n        #size-cells = <1>;/' 
variant memstraddle 's/reg = <0x80000000 0x80000000>/reg = <0x80000000 0x0 0x90000000>/'
# Audit D2/D3/D5 pins. Ramoops: an empty node refuses; alloc-ranges and a
# usable reg pass; a one-page reg refuses (size <= 0x1000).
variant ramoopsempty 's/    soc {/    reserved-memory {\n        ramoops-region {\n        };\n    };\n    soc {/'
variant ramoopsalloc 's/    soc {/    reserved-memory {\n        ramoops-region {\n            alloc-ranges = <0x80000000 0x100000>;\n        };\n    };\n    soc {/'
variant ramoopsreg 's/    soc {/    reserved-memory {\n        ramoops-region {\n            reg = <0x80000000 0x2000>;\n        };\n    };\n    soc {/'
variant ramoopssmall 's/    soc {/    reserved-memory {\n        ramoops-region {\n            reg = <0x80000000 0x1000>;\n        };\n    };\n    soc {/'
# Reserved-memory child count: 125 passes, 126 refuses (cap 128-3).
variant reserved126 "s/    soc {/    reserved-memory {\n${res126nodes}    };\n    soc {/"
variant reserved125 "s/    soc {/    reserved-memory {\n${res125nodes}    };\n    soc {/"
# Cpu regs: children exist but none countable refuses; the good shapes
# (device_type "cpu" one cell, typeless two cells) pass.
variant cpuregsbad 's/        timebase-frequency = <0x124f800>;/        timebase-frequency = <0x124f800>;\n        cpu@0 {\n            reg = <0x0 0x0 0x0>;\n        };/' 
variant cpuregsgood 's/        timebase-frequency = <0x124f800>;/        timebase-frequency = <0x124f800>;\n        cpu@0 {\n            device_type = "cpu";\n            reg = <0x101>;\n        };\n        cpu@1 {\n            reg = <0x0 0x102>;\n        };/' 
# Ranges translation: a monotonic offset changes no verdict; swapping
# the two windows through ranges, or missing ranges entirely, refuses.
variant rangesmono 's/    soc {/    soc {\n        ranges = <0x17000000 0x18000000 0x1000000>;/' 
variant rangesinv 's/    soc {/    soc {\n        ranges = <0x17100000 0x17180000 0x10000 0x17180000 0x17100000 0x200000>;/' 
variant rangesmiss 's/    soc {/    soc {\n        ranges = <0x18000000 0x18000000 0x100000>;/' 
# Memory window count: 48 passes, 60 refuses (PA1Q_RAM_RANGES).
variant mem60 "s/reg = <0x80000000 0x80000000>/reg = <${mem60cells}>/"
variant mem48 "s/reg = <0x80000000 0x80000000>/reg = <${mem48cells}>/"
# Only the first GIC node is evaluated, in both directions.
variant twogicssecond 's/        psci {/        interrupt-controller@17101000 {\n            compatible = "arm,gic-v3";\n            reg = <0x0 0x0 0x0 0x0>;\n        };\n        psci {/'
variant twogicsfirst 's/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x0 0x0 0x0 0x0>/
s/        psci {/        interrupt-controller@17101000 {\n            compatible = "arm,gic-v3";\n            reg = <0x17100000 0x10000 0x17180000 0x200000>;\n        };\n        psci {/'
# PSCI sources: a duplicate compatible node's method is never read (the
# first node per string only), and a methodless /psci falls through to
# the compatible source.
variant duppsci '/method = "smc";/d
s/        qcom,gh-watchdog {/        psci@1 {\n            compatible = "arm,psci-1.0";\n            method = "smc";\n        };\n        qcom,gh-watchdog {/'
variant pscirootnomethod 's/    soc {/    psci {\n    };\n    soc {/'
# Round-3 pins: the first-node-per-compatible guards for arm,psci-0.2
# and arm,psci (the 1.0 spelling is duppsci above); candidate order at
# the head of the handoff's source list (root /psci, then 1.0, then
# 0.2); a two-cell GIC compose only the full x2^32 multiplier refuses;
# and a timer-shaped root model (its clock-frequency is not a timer's).
variant duppsci02 '/method = "smc";/d
s/compatible = "arm,psci-1.0"/compatible = "arm,psci-0.2"/
s/        qcom,gh-watchdog {/        psci@1 {\n            compatible = "arm,psci-0.2";\n            method = "smc";\n        };\n        qcom,gh-watchdog {/'
variant duppscibare '/method = "smc";/d
s/compatible = "arm,psci-1.0"/compatible = "arm,psci"/
s/        qcom,gh-watchdog {/        psci@1 {\n            compatible = "arm,psci";\n            method = "smc";\n        };\n        qcom,gh-watchdog {/'
variant rootpsciplus 's/    soc {/    psci {\n        method = "hvc";\n    };\n    soc {/'
variant twopsci 's/        qcom,gh-watchdog {/        psci@1 {\n            compatible = "arm,psci-0.2";\n            method = "hvc";\n        };\n        qcom,gh-watchdog {/'
variant gicmult 's/    soc {/    soc {\n        #address-cells = <2>;\n        #size-cells = <1>;/
s/reg = <0x17100000 0x10000 0x17180000 0x200000>/reg = <0x1 0x0 0x10000 0x1 0xffff 0x200000>/'
variant timermodel 's/        timebase-frequency = <0x124f800>;//
s/model = "Test | SoC";/model = "arm,armv8-timer";\n    clock-frequency = <0x124f800>;/' 
# A labelled tree, like the phone's real one: dtc -@ keeps the labels in
# the dtb symbols, so the checker's decompile shows them (variant()
# compiles without -@ and would drop them).
sed 's/        interrupt-controller@17100000 {/        intc: interrupt-controller@17100000 {/
s/        qcom,gh-watchdog {/        wdt: qcom,gh-watchdog {/' \
    "$work/tree.dts" >"$work/labelled.dts"
if cmp -s "$work/labelled.dts" "$work/tree.dts"; then
    echo "live-dt-test: FAIL: labelled variant did not change the tree" >&2
    exit 1
fi
"$dtc" -@ -I dts -O dtb -o "$work/labelled.dtb" "$work/labelled.dts" 2>/dev/null ||
    { echo "live-dt-test: FAIL: labelled variant does not compile" >&2; exit 1; }
[ -s "$work/labelled.dtb" ] ||
    { echo "live-dt-test: FAIL: labelled variant produced no dtb" >&2; exit 1; }

# Two labels on one node, like the phone tree: dtc -@ keeps both labels in
# the dtb symbols, so the checker's decompile shows both prefixes and the
# strip loop must remove every one or the paths gain a label component.
sed 's/        interrupt-controller@17100000 {/        intc: gic0: interrupt-controller@17100000 {/
s/        qcom,gh-watchdog {/        wdt: watchdog0: qcom,gh-watchdog {/' \
    "$work/tree.dts" >"$work/multilabel.dts"
if cmp -s "$work/multilabel.dts" "$work/tree.dts"; then
    echo "live-dt-test: FAIL: multilabel variant did not change the tree" >&2
    exit 1
fi
"$dtc" -@ -I dts -O dtb -o "$work/multilabel.dtb" "$work/multilabel.dts" 2>/dev/null ||
    { echo "live-dt-test: FAIL: multilabel variant does not compile" >&2; exit 1; }
[ -s "$work/multilabel.dtb" ] ||
    { echo "live-dt-test: FAIL: multilabel variant produced no dtb" >&2; exit 1; }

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
if ! OUT="$work" "$here/check-live-dt.sh" "$work/zerotb.dtb" >"$work/zerotb.log" 2>&1; then
    echo "live-dt-test: FAIL: a zero timebase-frequency was refused" >&2
    sed -n '1,20p' "$work/zerotb.log" >&2
    fail=1
fi
grep -qF "live-dt: note: /cpus timebase-frequency <0x00> is zero; CNTFRQ_EL0 carries it" "$work/zerotb.log" ||
    { echo "live-dt-test: FAIL: the zero-timebase tree was not noted on its exact zero line" >&2; fail=1; }
if grep -qF "is zero" "$work/good.log"; then
    echo "live-dt-test: FAIL: the good tree carries a spurious zero-source note" >&2; fail=1
fi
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
# A ragged tail past the two windows the handoff reads changes nothing:
# of_address_to_resource(index 0/1) never looks at it.
accepted fivecell
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/fivecell.log" ||
    { echo "live-dt-test: FAIL: a ragged trailing GIC cell refused the tree" >&2; fail=1; }
refused swappedreg "windows are not distributor-then-redistributor"
accepted tbsecond
grep -qF "is zero; CNTFRQ_EL0 carries it" "$work/tbsecond.log" ||
    { echo "live-dt-test: FAIL: a zero-only timebase was not noted as CNTFRQ-carried" >&2; fail=1; }
accepted stride1
accepted stride00
grep -qF "redistributor-stride" "$work/stride00.log" ||
    { echo "live-dt-test: FAIL: a zero stride was not named in its note" >&2; fail=1; }
grep -qF "is zero; the generated value is kept" "$work/stride00.log" ||
    { echo "live-dt-test: FAIL: a zero stride was not noted as keeping the generated value" >&2; fail=1; }
# Three cells: the handoff reads the first two as the 64-bit stride.
accepted stride3
accepted hvc
accepted timeronly
accepted zeromem
grep -qF "is a placeholder" "$work/zeromem.log" ||
    { echo "live-dt-test: FAIL: the all-zero memory placeholder was not noted" >&2; fail=1; }
# No usable source: the handoff keeps the generated conduit.
accepted psci99
grep -qF "no usable PSCI method; the generated conduit is kept" "$work/psci99.log" ||
    { echo "live-dt-test: FAIL: an ignored PSCI compatible was not noted as kept-generated" >&2; fail=1; }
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
# A section's pass suppresses its no-source note: the good tree carries
# none of the three absence notes its passes replace.
if grep -qF "no arm,gic-v3 node" "$work/good.log"; then
    echo "live-dt-test: FAIL: the good tree carries a spurious no-GIC note" >&2; fail=1
fi
if grep -qF "no memory node" "$work/good.log"; then
    echo "live-dt-test: FAIL: the good tree carries a spurious no-memory note" >&2; fail=1
fi
if grep -qF "another source carries it" "$work/good.log"; then
    echo "live-dt-test: FAIL: the good tree carries a spurious carried-timebase note" >&2; fail=1
fi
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
accepted pscishort
grep -qF "no usable PSCI method; the generated conduit is kept" "$work/pscishort.log" ||
    { echo "live-dt-test: FAIL: a one-char PSCI method was not noted as kept-generated" >&2; fail=1; }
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
# Memory type: a wrong or missing device_type is a note (the iomem
# fallback), a list headed "memory" counts, and a model string does not.
accepted memtypex
grep -qF "note: no memory node; the iomem fallback carries memory" "$work/memtypex.log" ||
    { echo "live-dt-test: FAIL: a memoryx device_type was not noted as iomem fallback" >&2; fail=1; }
accepted memnotype
grep -qF "note: no memory node; the iomem fallback carries memory" "$work/memnotype.log" ||
    { echo "live-dt-test: FAIL: a typeless memory node was not noted as iomem fallback" >&2; fail=1; }
accepted memlist
grep -qF "pass: /memory@80000000 reg" "$work/memlist.log" ||
    { echo "live-dt-test: FAIL: a memory-headed device_type list was not seen" >&2; fail=1; }
accepted memmodeltype
grep -qF "note: no memory node; the iomem fallback carries memory" "$work/memmodeltype.log" ||
    { echo "live-dt-test: FAIL: a model string of memory counted as a memory node" >&2; fail=1; }
# GIC width sources and window rules. The node-own-cells case refuses:
# the kernel encodes the node's reg from its ancestors (root 1/1 here),
# so a 2/1-encoded reg has no usable window there.
refused gicnode2 "has no usable address/size windows"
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
if grep -qF "has no usable" "$work/gicnoreg.log" || grep -qF "redistributor-stride" "$work/gicnoreg.log"; then
    echo "live-dt-test: FAIL: a regless GIC also printed usable-window or stride lines" >&2; fail=1
fi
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
accepted nogic
grep -qF "note: no arm,gic-v3 node; the generated GIC is kept" "$work/nogic.log" ||
    { echo "live-dt-test: FAIL: a missing GIC node was not noted as kept-generated" >&2; fail=1; }
accepted stridegone
grep -qF "has no redistributor-stride" "$work/stridegone.log" ||
    { echo "live-dt-test: FAIL: a missing stride was not noted" >&2; fail=1; }
refused stridehi "is not a usable value"
# Memory width sources: a wrong width reads the placeholder note, so
# the pass line (not the exit code) is the assertion.
accepted memnoreg
grep -qF "has no reg; the iomem fallback carries memory" "$work/memnoreg.log" ||
    { echo "live-dt-test: FAIL: a regless memory node was not noted as iomem fallback" >&2; fail=1; }
if grep -qF "is a placeholder" "$work/memnoreg.log"; then
    echo "live-dt-test: FAIL: a regless memory node also printed the placeholder note" >&2; fail=1
fi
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
# Model and timebase sources. A missing model keeps the generated one,
# and a zero-only timebase is carried by CNTFRQ_EL0: both are notes.
accepted nomodel
grep -qF "root has no model; the generated model kept" "$work/nomodel.log" ||
    { echo "live-dt-test: FAIL: a missing model was not noted as keeping the generated model" >&2; fail=1; }
accepted socmodel
grep -qF "generated model kept" "$work/socmodel.log" ||
    { echo "live-dt-test: FAIL: a soc-only model was not noted as keeping the generated model" >&2; fail=1; }
accepted emptymodel
grep -qF "generated model kept" "$work/emptymodel.log" ||
    { echo "live-dt-test: FAIL: an empty model was not noted as keeping the generated model" >&2; fail=1; }
accepted timersec
grep -qF "is zero; CNTFRQ_EL0 carries it" "$work/timersec.log" ||
    { echo "live-dt-test: FAIL: a zero-only timer clock was not noted as CNTFRQ-carried" >&2; fail=1; }
accepted soctb
grep -qF "note: no timebase source; CNTFRQ_EL0 carries it" "$work/soctb.log" ||
    { echo "live-dt-test: FAIL: a sourceless timebase was not noted as CNTFRQ-carried" >&2; fail=1; }
accepted bothtbzero
grep -qF "cpus timebase-frequency" "$work/bothtbzero.log" ||
    { echo "live-dt-test: FAIL: two zero timebase sources were not noted by their first source" >&2; fail=1; }
grep -qF "is zero; CNTFRQ_EL0 carries it" "$work/bothtbzero.log" ||
    { echo "live-dt-test: FAIL: two zero timebase sources were not noted as CNTFRQ-carried" >&2; fail=1; }
accepted twotimers
grep -qF "is zero; CNTFRQ_EL0 carries it" "$work/twotimers.log" ||
    { echo "live-dt-test: FAIL: a zero first timer clock was not noted as CNTFRQ-carried" >&2; fail=1; }
# Round-2 pins (see the variant definitions): byte-form model notes
# like an absent one; the rest mirror one handoff read each.
accepted bytemodel
grep -qF "generated model kept" "$work/bytemodel.log" ||
    { echo "live-dt-test: FAIL: a byte-form model was not noted as keeping the generated model" >&2; fail=1; }
accepted semimodel
grep -qF 'root model "a;b"' "$work/semimodel.log" ||
    { echo "live-dt-test: FAIL: a semicolon inside the model string was cut" >&2; fail=1; }
accepted wdtat1f
grep -qF "live-dt: pass: qcom,gh-watchdog present" "$work/wdtat1f.log" ||
    { echo "live-dt-test: FAIL: a qcom,gh-watchdog@1f node was not seen" >&2; fail=1; }
accepted psci2char
grep -qF 'pass: /soc/psci method "sm"' "$work/psci2char.log" ||
    { echo "live-dt-test: FAIL: a two-char PSCI method was not read as usable" >&2; fail=1; }
accepted stridezero
grep -qF "is zero; the generated value is kept" "$work/stridezero.log" ||
    { echo "live-dt-test: FAIL: a one-cell zero stride was not noted as keeping the generated value" >&2; fail=1; }
accepted gicfake
grep -qF "note: no arm,gic-v3 node; the generated GIC is kept" "$work/gicfake.log" ||
    { echo "live-dt-test: FAIL: a GIC compatible inside the model string counted as a GIC" >&2; fail=1; }
accepted psicfake
grep -qF "no usable PSCI method; the generated conduit is kept" "$work/psicfake.log" ||
    { echo "live-dt-test: FAIL: a PSCI compatible inside the model string counted as a source" >&2; fail=1; }
if grep -qF 'pass: ' "$work/psicfake.log" && grep -qF 'method "smc"' "$work/psicfake.log"; then
    echo "live-dt-test: FAIL: a model-string PSCI method was credited" >&2; fail=1
fi
accepted psci1x0
grep -qF "no usable PSCI method; the generated conduit is kept" "$work/psci1x0.log" ||
    { echo "live-dt-test: FAIL: an arm,psci-1x0 compatible counted as a source" >&2; fail=1; }
refused gicovl1 "windows are not distributor-then-redistributor"
refused gichibnd "windows are not distributor-then-redistributor"
refused gicfoverlap "windows are not distributor-then-redistributor"
refused gicdecoverlap "windows are not distributor-then-redistributor"
accepted gicgrand
grep -qF "pass: /soc/bus/interrupt-controller@17100000 reg" "$work/gicgrand.log" ||
    { echo "live-dt-test: FAIL: grandparent GIC cells were not walked" >&2; fail=1; }
accepted memnodeonly
grep -qF "is a placeholder" "$work/memnodeonly.log" ||
    { echo "live-dt-test: FAIL: node-own memory cells encoded the node's own reg" >&2; fail=1; }
accepted memsc0root
grep -qF "is a placeholder" "$work/memsc0root.log" ||
    { echo "live-dt-test: FAIL: a root #size-cells = <0> was not a placeholder" >&2; fail=1; }
accepted memstraddle
grep -qF "is a placeholder" "$work/memstraddle.log" ||
    { echo "live-dt-test: FAIL: a straddling memory cell counted as a window" >&2; fail=1; }
accepted twogicssecond
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/twogicssecond.log" ||
    { echo "live-dt-test: FAIL: the first GIC node was not the one passed" >&2; fail=1; }
refused twogicsfirst "has no usable address/size windows"
accepted duppsci
grep -qF "no usable PSCI method; the generated conduit is kept" "$work/duppsci.log" ||
    { echo "live-dt-test: FAIL: a duplicate PSCI node's method was credited" >&2; fail=1; }
accepted pscirootnomethod
grep -qF 'pass: /soc/psci method "smc"' "$work/pscirootnomethod.log" ||
    { echo "live-dt-test: FAIL: a methodless /psci did not fall through to the compatible source" >&2; fail=1; }
# Round-3 pins (see the variant definitions): a duplicate node's method
# is credited under no compatible spelling, /psci beats arm,psci-1.0,
# arm,psci-1.0 beats arm,psci-0.2, and two usable sources still print
# exactly one method line (the first in handoff order).
accepted duppsci02
grep -qF "no usable PSCI method; the generated conduit is kept" "$work/duppsci02.log" ||
    { echo "live-dt-test: FAIL: a duplicate arm,psci-0.2 node's method was credited" >&2; fail=1; }
accepted duppscibare
grep -qF "no usable PSCI method; the generated conduit is kept" "$work/duppscibare.log" ||
    { echo "live-dt-test: FAIL: a duplicate arm,psci node's method was credited" >&2; fail=1; }
accepted rootpsciplus
grep -qF 'pass: /psci method "hvc"' "$work/rootpsciplus.log" ||
    { echo "live-dt-test: FAIL: /psci did not win over the compatible source" >&2; fail=1; }
accepted twopsci
grep -qF 'pass: /soc/psci method "smc"' "$work/twopsci.log" ||
    { echo "live-dt-test: FAIL: arm,psci-1.0 did not win over arm,psci-0.2" >&2; fail=1; }
[ "$(grep -cF 'method "' "$work/twopsci.log" || true)" = 1 ] ||
    { echo "live-dt-test: FAIL: two usable PSCI sources printed other than one method line" >&2; fail=1; }
refused gicmult "windows are not distributor-then-redistributor"
accepted timermodel
grep -qF "note: no timebase source; CNTFRQ_EL0 carries it" "$work/timermodel.log" ||
    { echo "live-dt-test: FAIL: a timer-shaped root model counted as a timer source" >&2; fail=1; }
# Labels are not path components: the watchdog is found by node name
# and the GIC path carries no label (the handoff reads both that way).
accepted labelled
grep -qF "live-dt: pass: qcom,gh-watchdog present" "$work/labelled.log" ||
    { echo "live-dt-test: FAIL: a labelled watchdog node was missed by name" >&2; fail=1; }
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/labelled.log" ||
    { echo "live-dt-test: FAIL: a labelled GIC node kept its label in the path" >&2; fail=1; }
# Two labels on one node: every label prefix must be stripped, or the
# watchdog name and GIC path below gain a label component.
accepted multilabel
grep -qF "live-dt: pass: qcom,gh-watchdog present" "$work/multilabel.log" ||
    { echo "live-dt-test: FAIL: a two-label watchdog node was missed by name" >&2; fail=1; }
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/multilabel.log" ||
    { echo "live-dt-test: FAIL: a two-label GIC node kept a label in the path" >&2; fail=1; }
# Audit D2/D3/D5 pins (see the variant definitions).
refused ramoopsempty "ramoops region is unusable"
refused ramoopssmall "ramoops region is unusable"
accepted ramoopsalloc
grep -qF "alloc-ranges/size resolves the ramoops region" "$work/ramoopsalloc.log" ||
    { echo "live-dt-test: FAIL: an alloc-ranges ramoops node was not noted as runtime-resolved" >&2; fail=1; }
accepted ramoopsreg
grep -qF "pass: /reserved-memory/ramoops-region ramoops reg" "$work/ramoopsreg.log" ||
    { echo "live-dt-test: FAIL: a usable ramoops reg was not passed" >&2; fail=1; }
refused reserved126 "more than 125"
accepted reserved125
grep -qF "has 125 reserved regions" "$work/reserved125.log" ||
    { echo "live-dt-test: FAIL: 125 reserved regions were not counted at the cap boundary" >&2; fail=1; }
refused cpuregsbad "no usable cpu reg"
accepted cpuregsgood
grep -qF "usable cpu reg(s)" "$work/cpuregsgood.log" ||
    { echo "live-dt-test: FAIL: countable cpu regs were not passed" >&2; fail=1; }
accepted rangesmono
grep -qF "pass: /soc/interrupt-controller@17100000 reg" "$work/rangesmono.log" ||
    { echo "live-dt-test: FAIL: a monotonic ranges offset changed the GIC verdict" >&2; fail=1; }
refused rangesinv "windows are not distributor-then-redistributor"
refused rangesmiss "windows are not distributor-then-redistributor"
accepted mem48
grep -qF "pass: /memory@80000000 reg" "$work/mem48.log" ||
    { echo "live-dt-test: FAIL: 48 usable memory windows were not passed" >&2; fail=1; }
refused mem60 "usable memory windows, more than 48"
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
# No OUT at all (and OUT= empty) defaults beside the checker, even when
# invoked by absolute path from another directory.
rc=0; (cd "$work" && env -u OUT -u PA1Q_LIVE_DTB "$here/check-live-dt.sh" "$work/good.dtb") >"$work/noout.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] || ! grep -qxF "live-dt: pass" "$work/noout.log"; then
    echo "live-dt-test: FAIL: a no-OUT run from another cwd gave rc $rc, want the pass verdict" >&2; fail=1
fi
rc=0; OUT="" "$here/check-live-dt.sh" "$work/good.dtb" >"$work/emptyout.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] || ! grep -qxF "live-dt: pass" "$work/emptyout.log"; then
    echo "live-dt-test: FAIL: an empty OUT gave rc $rc, want the default directory" >&2; fail=1
fi
# An explicit argument beats the env tree, and a directory is refused
# by name like a missing file.
rc=0; PA1Q_LIVE_DTB="$work/bad.dtb" OUT="$work" "$here/check-live-dt.sh" "$work/good.dtb" >"$work/argwins.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] || ! grep -qxF "live-dt: pass" "$work/argwins.log"; then
    echo "live-dt-test: FAIL: the env tree beat the explicit argument" >&2; fail=1
fi
mkdir -p "$work/dir.dtb"
rc=0; OUT="$work" "$here/check-live-dt.sh" "$work/dir.dtb" >"$work/dirarg.log" 2>&1 || rc=$?
if [ "$rc" != 2 ] || ! grep -qxF "live-dt: no such file: $work/dir.dtb" "$work/dirarg.log"; then
    echo "live-dt-test: FAIL: a directory tree gave rc $rc, want 2 by name" >&2; fail=1
fi
# Refusals keep dtc's own diagnostics off the checker's stderr: stdout
# stays empty and stderr is exactly the one named line.
rc=0; DTC=/nonexistent-dtc OUT="$work" "$here/check-live-dt.sh" "$work/good.dtb" >"$work/nodtc.out" 2>"$work/nodtc.err" || rc=$?
if [ "$rc" != 1 ] || [ -s "$work/nodtc.out" ] ||
   ! grep -qxF "live-dt: missing /nonexistent-dtc (set DTC to a dtc path)" "$work/nodtc.err"; then
    echo "live-dt-test: FAIL: a missing-dtc refusal leaked streams or text (rc $rc)" >&2; fail=1
fi
rc=0; OUT="$work" "$here/check-live-dt.sh" "$work/tree.dts" >"$work/garbage.out" 2>"$work/garbage.err" || rc=$?
if [ "$rc" != 2 ] || [ -s "$work/garbage.out" ] ||
   [ "$(awk 'END{print NR+0}' "$work/garbage.err")" != 1 ] ||
   ! grep -qxF "live-dt: cannot decompile $work/tree.dts" "$work/garbage.err"; then
    echo "live-dt-test: FAIL: an undecompilable refusal leaked dtc output (rc $rc)" >&2; fail=1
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
