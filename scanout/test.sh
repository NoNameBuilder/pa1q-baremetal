#!/bin/sh
# Host harness for pa1qscan.
#
#   ./scanout/test.sh
#
# Two layers:
#
#   layout-test.c  every struct size and ioctl number against the published
#                  DRM UAPI, so a typo cannot reach the phone
#   fake-drm.c     a DRM card, dma-buf heaps and a pagemap behind LD_PRELOAD,
#                  so every code path of the tool runs on the host: a
#                  connected DSI panel, a live CRTC, a dumb buffer that is
#                  scattered, a heap buffer that is one run, hidden PFNs, a
#                  busy master and a rejected modeset.
#
# CC names the host compiler (defaults to cc); work files live under
# ${TMPDIR:-/dev/shm}. Nothing here touches a device. The tool is the same
# source the phone build compiles; only the kernel behind it is fake.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${TMPDIR:-/dev/shm}/pa1qscan-test.$$
cc=${CC:-cc}
fail=0

mkdir -p "$out"
trap 'rm -rf "$out"' EXIT INT TERM

"$cc" -std=c11 -Wall -Wextra -Werror -O2 -o "$out/layout" "$here/layout-test.c"
"$out/layout" || fail=1

"$cc" -std=gnu11 -Wall -Wextra -Werror -O2 -o "$out/pa1qscan" "$here/scanout.c"
"$cc" -std=gnu11 -Wall -Wextra -Werror -O2 -fPIC -shared -o "$out/fake-drm.so" \
    "$here/fake-drm.c" -ldl
"$cc" -std=gnu11 -Wall -Wextra -Werror -O2 -o "$out/fake-probe" "$here/fake-probe.c"

heaps=$out/heaps
mkdir -p "$heaps"
for heap in system qcom,system qcom,display qcom,camera; do
    : > "$heaps/$heap"
done
: > "$heaps/.hidden"

# The probe sends bogus requests paqscan never sends, so a fake that
# accepts anything cannot pass: master ownership, fb/connector/dumb
# validation, reply-field writes, heap ALLOC refusals, pagemap lifetime.
probe_status=0
LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" FAKE_DRM_MODE=dsi \
    "$out/fake-probe" >"$out/probe.log" 2>&1 || probe_status=$?
if [ "$probe_status" -ne 0 ]; then
    echo "scanout: FAIL: fake-drm probe (dsi) rc=$probe_status" >&2
    sed 's/^/    | /' "$out/probe.log" >&2
    fail=1
else
    echo "scanout: pass: fake-drm probe (bogus requests refused, dsi)"
fi
probe_status=0
LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" FAKE_DRM_MODE=crtc-off \
    FAKE_PROBE_OFF=1 "$out/fake-probe" >"$out/probe-off.log" 2>&1 || probe_status=$?
if [ "$probe_status" -ne 0 ]; then
    echo "scanout: FAIL: fake-drm probe (crtc-off) rc=$probe_status" >&2
    sed 's/^/    | /' "$out/probe-off.log" >&2
    fail=1
else
    echo "scanout: pass: fake-drm probe (stale replies cleared, crtc-off)"
fi
probe_status=0
LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" FAKE_DRM_MODE=dsi \
    FAKE_DRM_PAGES=scattered \
    "$out/fake-probe" >"$out/probe-scattered.log" 2>&1 || probe_status=$?
if [ "$probe_status" -ne 0 ]; then
    echo "scanout: FAIL: fake-drm probe (scattered) rc=$probe_status" >&2
    sed 's/^/    | /' "$out/probe-scattered.log" >&2
    fail=1
else
    echo "scanout: pass: fake-drm probe (scattered drift at half)"
fi

# run NAME [ENV=value ...] -- ARGS...
# The env words are set for the tool only, never for the harness itself.
run()
{
    name=$1
    shift
    envs=
    while [ "$1" != "--" ]; do
        envs="$envs $1"
        shift
    done
    shift
    # shellcheck disable=SC2086
    env LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" $envs \
        "$out/pa1qscan" "$@" > "$out/$name.log" 2>&1 || true
}

check()
{
    if grep -qF -- "$2" "$out/$1.log"; then
        echo "scanout: pass: $3"
    else
        echo "scanout: FAIL: $3" >&2
        sed 's/^/    | /' "$out/$1.log" >&2
        fail=1
    fi
}

check_status()
{
    want=$2
    got=$(cat "$out/$1.status")
    if [ "$got" = "$want" ]; then
        echo "scanout: pass: $1 exit $want"
    else
        echo "scanout: FAIL: $1 exit $got, wanted $want" >&2
        sed 's/^/    | /' "$out/$1.log" >&2
        fail=1
    fi
}

check_absent()
{
    if grep -qF -- "$2" "$out/$1.log"; then
        echo "scanout: FAIL: $3" >&2
        grep -F -- "$2" "$out/$1.log" | sed 's/^/    | /' >&2
        fail=1
    else
        echo "scanout: pass: $3"
    fi
}

# run() swallows the status, so re-run the status-sensitive cases through this.
status_of()
{
    name=$1
    shift
    envs=
    while [ "$1" != "--" ]; do
        envs="$envs $1"
        shift
    done
    shift
    status=0
    # shellcheck disable=SC2086
    env LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" $envs \
        "$out/pa1qscan" "$@" > "$out/$name.log" 2>&1 || status=$?
    echo "$status" > "$out/$name.status"
}

echo "scanout: --- the card answers, the panel is on"
status_of query FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous --
check_status query 0
check query "connector 68 DSI-1 connected mode 1080x2340@120" "query: DSI connector and mode"
check query "connector ids: 68 39" "query: every connector id is listed"
check query "connector 39 DP-1 disconnected" "query: the idle connector is reported"
check query "panel connector 68 on crtc 203, fb 394, mode 1080x2340" "query: live crtc and fb"
check query "dma-buf heaps:" "query: heaps are listed"
check query "qcom,display" "query: qcom,display is listed"
check query "2 crtcs, 2 connectors, 1 encoders, 0x0..20480x8640" \
    "query: resources line"
check_absent query "Bad address" "query: the reply struct is cleared before the second call"
check_absent query "SET_MASTER taken" "query: no master is taken"
status_of noconn FAKE_DRM_MODE=noconn FAKE_DRM_PAGES=contiguous --
check_status noconn 0
check noconn "connector ids: (none)" "noconn: a zero-connector card prints (none)"
check noconn "no connector bound" "noconn: no connector bound is reported"
status_of noconnplan FAKE_DRM_MODE=noconn FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/noconnplan.txt"
check_status noconnplan 1
check noconnplan "no connector bound, nothing to record" "noconnplan: a connectorless plan is refused, not written unwinnable"
check_absent noconnplan "plan written to" "noconnplan: no success line for the refused plan"

echo "scanout: --- the plane list is readable without master"
status_of planes FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --planes
check_status planes 0
check planes "2 planes, 2 crtcs" "planes: the list is read"
check planes "crtc ids: 203 70" "planes: every crtc id is listed"
check planes "crtc[0] 203: fb 394, mode 1080x2340@120" \
    "planes: the live CRTC and its fb are reported"
check planes "crtc[1] 70: fb 0, mode invalid" \
    "planes: the idle CRTC answers mode_valid=0, not GETCRTC ENOENT"
check_absent planes "GETCRTC:" "planes: no advertised CRTC fails lookup"
check planes "connector 68: DSI-1, encoder 66, 1 possible encoders" \
    "planes: the panel's encoder is reported"
check planes "encoder 66: crtc 203, possible_crtcs 0x1" \
    "planes: the encoder's CRTC mask is decoded"
check planes "plane 138: possible crtc ids 203" \
    "planes: the plane mask is decoded to CRTC ids"
check planes "plane 138: possible_crtcs 0x1, crtc 203, fb 394, 2 formats" \
    "planes: the bound primary plane and its fb are reported"
check planes "plane 138: type 1 (primary), IN_FORMATS 300" \
    "planes: the primary type and blob are read"
check planes "plane 138: formats 34325258 34325241" \
    "planes: XRGB8888 and ARGB8888 are listed"
check planes "plane 139: possible_crtcs 0x1, crtc 0, fb 0, 1 formats" \
    "planes: overlay plane unbound"
check planes "connector 39: DP-1, encoder 0, 0 possible encoders" \
    "planes: the idle connector reports its real (zero) encoder count"
check_absent planes "SET_MASTER taken" "planes: no master is taken"
status_of planezero FAKE_DRM_MODE=planezero FAKE_DRM_PAGES=contiguous -- --planes
check_status planezero 0
check planezero "plane 139: possible_crtcs 0," "planezero: a plane possible on no CRTC prints 0"
check_absent planezero "plane 139: possible crtc ids" "planezero: no ids decoded from an empty mask"
check planezero "plane 138: possible crtc ids 203" "planezero: the primary plane still decodes"

echo "scanout: --- SDE marks every plane overlay, so the bound plane is used"
status_of sdeplanes FAKE_DRM_MODE=sde FAKE_DRM_PAGES=contiguous -- --planes
check_status sdeplanes 0
check sdeplanes "12 planes, 8 crtcs" "sdeplanes: the phone's plane count"
check sdeplanes "crtc[0] 203: fb 0, mode 1080x2340@120" \
    "sdeplanes: GETCRTC reports fb 0 while scanning"
check sdeplanes "connector 68: DSI-1, encoder 67, 1 possible encoders" \
    "sdeplanes: the panel's encoder"
check sdeplanes "plane 154: possible_crtcs 0xff, crtc 203, fb 399, 40 formats" \
    "sdeplanes: the scanning plane and its fb"
check sdeplanes "plane 154: type 0 (overlay)" \
    "sdeplanes: no plane is marked primary (type 0 is overlay, not unknown)"
check sdeplanes "encoder 67: crtc 203, possible_crtcs 0xff, possible_clones 0x7" \
    "sdeplanes: DSI encoder mask and clones"
check sdeplanes "crtc[4] 320: fb 396, mode invalid" \
    "sdeplanes: crtc[4] recorded fb"
check sdeplanes "plane 158: possible_crtcs 0xff, crtc 203, fb 399, 40 formats" \
    "sdeplanes: second scanning plane"
check sdeplanes "connector 33: Virtual-1, encoder 32, 1 possible encoders" \
    "sdeplanes: first Virtual connector named"
check sdeplanes "connector 65: Virtual-2, encoder 64, 1 possible encoders" \
    "sdeplanes: second Virtual connector named"
check sdeplanes "crtc[6] 346: fb 400, mode invalid" \
    "sdeplanes: crtc[6] recorded fb"
status_of sdeplan FAKE_DRM_MODE=sde FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/sde.plan"
check_status sdeplan 0
check_absent sdeplan "SET_MASTER taken" "sdeplan: no master is taken"
check sdeplan "primary plane 154: ok (plane 154: XRGB8888 linear)" \
    "sdeplan: the bound plane's table is checked"
check sdeplan "panel connector 68 on crtc 203, fb 0, mode 1080x2340@120" \
    "sdeplan: the live CRTC still reports fb 0"

# SDE topology with no plane bound: the format is unknown, not refused. The
# plan records unknown and still replays a modeset; refusing it would leave
# the phone's own (composer-stopped) shape unusable.
status_of sdeunbound FAKE_DRM_MODE=sde-unbound FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/sde-unbound.plan"
check_status sdeunbound 0
check sdeunbound "primary plane 0: unknown (crtc 203: no plane is marked primary and none is bound)" \
    "sdeunbound: no bound plane is unknown, not a refusal"
status_of sdeunboundreplay FAKE_DRM_MODE=sde-unbound FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/sde-unbound.plan" --seconds 0
check_status sdeunboundreplay 0
check sdeunboundreplay "painted 0000ff into fb" "sdeunboundreplay: an unknown-format plan still modesets"

echo "scanout: --- a dumb buffer is linear but scattered"
status_of dumb FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=scattered -- --paint 0000ff
check_status dumb 0
check dumb "painted 0000ff into fb 500, 1080x2340 pitch 4352" "dumb: painted its own buffer (pitch is dumb.pitch, aligned)"
check dumb "fake-drm: SETCRTC fb 500 conn 68 conn_count 1" "dumb: SETCRTC carries fb 500, connector 68, count 1"
check dumb "NOT contiguous" "dumb: reports the scatter"
check dumb "2 runs (NOT contiguous)" "dumb: plural runs"
status_of swapfirst FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=swapfirst -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status swapfirst 0
check swapfirst "pages 2486 of 2487 readable; contiguity not proven" "swapfirst: a swapped first page is not readable"
status_of padmaxheap FAKE_DRM_MODE=dsi FAKE_DRM_PA=0xfffffffffffff000 FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status padmaxheap 0
check padmaxheap "pages 2486 of 2487 readable; contiguity not proven" "padmaxheap: the last page at the wrap edge is not readable"
check_absent padmaxheap "jump with --fb" "padmaxheap: no --fb advice on unproven contiguity"
check_absent swapfirst "jump with --fb" "swapfirst: no jump line without proven contiguity"
check dumb "not one physical run" "dumb: tells the caller XNU cannot use it"
check dumb "pa1qscan --list-heaps" "dumb: points at the heap path"

echo "scanout: --- a heap buffer is one run, so it is usable"
status_of heap FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status heap 0
check heap "10183680 bytes, 1088x2340 pitch 4352" "heap: composer geometry"
check heap "(contiguous)" "heap: one physical run"
status_of paintcolor FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 00ff00 --heap qcom,display --seconds 0
check_status paintcolor 0
check paintcolor "painted 00ff00 into fb 501" "paintcolor: the caller's colour is what paints"
status_of crtc0paint FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --crtc 0 --seconds 0
check_status crtc0paint 0
check crtc0paint "painted 0000ff into fb 501" "crtc0paint: a single-digit --crtc 0 still picks the panel"
status_of crtcXpaint FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --crtc 0Xcb --seconds 0
check_status crtcXpaint 0
check crtcXpaint "using crtc 203 as asked" "crtcXpaint: an uppercase-X hex crtc is accepted"
check crtcXpaint "painted 0000ff into fb 501" "crtcXpaint: the asked crtc paints"
check heap "jump with --fb 0x90000000 --fb-row 4352 --fb-width 1088 --fb-height 2340" \
    "heap: the exact pa1qgo arguments"
# The live-mapping line names the same held buffer: its --fb-width is
# the surface width (1088), not the mode hdisplay (1080).
if ! grep "^pa1qscan: live mapping" "$out/heap.log" | grep -qF -- "--fb-width 1088 --fb-height 2340"; then
    echo "scanout: FAIL: heap: live mapping width disagrees with the jump line" >&2
    fail=1
else
    echo "scanout: pass: heap: live mapping width matches the buffer"
fi
check heap "showing for 0 s" "heap: the timed path runs"
check heap "the CRTC is released" "heap: says how to get the display back"
check heap "SET_MASTER taken" "heap: master is taken before SETCRTC (fake enforces it)"
check heap "fake-drm: SETCRTC fb 501 conn 68 conn_count 1" "heap: SETCRTC carries fb 501, connector 68, count 1"

echo "scanout: --- a different base address comes back"
status_of base FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_DRM_PA=0x80000000 -- \
    --paint 0000ff --heap system --seconds 0
check_status base 0
check base "jump with --fb 0x80000000 --fb-row 4352" "base: the PA is the one the heap gave"
status_of badbase FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_DRM_PA=garbage -- \
    --paint 0000ff --heap system --seconds 0
check_status badbase 97
check badbase "FAKE_DRM_PA is not a number" "badbase: a garbage PA is refused, not served as 0"
status_of octbase FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_DRM_PA=010000000 -- \
    --paint 0000ff --heap system --seconds 0
check_status octbase 97
check octbase "FAKE_DRM_PA is not a number" "octbase: a leading-zero PA is refused, not read as octal"
# An unknown knob value used to fall through every branch and run the default
# scenario, so a typo proved a run nobody asked for. Refuse like FAKE_DRM_PA.
status_of badmode FAKE_DRM_MODE=typo FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap system --seconds 0
check_status badmode 97
check badmode "FAKE_DRM_MODE is not a known mode" "badmode: an unknown mode is refused, not served as dsi"
status_of badpages FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=typo -- \
    --paint 0000ff --heap system --seconds 0
check_status badpages 97
check badpages "FAKE_DRM_PAGES is not a known layout" "badpages: an unknown layout is refused, not served as contiguous"
status_of badrefresh FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_DRM_REFRESH=90 -- \
    --paint 0000ff --heap system --seconds 0
check_status badrefresh 97
check badrefresh "FAKE_DRM_REFRESH is not 60 or 120" "badrefresh: an unknown refresh is refused, not served as 120"

echo "scanout: --- a heap that does not exist"
status_of noheap FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap nope
check_status noheap 1
check noheap "nope: No such file or directory" "noheap: names the missing heap"

echo "scanout: --- SurfaceFlinger still holds master"
status_of busy FAKE_DRM_MODE=nomaster FAKE_DRM_PAGES=contiguous -- --paint 0000ff
check_status busy 2
check busy "SET_MASTER: Device or resource busy" "busy: the ioctl error is reported"
check busy "another process holds DRM master" "busy: names the real problem"
check busy "setprop ctl.stop vendor.qti.hardware.display.composer" "busy: names the composer service"
status_of busyhold FAKE_DRM_MODE=nomaster FAKE_DRM_PAGES=contiguous -- --paint 0000ff --hold
check_status busyhold 2
check busyhold "pa1qscan --paint 0000ff --hold" "busyhold: the retry advice carries the caller's --hold"
status_of eacces FAKE_DRM_MODE=setmaster-eacces FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status eacces 2
check eacces "SET_MASTER: Permission denied" "eacces: a non-busy master failure is reported plainly"
check_absent eacces "another process holds DRM master" "eacces: no busy advice for a permission failure"
check_absent eacces "setprop ctl.stop" "eacces: no composer advice for a permission failure"

echo "scanout: --- the PFN is hidden"
status_of hidden FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=hidden -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status hidden 0
check hidden "PFNs hidden" "hidden: pagemap is explained"
check hidden "cannot read the physical address" "hidden: refuses to invent one"
check_absent hidden "jump with --fb" "hidden: no --fb base is invented from unreadable pages"

# Half the PFNs hidden: contiguity is unproven even though the visible half
# is one run. The visible!=total refusal must fire, not a --fb suggestion
# built from the visible half.
status_of partial FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=partial -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status partial 0
check partial "readable; contiguity not proven" "partial: half-hidden PFNs refuse the jump address"
check partial "pages 1244 of 2487 readable; contiguity not proven" "partial: exactly the first half is hidden"
check partial "not one physical run" "partial: tells the caller the address is unproven"
check_absent partial "jump with --fb" "partial: no --fb base is invented from half the pages"

echo "scanout: --- the CRTC refuses a linear primary plane"
status_of setcrtc FAKE_DRM_MODE=setcrtc-fail FAKE_DRM_PAGES=contiguous -- --paint 0000ff
check_status setcrtc 1
check setcrtc "SETCRTC: Invalid argument" "setcrtc: the ioctl error is reported"
check setcrtc "pa1qscan: the CRTC refused a linear primary plane at this mode; the screen was not changed" "setcrtc: the refusal is named exactly"
status_of setcrteacces FAKE_DRM_MODE=setcrtc-eacces FAKE_DRM_PAGES=contiguous -- --paint 0000ff
check_status setcrteacces 1
check setcrteacces "SETCRTC: Permission denied" "setcrteacces: a non-EINVAL SETCRTC error is reported as itself"
check_absent setcrteacces "refused a linear primary plane" "setcrteacces: only EINVAL gets the linear-plane refusal"

echo "scanout: --- no connector, but a CRTC that is still scanning"
status_of none FAKE_DRM_MODE=none FAKE_DRM_PAGES=contiguous --
check_status none 1
check none "connector 68 DSI-1 disconnected" "none: the panel reads disconnected"
check none "no CRTC with a valid mode" "none: nothing to take"

echo "scanout: --- the connector reads unknown without master"
status_of unknown FAKE_DRM_MODE=unknown FAKE_DRM_PAGES=contiguous --
check_status unknown 0
check unknown "panel connector 68 on crtc 203" "unknown: an unknown status is still tried"
check unknown "connector 68 DSI-1 unknown mode 1080x2340@120" "unknown: the connector line reads unknown exactly"

echo "scanout: --- connected but not bound to an encoder"
status_of noenc FAKE_DRM_MODE=noenc FAKE_DRM_PAGES=contiguous --
check_status noenc 0
check noenc "panel connector 68 on crtc 203, fb 394" "noenc: the live CRTC is used and the panel attached"
status_of noencpaint FAKE_DRM_MODE=noenc FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status noencpaint 0
check noencpaint "painted 0000ff into fb 501" "noenc: the modeset still goes through"

echo "scanout: --- a CRTC with no mode"
status_of nomode FAKE_DRM_MODE=nomode FAKE_DRM_PAGES=contiguous -- --paint 0000ff
check_status nomode 1
check nomode "no CRTC with a valid mode" "nomode: a CRTC without a mode is refused"
check nomode "connector 68 DSI-1 connected" "nomode: connectors are still reported on the refusal"
check nomode "connector 39 DP-1 disconnected" "nomode: every connector is reported on the refusal"
check_absent nomode "asked for crtc" "nomode: no asked-for line without --crtc"
status_of nodsi70 FAKE_DRM_MODE=nodsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --crtc 70 --seconds 0
check_status nodsi70 1
check nodsi70 "asked for crtc 70" "nodsi70: the asked crtc is named on the refusal"
check nodsi70 "no CRTC with a valid mode" "nodsi70: an asked crtc with no mode refuses cleanly"
check_absent nodsi70 "painted" "nodsi70: nothing painted"

echo "scanout: --- the composer is stopped, so the CRTC is off but the panel is not"
status_of crtcoffquery FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous --
check_status crtcoffquery 0
check crtcoffquery "panel connector 68 on crtc 203, fb 0, mode 1080x2340@120 (1080x2340x120xcmdHS) (crtc off; the panel's mode would be programmed)" \
    "crtcoff: the query borrows the panel's mode"
status_of crtcoff FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status crtcoff 0
check crtcoff "crtc 203 is off; programming the panel's mode 1080x2340@120" \
    "crtcoff: says the CRTC was off"
check crtcoff "painted 0000ff into fb 501" "crtcoff: the modeset went through"
check crtcoff "(contiguous)" "crtcoff: the buffer is still usable"

echo "scanout: --- the composer stopped, so the connector is unbound"
status_of unboundquery FAKE_DRM_MODE=unbound FAKE_DRM_PAGES=contiguous --
check_status unboundquery 0
check unboundquery "panel connector 68 on crtc 203, fb 0, mode 1080x2340@120 (1080x2340x120xcmdHS) (crtc off; the panel's mode would be programmed)" \
    "unbound: the CRTC comes from the possible-encoder mask"
status_of unbound FAKE_DRM_MODE=unbound FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status unbound 0
check unbound "crtc 203 is off; programming the panel's mode 1080x2340@120" \
    "unbound: borrows the panel's mode"
check unbound "(contiguous)" "unbound: the buffer is usable"

echo "scanout: --- --crtc pins the CRTC"
status_of crtcarg FAKE_DRM_MODE=unbound FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --crtc 203 --seconds 0
check_status crtcarg 0
check crtcarg "using crtc 203 as asked" "crtcarg: the override is used"
check crtcarg "painted 0000ff into fb 501" "crtcarg: the modeset went through"

echo "scanout: --- --crtc with an id that does not exist"
status_of badcrtc FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --crtc 999
check_status badcrtc 1
check badcrtc "asked for crtc 999" "badcrtc: says what was asked for"
check badcrtc "no CRTC with a valid mode" "badcrtc: refuses"

echo "scanout: --- no connector to attach to a live CRTC"
status_of noconn FAKE_DRM_MODE=nodsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display
check_status noconn 1
check noconn "no connector to attach" "noconn: refuses a modeset without a connector"

echo "scanout: --- the primary plane's format table"
status_of fmtok FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --paint 0000ff
check_status fmtok 0
check fmtok "primary plane 138: ok (plane 138: XRGB8888 linear)" \
    "fmtok: the plane's own table accepts the buffer"
status_of nofmt FAKE_DRM_MODE=nofmt FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display
check_status nofmt 1
check nofmt "does not list XRGB8888" "nofmt: the format is refused before SETCRTC"
check nofmt "primary plane 138: XRGB8888 not listed (plane 138 does not list XRGB8888)" "nofmt: the refusal line is exact"
check nofmt "refusing the modeset" "nofmt: says why it stopped"
status_of nomod FAKE_DRM_MODE=nomod FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display
check_status nomod 1
check nomod "does not list XRGB8888 linear" "nomod: the linear modifier is refused"
check nomod "primary plane 138: linear modifier not listed (plane 138 does not list XRGB8888 linear)" "nomod: the refusal line is exact"
status_of noblob FAKE_DRM_MODE=noblob FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status noblob 0
check noblob "has no IN_FORMATS" "noblob: a plane with no table is still tried"
check noblob "painted 0000ff into fb 501" "noblob: the modeset goes through"

echo "scanout: --- a plan recorded while the display still runs"
status_of planq FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/plan.txt"
check_status planq 0
check planq "primary plane 138: ok" "plan: the live plane is checked"
check planq "plan written to $out/plan.txt" "plan: written"
sed 's/^connector /connectorX/' "$out/plan.txt" > "$out/connx.txt"
status_of connxplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out/connx.txt" --seconds 0
check_status connxplan 1
check connxplan "not a plan file" "connxplan: a connectorX line poisons the plan"
check_absent connxplan "painted" "connxplan: nothing painted"
sed '/^mode /s/0$/:/' "$out/plan.txt" > "$out/hexplan.txt"
status_of hexdigitplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/hexplan.txt" --seconds 0
check_status hexdigitplan 1
check hexdigitplan "not a plan file" "hexdigitplan: a colon in the mode hex is junk, not a digit"
check_absent hexdigitplan "painted" "hexdigitplan: nothing painted"
sed '/^mode /s/00$/g0/' "$out/plan.txt" > "$out/hijunk.txt"
status_of hijunkplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/hijunk.txt" --seconds 0
check_status hijunkplan 1
check hijunkplan "not a plan file" "hijunkplan: junk in the high nibble is junk, not a digit"
check_absent hijunkplan "SETCRTC: Invalid argument" "hijunkplan: junk is refused at parse, not at the ioctl"
check_absent hijunkplan "painted" "hijunkplan: nothing painted"
sed 's/^crtc 203/crtc \t203/' "$out/plan.txt" > "$out/tabplan.txt"
status_of tabplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/tabplan.txt" --seconds 0
check_status tabplan 1
check tabplan "not a plan file" "tabplan: a tab after the crtc keyword is junk, not space"
check_absent tabplan "painted" "tabplan: nothing painted"
sed 's/^plane 138/planeX138/' "$out/plan.txt" > "$out/planx.txt"
status_of planx FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/planx.txt" --seconds 0
check_status planx 1
check planx "not a plan file" "planx: the plane keyword needs its space"
check_absent planx "painted" "planx: nothing painted"
grep -v '^detail ' "$out/plan.txt" | sed 's/^format 0$/format 1/' > "$out/nodetail.txt"
status_of nodetailplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/nodetail.txt" --seconds 0
check_status nodetailplan 1
check nodetailplan "the plan says this modeset cannot work: no detail recorded" "nodetailplan: a refused format with no detail line still reports"
status_of badplanpath FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --query --plan "$out/no-dir/plan.txt"
check_status badplanpath 1
check badplanpath "no-dir/plan.txt: No such file or directory" "badplanpath: an unwritable plan path is reported"
check_absent badplanpath "plan written to" "badplanpath: no success line after a failed plan write"
check_absent planq "SET_MASTER taken" "planq: no master is taken"
if grep -qxF "plane 138" "$out/plan.txt" &&
    grep -qxF "format 0" "$out/plan.txt" &&
    grep -qxF "detail plane 138: XRGB8888 linear" "$out/plan.txt"; then
    echo "scanout: pass: plan: plane, format and detail round-trip in the file"
else
    echo "scanout: FAIL: plan: plane/format/detail not recorded verbatim" >&2
    sed 's/^/    | /' "$out/plan.txt" >&2
    fail=1
fi
status_of planpaint FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/plan.txt" --seconds 0
check_status planpaint 0
check planpaint "plan $out/plan.txt: crtc 203, connector 68, mode 1080x2340@120" \
    "planpaint: the recorded CRTC, connector and mode are replayed"
check planpaint "painted 0000ff into fb 501" "planpaint: the modeset goes through"
check planpaint "(contiguous)" "planpaint: the buffer is usable"

# The plan the phone wrote on 2026-11-27, replayed byte for byte. The fake's
# mode is now the recorded one (including the vfp 20 / vpw 20 that differ from
# the vendor overlay), so SETCRTC accepting it proves the recording survives
# the round trip unchanged.
echo "scanout: --- the phone's recorded plan replays byte for byte"
phoneplan=$here/recorded/pa1q-2026-11-27.plan
status_of phoneplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$phoneplan" --seconds 0
check_status phoneplan 0
check phoneplan "crtc 203, connector 68, mode 1080x2340@120" \
    "phoneplan: the recorded ids and mode replay"
check phoneplan "painted 0000ff into fb" "phoneplan: the recorded mode reaches SETCRTC"

# The panel is LTPS, and the refresh rate is not fixed: the same phone was
# recorded at 60 Hz minutes later, with a different clock, vtotal, vfp, type
# and name. Both snapshots must replay byte for byte; SETCRTC's memcmp is what
# proves it.
echo "scanout: --- the 60 Hz recording replays too"
phoneplan60=$here/recorded/pa1q-2026-11-27-60hz.plan
status_of phoneplan60 FAKE_DRM_MODE=crtc-off FAKE_DRM_REFRESH=60 FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$phoneplan60" --seconds 0
check_status phoneplan60 0
check phoneplan60 "crtc 203, connector 68, mode 1080x2340@60" \
    "phoneplan60: the 60 Hz snapshot replays"
check phoneplan60 "painted 0000ff into fb" \
    "phoneplan60: SETCRTC accepted the 60 Hz mode"
status_of badplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out/nope.txt"
check_status badplan 1
check badplan "No such file or directory" "badplan: a missing plan is reported"
status_of nomodplan FAKE_DRM_MODE=nomod FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/nomod.txt"
check_status nomodplan 0
check nomodplan "the modeset would be refused" "nomodplan: the plan records the refusal"
# The recorded mode line is lowercase hex (%02x): the replay parser
# accepts either case, but the recorded-plan format is pinned bytewise.
if grep -qE '^mode [0-9a-f]+$' "$out/nomod.txt"; then
    echo "scanout: pass: nomodplan: mode line is lowercase hex"
else
    echo "scanout: FAIL: nomodplan: mode line is not lowercase hex" >&2
    fail=1
fi
status_of nomodreplay FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/nomod.txt"
check_status nomodreplay 1
check nomodreplay "the plan says this modeset cannot work" \
    "nomodreplay: a refused plan is not replayed"

echo "scanout: --- a plan that no longer matches the card"
sed 's/^crtc 203$/crtc 999/' "$out/plan.txt" > "$out/stale.txt"
status_of staleplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/stale.txt"
check_status staleplan 1
check staleplan "no longer has that CRTC" "staleplan: a stale CRTC is named"
check staleplan "Record a new plan with --plan" "staleplan: says how to fix it"
sed 's/^connector 68$/connector 42/' "$out/plan.txt" > "$out/staleconn.txt"
status_of staleconn FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/staleconn.txt"
check_status staleconn 1
check staleconn "no longer has that connector" "staleconn: a stale connector is named"
# Round-9: plan_read is strict like plan_write: an unrecognized line or
# a bogus plane id is corruption, not commentary to skip.
cp "$out/plan.txt" "$out/bogusline.txt"
printf 'bogus\n' >> "$out/bogusline.txt"
status_of bogusline FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/bogusline.txt"
check_status bogusline 1
check bogusline "not a plan file" "bogusline: an unknown plan line is refused"
sed 's/^plane .*/plane zz/' "$out/plan.txt" > "$out/badplane.txt"
status_of badplane FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/badplane.txt"
check_status badplane 1
check badplane "not a plan file" "badplane: a bogus plane id is refused"
# A leading space is not part of a number: strtoul skips it, so "crtc  203"
# used to replay as CRTC 203 instead of refusing the corrupted plan.
sed 's/^crtc 203$/crtc  203/' "$out/plan.txt" > "$out/spacecrtc.txt"
status_of spacecrtc FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/spacecrtc.txt"
check_status spacecrtc 1
check spacecrtc "not a plan file" "spacecrtc: a leading-space CRTC is refused as malformed"
status_of spacearg FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --crtc " 203"
check_status spacearg 2
check spacearg "takes an unsigned number" "spacearg: a leading-space --crtc is refused"
status_of octarg FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --crtc 0103
check_status octarg 2
check octarg "takes an unsigned number" "octarg: a leading-zero --crtc is refused, not read as octal"
status_of hexcrtcarg FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --crtc 0xcb --seconds 0
check_status hexcrtcarg 0
check hexcrtcarg "using crtc 203 as asked" "hexcrtcarg: a 0x --crtc parses as hex"
check hexcrtcarg "painted 0000ff into fb 501" "hexcrtcarg: the modeset went through"
sed 's/^crtc 203$/crtc 0103/' "$out/plan.txt" > "$out/octcrtc.txt"
status_of octcrtc FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/octcrtc.txt"
check_status octcrtc 1
check octcrtc "not a plan file" "octcrtc: a leading-zero CRTC is refused as malformed"
# A leading '+' is strtoul-valid too, and "+0103" would slip past the
# leading-zero guard as octal: refuse the sign like the space above.
sed 's/^crtc 203$/crtc +203/' "$out/plan.txt" > "$out/pluscrtc.txt"
status_of pluscrtc FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/pluscrtc.txt"
check_status pluscrtc 1
check pluscrtc "not a plan file" "pluscrtc: a signed CRTC is refused as malformed"
status_of plusarg FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --crtc +203
check_status plusarg 2
check plusarg "takes an unsigned number" "plusarg: a signed --crtc is refused"
# A corrupt mode line after the valid one must poison the plan, not leave
# the valid prefix standing: hex_to_mode used to overwrite byte by byte
# and plan_read kept the first line's mode=1.
{ cat "$out/plan.txt"; grep '^mode ' "$out/plan.txt" | sed 's/00$/zz/'; } \
    > "$out/hybrid.txt"
status_of hybridplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/hybrid.txt"
check_status hybridplan 1
check hybridplan "not a plan file" "hybridplan: a corrupt second mode line refuses the plan"

echo "scanout: --- a plan is replayed, not rebuilt"
# One byte in the recorded mode: the tool must forward the plan's bytes, and
# the fake rejects anything that is not the mode it handed out. A pass here
# means the modeset carried the recording unchanged. The mode's trailing name
# padding is always 00, so this is the byte the test flips.
sed 's/^\(mode .*\)00$/\1ff/' "$out/plan.txt" > "$out/altered.txt"
if cmp -s "$out/altered.txt" "$out/plan.txt"; then
    echo "scanout: FAIL: could not alter the plan's mode" >&2
    fail=1
fi
status_of alteredplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/altered.txt"
check_status alteredplan 1
check alteredplan "SETCRTC: Invalid argument" \
    "alteredplan: the altered mode reaches SETCRTC verbatim"

echo "scanout: --- malformed plans"
: > "$out/empty.txt"
status_of emptyplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out/empty.txt"
check_status emptyplan 1
check emptyplan "not a plan file" "emptyplan: an empty file is refused"
# A directory opens but every read fails: that is a read error, not EOF.
status_of dirplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out"
check_status dirplan 1
check dirplan "read failed" "dirplan: a read error is refused, not read as EOF"
printf 'pa1qscan plan 1\ncrtc 203\nconnector 68\n' > "$out/nomode.txt"
status_of nomodeplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out/nomode.txt"
check_status nomodeplan 1
check nomodeplan "not a plan file" "nomodeplan: a plan without a mode is refused"
printf 'pa1qscan plan 1\ncrtc 203\nconnector 68\nplane 138\nformat 0\nmode zz\n' \
    > "$out/badmode.txt"
status_of badmodeplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out/badmode.txt"
check_status badmodeplan 1
check badmodeplan "not a plan file" "badmodeplan: a short mode is refused"
# 2^32+203 must not wrap back to crtc 203, and junk after the number must
# not parse as the number: a corrupted plan is refused, not replayed.
sed 's/^crtc 203$/crtc 4294967499/' "$out/plan.txt" > "$out/wrapplan.txt"
status_of wrapplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/wrapplan.txt" --seconds 0
check_status wrapplan 1
check wrapplan "not a plan file" "wrapplan: an id past UINT_MAX is refused, not wrapped"
sed 's/^connector 68$/connector 68x/' "$out/plan.txt" > "$out/junkplan.txt"
status_of junkplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/junkplan.txt" --seconds 0
check_status junkplan 1
check junkplan "not a plan file" "junkplan: junk after an id is refused"
# A junk digit in the recorded mode must not parse as the byte it precedes:
# sscanf "%2x" took "0g" as the 0 the valid plan carries there.
sed 's/^\(mode .*\)00$/\10g/' "$out/plan.txt" > "$out/junkmode.txt"
if cmp -s "$out/junkmode.txt" "$out/plan.txt"; then
    echo "scanout: FAIL: could not corrupt the plan's mode" >&2
    fail=1
fi
status_of junkmode FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/junkmode.txt" --seconds 0
check_status junkmode 1
check junkmode "not a plan file" "junkmode: a junk hex digit in the mode is refused"

echo "scanout: --- plan parser edges"
# Uppercase hex in the mode is a byte: 'A' and 'F' are the two boundary
# letters of hex_digit. The altered byte reaches SETCRTC, which refuses
# it; it must not make the plan unreadable.
sed '/^mode /s/00$/0A/' "$out/plan.txt" > "$out/modeua.txt"
status_of modeuaplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/modeua.txt" --seconds 0
check_status modeuaplan 1
check modeuaplan "SETCRTC: Invalid argument" \
    "modeuaplan: uppercase A in the mode hex decodes to a byte"
check_absent modeuaplan "not a plan file" "modeuaplan: uppercase A is not junk"
sed '/^mode /s/00$/0F/' "$out/plan.txt" > "$out/modeuf.txt"
status_of modeufplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/modeuf.txt" --seconds 0
check_status modeufplan 1
check modeufplan "SETCRTC: Invalid argument" \
    "modeufplan: uppercase F in the mode hex decodes to a byte"
check_absent modeufplan "not a plan file" "modeufplan: uppercase F is not junk"
# Recording over an existing file replaces it: a seeded sentinel must not
# survive, and exactly one header must remain.
printf 'SENTINEL\nSENTINEL\n' > "$out/seeded.txt"
status_of seededplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/seeded.txt"
check_status seededplan 0
if [ "$(grep -c '^pa1qscan plan 1$' "$out/seeded.txt")" = 1 ] &&
    ! grep -q '^SENTINEL$' "$out/seeded.txt"; then
    echo "scanout: pass: seededplan: --plan truncates instead of appending"
else
    echo "scanout: FAIL: seededplan: --plan truncates instead of appending" >&2
    sed 's/^/    | /' "$out/seeded.txt" >&2
    fail=1
fi
# plan_u32 reads base 0: a hex CRTC id parses, and UINT_MAX parses (then
# goes stale) instead of being refused as malformed.
sed 's/^crtc 203$/crtc 0xcb/' "$out/plan.txt" > "$out/hexcrtc.txt"
status_of hexcrtcplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/hexcrtc.txt" --seconds 0
check_status hexcrtcplan 0
check hexcrtcplan "crtc 203, connector 68" "hexcrtcplan: a hex CRTC id parses base 0"
sed 's/^crtc 203$/crtc 4294967295/' "$out/plan.txt" > "$out/maxcrtc.txt"
status_of maxcrtcplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/maxcrtc.txt" --seconds 0
check_status maxcrtcplan 1
check maxcrtcplan "no longer has that CRTC" \
    "maxcrtcplan: UINT_MAX parses then goes stale, not malformed"
check_absent maxcrtcplan "not a plan file" "maxcrtcplan: UINT_MAX is a valid id value"
# CRLF line endings: plan_read strips CR and LF, so a plan that crossed a
# DOS-edited copy still replays.
while IFS= read -r line; do printf '%s\r\n' "$line"; done \
    < "$out/plan.txt" > "$out/crlf.txt"
status_of crlfplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/crlf.txt" --seconds 0
check_status crlfplan 0
check crlfplan "painted 0000ff into fb" "crlfplan: a CRLF plan replays"
# The header is an exact string, and line prefixes are exact too: one
# changed byte in either must refuse, not prefix-match.
sed 's/^pa1qscan plan 1$/pa1qscan plan 2/' "$out/plan.txt" > "$out/plan2.txt"
status_of plan2plan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/plan2.txt" --seconds 0
check_status plan2plan 1
check plan2plan "not a plan file" "plan2plan: a plan 2 header is refused"
sed 's/^crtc /crtcX/' "$out/plan.txt" > "$out/crtcx.txt"
status_of crtcxplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/crtcx.txt" --seconds 0
check_status crtcxplan 1
check crtcxplan "not a plan file" "crtcxplan: crtcX is not the crtc prefix"
# A 96-byte detail truncates to 95 in the refusal: detail[96] holds 95
# chars plus the NUL, never 96.
xs=; i=0
while [ "$i" -lt 96 ]; do xs=${xs}d; i=$((i + 1)); done
need95=; i=0
while [ "$i" -lt 95 ]; do need95=${need95}d; i=$((i + 1)); done
sed -e 's/^format 0$/format 1/' -e "s|^detail .*|detail $xs|" \
    "$out/plan.txt" > "$out/longdetail.txt"
status_of longdetailplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/longdetail.txt" --seconds 0
check_status longdetailplan 1
check longdetailplan "the plan says this modeset cannot work: $need95" \
    "longdetailplan: a 96-char detail truncates to 95"
check_absent longdetailplan "cannot work: $xs" \
    "longdetailplan: no 96th detail char is shown"
echo "scanout: --- argument edges"
status_of minuszero FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --crtc -0
check_status minuszero 2
check minuszero "--crtc takes an unsigned number" \
    "minuszero: -0 is refused, not read as 0"
status_of cardguard FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --card
check_status cardguard 2
check cardguard "unknown argument --card" \
    "cardguard: a trailing --card with no value is unknown, not a crash"
status_of crtcguard FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --crtc
check_status crtcguard 2
check crtcguard "unknown argument --crtc" \
    "crtcguard: a trailing --crtc with no value is unknown, not a crash"
status_of secondsguard FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --seconds
check_status secondsguard 2
check secondsguard "unknown argument --seconds" \
    "secondsguard: a trailing --seconds with no value is unknown, not a crash"
status_of bigsec FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --seconds 4294967296
check_status bigsec 2
check bigsec "--seconds takes an unsigned number: 4294967296" \
    "bigsec: an oversized --seconds names --seconds itself, in full"
status_of secdef FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --heap qcom,display --paint 0000ff
check_status secdef 0
check secdef "showing for 8 s" \
    "secdef: no --seconds holds for the default 8 s"

echo "scanout: --- a plan with exactly one defect is refused as not a plan"
# Each case differs from the valid plan by one clause of plan_read's final
# gate, so deleting any one term of that gate fails exactly one case here
# (a crtc-0 plan would otherwise die later as a stale id, exit 1 either way).
sed '/^pa1qscan plan 1$/d' "$out/plan.txt" > "$out/noheader.txt"
status_of noheaderplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/noheader.txt"
check_status noheaderplan 1
check noheaderplan "not a plan file" "noheaderplan: a missing header is refused"
sed 's/^crtc 203$/crtc 0/' "$out/plan.txt" > "$out/crtc0.txt"
status_of crtc0plan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/crtc0.txt"
check_status crtc0plan 1
check crtc0plan "not a plan file" "crtc0plan: crtc 0 is refused as malformed, not stale"
sed 's/^connector 68$/connector 0/' "$out/plan.txt" > "$out/conn0.txt"
status_of conn0plan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/conn0.txt"
check_status conn0plan 1
check conn0plan "not a plan file" "conn0plan: connector 0 is refused as malformed, not stale"
sed 's/^connector 68$/connector 39/' "$out/plan.txt" > "$out/connlast.txt"
status_of connlastplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/connlast.txt" --seconds 0
check_status connlastplan 0
check connlastplan "crtc 203, connector 39, mode 1080x2340@120" "connlastplan: the last connector in the list is found"
check connlastplan "painted 0000ff into fb 501" "connlastplan: the modeset goes through"
{ printf 'mode zz\n'; cat "$out/plan.txt"; } > "$out/prependmode.txt"
status_of prependplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/prependmode.txt"
check_status prependplan 1
check prependplan "not a plan file" "prependplan: a corrupt mode before the valid one poisons the plan"
sed 's/^format 0$/format 1/' "$out/plan.txt" > "$out/format1.txt"
status_of format1plan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/format1.txt"
check_status format1plan 1
check format1plan "the plan says this modeset cannot work" "format1plan: a FORMAT_NOT_LISTED plan is not replayed"
sed 's/^format 0$/format 4/' "$out/plan.txt" > "$out/format4.txt"
status_of format4plan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/format4.txt" --seconds 0
check_status format4plan 0
check format4plan "painted 0000ff into fb 501" "format4plan: an out-of-range format clamps to unknown and still paints"
check_absent format4plan "the plan says this modeset cannot work" "format4plan: unknown is not a refusal"
sed 's/^plane 138$/plane -0/' "$out/plan.txt" > "$out/plan-minus0.txt"
status_of planminus0 FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out/plan-minus0.txt" --seconds 0
check_status planminus0 1
check planminus0 "not a plan file (write one with --plan)" "planminus0: plane -0 poisons the plan"
check_absent planminus0 "painted" "planminus0: nothing painted"
status_of nofmtplan FAKE_DRM_MODE=nofmt FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/nofmt.txt"
check_status nofmtplan 0
check nofmtplan "the modeset would be refused" "nofmtplan: --plan under nofmt records the refusal"

echo "scanout: --- an implausible plan mode is refused before any surface"
# Mode hex: "mode " then 68 bytes; hdisplay is bytes 4-5 (chars 14-17).
awk '/^mode /{print substr($0,1,13) "0140" substr($0,18); next} {print}' \
    "$out/plan.txt" > "$out/bigmode.txt"
status_of bigmodeheap FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/bigmode.txt" --seconds 0
check_status bigmodeheap 1
check bigmodeheap "pa1qscan: implausible mode 16385x2340" "bigmodeheap: 16385-wide heap mode refused"
check_absent bigmodeheap "painted" "bigmodeheap: nothing painted"
awk '/^mode /{print substr($0,1,33) "0140" substr($0,38); next} {print}' \
    "$out/plan.txt" > "$out/bighei.txt"
status_of bigheiheap FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/bighei.txt" --seconds 0
check_status bigheiheap 1
check bigheiheap "pa1qscan: implausible mode 1080x16385" "bigheiheap: 16385-tall heap mode refused"
check_absent bigheiheap "painted" "bigheiheap: nothing painted"
status_of bigheidumb FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out/bighei.txt" --seconds 0
check_status bigheidumb 1
check bigheidumb "pa1qscan: implausible mode 1080x16385" "bigheidumb: 16385-tall dumb mode refused"
check_absent bigheidumb "painted" "bigheidumb: nothing painted"
awk '/^mode /{print substr($0,1,33) "0000" substr($0,38); next} {print}' \
    "$out/plan.txt" > "$out/zerohei.txt"
status_of zeroheidumb FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out/zerohei.txt" --seconds 0
check_status zeroheidumb 1
check zeroheidumb "pa1qscan: implausible mode 1080x0" "zeroheidumb: zero height is implausible on the dumb surface"
check_absent zeroheidumb "painted" "zeroheidumb: nothing painted"
status_of zeroheiheap FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/zerohei.txt" --seconds 0
check_status zeroheiheap 1
check zeroheiheap "pa1qscan: implausible mode 1080x0" "zeroheiheap: zero height is implausible on the heap surface"
check_absent zeroheiheap "painted" "zeroheiheap: nothing painted"
status_of bigmodedumb FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out/bigmode.txt" --seconds 0
check_status bigmodedumb 1
check bigmodedumb "pa1qscan: implausible mode 16385x2340" "bigmodedumb: 16385-wide dumb mode refused"
awk '/^mode /{print substr($0,1,13) "0000" substr($0,18); next} {print}' \
    "$out/plan.txt" > "$out/zeromode.txt"
status_of zeromodeheap FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/zeromode.txt" --seconds 0
check_status zeromodeheap 1
check zeromodeheap "pa1qscan: implausible mode 0x2340" "zeromodeheap: zero-width heap mode refused"
status_of zeromodedumb FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan-file "$out/zeromode.txt" --seconds 0
check_status zeromodedumb 1
check zeromodedumb "pa1qscan: implausible mode 0x2340" "zeromodedumb: zero-width dumb mode refused"
# Width 1100 aligns up to the composer geometry 1152 (1084 would align to
# 1088, the same as 1080); the heap line must show the aligned surface even
# though SETCRTC then rejects the mode bytes.
awk '/^mode /{print substr($0,1,13) "4c04" substr($0,18); next} {print}' \
    "$out/plan.txt" > "$out/wide1084.txt"
status_of wide1084 FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/wide1084.txt" --seconds 0
check_status wide1084 1
check wide1084 "1152x2340 pitch 4608" "wide1084: heap geometry aligns 1100 up to 1152x2340 pitch 4608"
awk '/^mode /{print substr($0,1,13) "0104" substr($0,18); next} {print}' \
    "$out/plan.txt" > "$out/wide1025.txt"
status_of wide1025 FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/wide1025.txt" --seconds 0
check_status wide1025 1
check wide1025 "1088x2340 pitch 4352" "wide1025: heap geometry aligns 1025 up to 1088x2340 pitch 4352"
# A mode name of only digits and separators adds no information: the plan
# line must print the numbers without a parenthetical. (SETCRTC then
# rejects the altered name; the printed line is the behaviour pinned.)
awk '/^mode /{z=""; for (i=0;i<46;i++) z=z "0"; print substr($0,1,77) "313038307832333430" z; next} {print}' \
    "$out/plan.txt" > "$out/numname.txt"
status_of numname FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/numname.txt" --seconds 0
check_status numname 1
check numname "crtc 203, connector 68, mode 1080x2340@120" "numname: the plan line prints the mode"
check_absent numname "(1080x2340)" "numname: a numeric-only name gets no parenthetical"
check numname "SETCRTC: Invalid argument" "numname: the altered mode still reaches SETCRTC"
# A 32-byte mode name with no NUL: the last byte (index 31) still adds
# info, so the parenthetical appears in full.
awk '/^mode /{z=""; for (i=0;i<31;i++) z=z "30"; print substr($0,1,77) z "5a"; next} {print}' \
    "$out/plan.txt" > "$out/name32.txt"
status_of name32 FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/name32.txt" --seconds 0
check_status name32 1
check name32 "mode 1080x2340@120 (0000000000000000000000000000000Z)" "name32: a letter at name[31] still adds info"
check_absent name32 "painted" "name32: nothing painted"

echo "scanout: --- the filling GETRESOURCES call outgrows the id arrays"
# manyids mirrors the kernel: the counting call says 2/2, the filling call
# copies 32 ids and reports the actual total, 40. Every second-call consumer
# must refuse that instead of indexing its 32-entry arrays with it.
status_of manyids FAKE_DRM_MODE=manyids FAKE_DRM_PAGES=contiguous --
check_status manyids 1
check manyids "too many resources" "manyids: query refuses the oversized second response"
status_of manyidsc2 FAKE_DRM_MODE=manyidsc2 FAKE_DRM_PAGES=contiguous --
check_status manyidsc2 1
check manyidsc2 "too many resources" "manyidsc2: query refuses the oversized second crtc total"
status_of manyidsc2direct FAKE_DRM_MODE=manyidsc2 FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status manyidsc2direct 1
check manyidsc2direct "too many connectors or crtcs" "manyidsc2direct: direct paint refuses the oversized second crtc total"
check_absent manyidsc2direct "painted" "manyidsc2direct: nothing painted"
status_of manyidsc3 FAKE_DRM_MODE=manyidsc3 FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status manyidsc3 1
check manyidsc3 "too many connectors or crtcs" "manyidsc3: direct paint refuses the oversized second connector total"
check_absent manyidsc3 "painted" "manyidsc3: nothing painted"
status_of manypaint FAKE_DRM_MODE=manyids FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/plan.txt" --seconds 0
check_status manypaint 1
check manypaint "GETRESOURCES: Argument list too long" \
    "manypaint: get_ids refuses the oversized second response"
status_of manydirect FAKE_DRM_MODE=manyids FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status manydirect 1
check manydirect "too many connectors or crtcs" \
    "manydirect: the direct path refuses the oversized second response"
status_of manyplanes FAKE_DRM_MODE=manyplanes FAKE_DRM_PAGES=contiguous -- --planes
check_status manyplanes 1
check manyplanes "GETPLANERESOURCES: Argument list too long" \
    "manyplanes: the plane list refuses the oversized second response"
status_of manyplanespaint FAKE_DRM_MODE=manyplanes FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status manyplanespaint 0
check manyplanespaint "primary plane 0: unknown (GETPLANERESOURCES: Argument list too long)" \
    "manyplanespaint: a plane-list failure under paint is unknown, not a guessed plane"
check manyplanespaint "painted 0000ff into fb 501" "manyplanespaint: the modeset goes through"
status_of planespaint FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --planes --paint 0000ff
check_status planespaint 0
check planespaint "2 planes, 2 crtcs" "planespaint: --planes wins over --paint"
check_absent planespaint "painted" "planespaint: nothing painted"
status_of firstplanes FAKE_DRM_MODE=firstplanes FAKE_DRM_PAGES=contiguous -- --planes
check_status firstplanes 1
check firstplanes "GETPLANERESOURCES: Argument list too long" \
    "firstplanes: the plane list refuses the oversized first response"

echo "scanout: --- --list-heaps"
status_of list FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --list-heaps
check_status list 0
check list "qcom,display" "list: qcom,display"
status_of listpaintplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --list-heaps --paint 0000ff --plan ignored
check_status listpaintplan 0
check listpaintplan "dma-buf heaps:" "listpaintplan: list-heaps wins over the paint+plan conflict"
check_absent listpaintplan "--plan records a plan" "listpaintplan: conflict not raised"
status_of listplanescard FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --card /nonexistent --list-heaps --planes
check_status listplanescard 0
check listplanescard "dma-buf heaps:" "listplanescard: list-heaps wins over --planes"
check_absent listplanescard " planes," "listplanescard: no plane list after list-heaps"
check list "qcom,camera" "list: qcom,camera"
check_absent list "(none)" "list: a nonempty heap dir does not print (none)"
# Every heap file is listed exactly once, as a whole word: "system" as a
# substring would also match inside "qcom,system", and duplicates would pass
# a substring check while doubling a name on the phone.
for heap_name in system qcom,system qcom,display qcom,camera; do
    heap_count=$(grep -oE "(^| )$heap_name( |\$)" "$out/list.log" | wc -l)
    heap_count=$(printf '%s' "$heap_count" | tr -d ' ')
    if [ "$heap_count" = 1 ]; then
        echo "scanout: pass: list: $heap_name listed exactly once"
    else
        echo "scanout: FAIL: list: $heap_name listed $heap_count times, wanted 1" >&2
        fail=1
    fi
done
# A heap directory that cannot be opened is an error, not an empty list:
# the tool must exit 1 and name the path, not print "(none)" and exit 0.
status_of listbad PA1Q_HEAP_DIR=/nonexistent-pa1q-heaps -- --list-heaps
check_status listbad 1
check listbad "/nonexistent-pa1q-heaps: No such file or directory" \
    "listbad: an unopenable heap dir is refused by name"
check_absent list ".hidden" "list: dotfiles are not listed as heaps"
mkdir -p "$out/emptyheaps"
status_of emptylist PA1Q_HEAP_DIR="$out/emptyheaps" -- --list-heaps
check_status emptylist 0
check emptylist "pa1qscan: dma-buf heaps: (none)" "emptylist: an empty heap dir prints (none) and passes"

echo "scanout: --- --hold keeps the buffer alive"
mkdir -p "$out/holdbacking"
LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" \
    FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous \
    FAKE_HEAP_BACKING_DIR="$out/holdbacking" \
    "$out/pa1qscan" --paint 0000ff --heap qcom,display --hold \
    > "$out/hold.log" 2>&1 &
hold_pid=$!
sleep 2
# The hold is the pause loop itself: the process must still be alive (and
# must not have run to its release line) while the operator jumps. Checking
# only the printed lines would pass a build whose pause loop was deleted.
if kill -0 "$hold_pid" 2>/dev/null; then
    echo "scanout: pass: hold: the process is still holding after 2 s"
else
    echo "scanout: FAIL: hold: the process exited instead of holding" >&2
    fail=1
fi
# The pixels themselves, read back through the fake heap backing file
# (MAP_SHARED, so the file sees the mapping writes): /proc/<pid>/mem is
# unreadable from a sibling under ptrace_scope=1. The printed "painted
# 0000ff" line comes from the argument, so only the bytes prove the fill
# loop wrote colour (first, middle and last word).
hold_line=$(grep 'live mapping pid' "$out/hold.log" || true)
hold_vapid=$(printf '%s\n' "$hold_line" | sed -n 's/.*live mapping pid \([0-9][0-9]*\) va \(0x[0-9a-f]*\).*/\1 \2/p' | head -1)
hold_pid_seen=$(printf '%s' "$hold_vapid" | cut -d' ' -f1)
hold_va=$(printf '%s' "$hold_vapid" | cut -d' ' -f2)
hold_backing="$out/holdbacking/heapbuf-$hold_pid.bin"
if [ -n "$hold_va" ] && [ "$hold_pid_seen" = "$hold_pid" ] && [ -s "$hold_backing" ]; then
    for hold_off in 0 5091840 10183676; do
        hold_skip=$(( hold_off / 4 ))
        hold_word=$(dd if="$hold_backing" bs=4 count=1 \
            skip="$hold_skip" 2>/dev/null | od -An -tx1 | tr -d ' \n')
        if [ "$hold_word" = "ff000000" ]; then
            echo "scanout: pass: hold: word at offset $hold_off is 0000ff"
        else
            echo "scanout: FAIL: hold: word at offset $hold_off is $hold_word, wanted ff000000" >&2
            fail=1
        fi
    done
else
    echo "scanout: FAIL: hold: no live mapping parsed (pid seen: $hold_pid_seen)" >&2
    fail=1
fi
check_absent hold "done; the CRTC is released" "hold: the CRTC is not released before the kill"
kill "$hold_pid" 2>/dev/null || true
wait "$hold_pid" 2>/dev/null || true
check hold "holding the scanout; run the jump now" "hold: says it is holding"
check hold "jump with --fb 0x90000000 --fb-row 4352 --fb-width 1088 --fb-height 2340" \
    "hold: the full jump line carries the surface geometry (aligned width and pitch)"
check hold "live mapping pid" "hold: names the process that holds the mapping"

echo "scanout: --- a bad argument"
status_of badarg FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --bogus
check_status badarg 2
check badarg "unknown argument --bogus" "badarg: rejected"
status_of planpaintmix FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --plan "$out/x.txt"
check_status planpaintmix 2
check planpaintmix "not used with --paint" "planpaintmix: --plan with --paint is rejected"
status_of planfilenopaint FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --plan-file "$out/plan.txt"
check_status planfilenopaint 2
check planfilenopaint "needs --paint" "planfilenopaint: --plan-file alone is rejected"
status_of crtcjunk FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --crtc 203x
check_status crtcjunk 2
check crtcjunk "takes an unsigned number" "crtcjunk: trailing junk in --crtc is refused"
status_of crtcwrap FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --crtc 4294967499
check_status crtcwrap 2
check crtcwrap "takes an unsigned number" "crtcwrap: a --crtc past UINT_MAX is refused, not wrapped"
status_of paintjunk FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --paint zz
check_status paintjunk 2
check paintjunk "takes an unsigned number" "paintjunk: a non-hex --paint is refused"
status_of secwrap FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --seconds 4294967296
check_status secwrap 2
check secwrap "takes an unsigned number" "secwrap: --seconds past UINT_MAX is refused"
status_of sec010 FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --seconds 010
check_status sec010 0
check sec010 "panel connector 68 on crtc 203" "sec010: --seconds 010 is valid base-10"
status_of cardbad FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --card /nonexistent-pa1qscan-card
check_status cardbad 1
check cardbad "pa1qscan: /nonexistent-pa1qscan-card: No such file or directory" "cardbad: a missing card is named with its errno"
status_of paintquery FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --query
check_status paintquery 0
check paintquery "panel connector 68 on crtc 203" "paintquery: --query cancels --paint and queries"
check_absent paintquery "painted" "paintquery: nothing is painted"
status_of barepaint FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --heap qcom,display --seconds 0 --paint
check_status barepaint 0
check barepaint "painted 0000ff into fb 501" "barepaint: a trailing --paint defaults to 0000ff"
status_of querybadheaps FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous \
    PA1Q_HEAP_DIR=/nonexistent-pa1q-heaps --
check_status querybadheaps 0
check querybadheaps "panel connector 68 on crtc 203" "querybadheaps: the query still answers without heaps"
check querybadheaps "/nonexistent-pa1q-heaps: No such file or directory" "querybadheaps: the advisory heap listing failure is reported"
# A full device refuses the plan write (buffered, so it surfaces at close):
# the tool must fail, not print "plan written" over a partial plan.
if [ -w /dev/full ]; then
    status_of fullplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
        --plan /dev/full
    check_status fullplan 1
    check fullplan "write failed" "fullplan: a plan write to /dev/full is refused"
else
    echo "scanout: FAIL: /dev/full not writable; the plan-write case cannot be skipped silently" >&2
    fail=1
fi
# A paint whose stdout cannot be flushed must fail before the hold sleep,
# not sleep on the pinned CRTC and exit 0 with the output lost.
if [ -w /dev/full ]; then
    fullflush_rc=0
    LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" \
        FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous \
        "$out/pa1qscan" --paint 0000ff --heap qcom,display --seconds 1 \
        > /dev/full 2>"$out/fullflush.log" || fullflush_rc=$?
    if [ "$fullflush_rc" != 1 ]; then
        echo "scanout: FAIL: fullflush exit $fullflush_rc, wanted 1" >&2
        sed 's/^/    | /' "$out/fullflush.log" >&2
        fail=1
    elif grep -qF "cannot flush the output" "$out/fullflush.log"; then
        echo "scanout: pass: fullflush: an unflushable stdout is refused before holding"
    else
        echo "scanout: FAIL: fullflush gave no flush refusal" >&2
        sed 's/^/    | /' "$out/fullflush.log" >&2
        fail=1
    fi
else
    echo "scanout: FAIL: /dev/full not writable; the flush case cannot be skipped silently" >&2
    fail=1
fi
# Round-19: --hold flush failure refuses immediately, not after holding.
if [ -w /dev/full ]; then
    holdfull_rc=0
    LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" \
        FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous \
        timeout 5 "$out/pa1qscan" --paint 0000ff --heap qcom,display --hold \
        > /dev/full 2>"$out/holdfull.log" || holdfull_rc=$?
    if [ "$holdfull_rc" != 1 ]; then
        echo "scanout: FAIL: holdfull exit $holdfull_rc, wanted 1" >&2
        sed 's/^/    | /' "$out/holdfull.log" >&2
        fail=1
    elif grep -qF "cannot flush the jump instructions" "$out/holdfull.log"; then
        echo "scanout: pass: holdfull: an unflushable hold stdout is refused at once"
    else
        echo "scanout: FAIL: holdfull gave no flush refusal" >&2
        sed 's/^/    | /' "$out/holdfull.log" >&2
        fail=1
    fi
else
    echo "scanout: FAIL: /dev/full not writable; the hold case cannot be skipped silently" >&2
    fail=1
fi

# Round-20: the heap fd closes before the hold, so a held paint
# does not keep the heap file open.
LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" \
    FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous \
    "$out/pa1qscan" --paint 0000ff --heap qcom,display --hold \
    >"$out/heapclose.log" 2>&1 &
heapclose_pid=$!
sleep 1
if [ -d "/proc/$heapclose_pid/fd" ] && \
   ls -l "/proc/$heapclose_pid/fd" 2>/dev/null | grep -qF "qcom,display"; then
    echo "scanout: FAIL: heapclose: the heap fd stays open during the hold" >&2
    fail=1
else
    echo "scanout: pass: heapclose: the heap fd is closed before holding"
fi
kill "$heapclose_pid" 2>/dev/null || true
wait "$heapclose_pid" 2>/dev/null || true
check heapclose "painted 0000ff into fb 501" "heapclose: the held paint was painted before holding"

echo "scanout: --- IN_FORMATS blob guards"
# A blob that lists only ARGB8888, or XRGB8888 under a nonlinear modifier,
# refuses the modeset; an unreadable blob (bad version, wild offset, short)
# is unknown and still tried; an oversized or shrinking blob is named.
for blobmode in blobargb blobnonlinear blobwrap blob64x; do
    status_of "$blobmode" FAKE_DRM_MODE=$blobmode FAKE_DRM_PAGES=contiguous -- \
        --paint 0000ff --heap qcom,display --seconds 0
    check_status "$blobmode" 1
    check "$blobmode" "primary plane 138: linear modifier not listed (plane 138 does not list XRGB8888 linear)" "$blobmode: refused before SETCRTC"
    check_absent "$blobmode" "painted" "$blobmode: nothing painted"
done
status_of blobloopx FAKE_DRM_MODE=blobloopx FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status blobloopx 1
check blobloopx "plane 138 does not list XRGB8888 linear" "blobloopx: formats past the count are not searched"
check_absent blobloopx "painted" "blobloopx: nothing painted"
for blobmode in blobbadver blobbadoff blobshort; do
    status_of "$blobmode" FAKE_DRM_MODE=$blobmode FAKE_DRM_PAGES=contiguous -- \
        --paint 0000ff --heap qcom,display --seconds 0
    check_status "$blobmode" 0
    check "$blobmode" "primary plane 138: unknown (plane 138 IN_FORMATS is unreadable)" "$blobmode: unreadable blob is unknown, tried anyway"
    check "$blobmode" "painted 0000ff into fb 501" "$blobmode: the modeset goes through"
done
status_of blobbig FAKE_DRM_MODE=blobbig FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status blobbig 0
check blobbig "IN_FORMATS blob is 70000 bytes" "blobbig: the oversized blob is named"
check blobbig "painted 0000ff into fb 501" "blobbig: the modeset goes through"
status_of blobshrink FAKE_DRM_MODE=blobshrink FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status blobshrink 0
check blobshrink "GETPROPBLOB data came back 40 of 64 bytes" "blobshrink: the short second reply is named"
check blobshrink "painted 0000ff into fb 501" "blobshrink: the modeset goes through"

echo "scanout: --- plane selection precedence, mask and format count"
status_of primaryfirst FAKE_DRM_MODE=primaryfirst FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status primaryfirst 1
check primaryfirst "primary plane 138: linear modifier not listed (plane 138 does not list XRGB8888 linear)" "primaryfirst: the primary-typed plane wins over the bound one"
check_absent primaryfirst "painted" "primaryfirst: nothing painted"
status_of wrongmask FAKE_DRM_MODE=wrongmask FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status wrongmask 0
check wrongmask "primary plane 0: unknown (crtc 203: no plane is marked primary and none is bound)" "wrongmask: planes possible only on another CRTC are invisible"
check wrongmask "painted 0000ff into fb 501" "wrongmask: the modeset goes through"
status_of maskswap FAKE_DRM_MODE=maskswap FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/maskswap.txt"
check_status maskswap 0
check maskswap "primary plane 138: ok" "maskswap: the plane follows its crtc to index 1"
check maskswap "plan written to" "maskswap: the plan is written"
status_of manyfmts FAKE_DRM_MODE=manyfmts FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status manyfmts 0
check manyfmts "primary plane 138: ok (plane 138: XRGB8888 linear)" "manyfmts: a 65-format list is sized exactly and XRGB8888 at index 64 is found"
check_absent manyfmts "lists over 64 formats" "manyfmts: no over-64 unknown once the buffer is sized from the first call"
check manyfmts "painted 0000ff into fb 501" "manyfmts: the modeset goes through"
status_of manyfmtsplanes FAKE_DRM_MODE=manyfmts FAKE_DRM_PAGES=contiguous -- --planes
check_status manyfmtsplanes 0
check manyfmtsplanes "plane 138: possible_crtcs 0x1, crtc 203, fb 394, 65 formats" "manyfmtsplanes: 65 formats reported"
if [ "$(awk '/plane 138: formats/{print NF}' "$out/manyfmtsplanes.log")" = 69 ]; then
    echo "scanout: pass: manyfmtsplanes: all 65 formats listed"
else
    echo "scanout: FAIL: manyfmtsplanes: all 65 formats listed" >&2
    sed 's/^/    | /' "$out/manyfmtsplanes.log" >&2
    fail=1
fi
status_of fmt64 FAKE_DRM_MODE=fmt64 FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status fmt64 1
check fmt64 "primary plane 138: XRGB8888 not listed (plane 138 does not list XRGB8888)" "fmt64: exactly 64 formats without XRGB is a refusal"
check_absent fmt64 "painted" "fmt64: nothing painted"
status_of fmt64planes FAKE_DRM_MODE=fmt64 FAKE_DRM_PAGES=contiguous -- --planes
check_status fmt64planes 0
check fmt64planes "64 formats" "fmt64planes: exactly 64 formats are counted"
check_absent fmt64planes "34325241 ..." "fmt64planes: exactly 64 formats take no ellipsis"
status_of type3plane FAKE_DRM_MODE=type3plane FAKE_DRM_PAGES=contiguous -- --planes
check_status type3plane 0
check type3plane "plane 139: type 3 (?), IN_FORMATS 0" "type3plane: an out-of-enum plane type prints the ? fallback"

echo "scanout: --- panel picking among distractors"
for virtmode in virtfirst virtfirst2; do
    status_of "$virtmode" FAKE_DRM_MODE=$virtmode FAKE_DRM_PAGES=contiguous --
    check_status "$virtmode" 0
    check "$virtmode" "panel connector 68 on crtc 203, fb 0, mode 1080x2340@120 (1080x2340x120xcmdHS) (crtc off; the panel's mode would be programmed)" "$virtmode: the DSI panel wins and borrows its mode"
done
status_of noenc2 FAKE_DRM_MODE=noenc2 FAKE_DRM_PAGES=contiguous --
check_status noenc2 0
check noenc2 "panel connector 68 on crtc 203, fb 394, mode 1080x2340@120" "noenc2: the live CRTC is found past the idle one"
check_absent noenc2 "(crtc off;" "noenc2: the live mode is used, not borrowed"
# Direct heap paint with the panel CRTC last in the resource list: the
# index search must include the final entry, not skip it.
status_of noenc2heap FAKE_DRM_MODE=noenc2 FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status noenc2heap 0
check noenc2heap "(contiguous)" "noenc2heap: paint accepts the last-listed CRTC"
status_of noenc2plan FAKE_DRM_MODE=noenc2 FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/noenc2plan.txt"
check_status noenc2plan 0
check noenc2plan "plan written to" "noenc2plan: query finds the last-listed CRTC for a plan"
check_absent noenc2plan "not in the resource list" "noenc2plan: no false refusal for the last entry"
status_of noenc2replay FAKE_DRM_MODE=noenc2 FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/plan.txt" --seconds 0
check_status noenc2replay 0
check noenc2replay "painted 0000ff into fb 501" "noenc2replay: replay finds the last-listed CRTC"
status_of threemodes FAKE_DRM_MODE=threemodes FAKE_DRM_PAGES=contiguous --
check_status threemodes 0
check threemodes "connector 68 DSI-1 connected mode 1080x2340@120 (1080x2340x120xcmdHS) (+2)" "threemodes: two further modes are counted"
status_of twomodes FAKE_DRM_MODE=twomodes FAKE_DRM_PAGES=contiguous --
check_status twomodes 0
check twomodes "connector 68 DSI-1 connected mode 1080x2340@120 (1080x2340x120xcmdHS) (+1)" "twomodes: one further mode is counted"

echo "scanout: --- --planes per-item failures are reported, not fatal"
status_of badcrtc FAKE_DRM_MODE=badcrtc FAKE_DRM_PAGES=contiguous -- --planes
check_status badcrtc 0
check badcrtc "crtc[2] 999: GETCRTC: No such file or directory" "badcrtc: a bogus CRTC id is reported in place"
status_of badconn FAKE_DRM_MODE=badconn FAKE_DRM_PAGES=contiguous -- --planes
check_status badconn 0
check badconn "connector 999: GETCONNECTOR: No such file or directory" "badconn: a bogus connector id is reported in place"
status_of badconnq FAKE_DRM_MODE=badconn FAKE_DRM_PAGES=contiguous --
check_status badconnq 0
check badconnq "connector 999 ?-0 unknown" "badconnq: the query line carries the bogus id"
check_absent badconnq "mode 0x0@0" "badconnq: a connector with no modes prints no mode"
status_of badprop FAKE_DRM_MODE=badprop FAKE_DRM_PAGES=contiguous -- --planes
check_status badprop 0
check badprop "plane 138: type 1 (primary), IN_FORMATS 300, a property name was unreadable" "badprop: an unknown property id marks the plane"
status_of manyprops FAKE_DRM_MODE=manyprops FAKE_DRM_PAGES=contiguous -- --planes
check_status manyprops 0
check manyprops "plane 138: 65 properties (cap 64)" "manyprops: the over-cap count is reported"
status_of manyenc FAKE_DRM_MODE=manyenc FAKE_DRM_PAGES=contiguous -- --planes
check_status manyenc 0
check manyenc "connector 68: DSI-1, encoder 66, 8 possible encoders" "manyenc: 12 reported encoders are clamped to the 8-entry array"
enc_lines=$(grep -c '^pa1qscan:   encoder ' "$out/manyenc.log" || true)
if [ "$enc_lines" = 8 ]; then
    echo "scanout: pass: manyenc: exactly 8 encoder lines printed"
else
    echo "scanout: FAIL: manyenc: $enc_lines encoder lines, wanted 8" >&2
    fail=1
fi

echo "scanout: --- pagemap edges"
status_of hugefirst FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=hugefirst -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status hugefirst 0
check hugefirst "contiguity not proven" "hugefirst: a PFN past the byte range is not a base"
check_absent hugefirst "jump with --fb" "hugefirst: no --fb base is invented"
status_of pagemapfail FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_FAIL_PAGEMAP_OPEN=1 -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status pagemapfail 0
check pagemapfail "pa1qscan: pagemap: Permission denied" "pagemapfail: the open failure is named"
check pagemapfail "cannot read the physical address" "pagemapfail: refuses to invent an address"
check_absent pagemapfail "jump with --fb" "pagemapfail: no --fb base is invented"

echo "scanout: --- a failing surface ioctl stops before SETCRTC"
status_of primefail FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_FAIL_PRIME=1 -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status primefail 1
check primefail "PRIME_FD_TO_HANDLE: Invalid argument" "primefail: the ioctl error is reported"
check_absent primefail "painted" "primefail: nothing painted"
check_absent primefail "fake-drm: SETCRTC fb" "primefail: SETCRTC never reached"
status_of dumbfail FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_FAIL_CREATE_DUMB=1 -- \
    --paint 0000ff --seconds 0
check_status dumbfail 1
check dumbfail "CREATE_DUMB: Invalid argument" "dumbfail: the ioctl error is reported"
check_absent dumbfail "painted" "dumbfail: nothing painted"
status_of addfbdfail FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_FAIL_ADDFB=1 -- \
    --paint 0000ff --seconds 0
check_status addfbdfail 1
check addfbdfail "pa1qscan: ADDFB: Invalid argument" "addfbdfail: the ADDFB error is reported"
check_absent addfbdfail "painted" "addfbdfail: nothing painted"
status_of mapfail FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_FAIL_MAP_DUMB=1 -- \
    --paint 0000ff --seconds 0
check_status mapfail 1
check mapfail "MAP_DUMB: Invalid argument" "mapfail: the ioctl error is reported"
check_absent mapfail "painted" "mapfail: nothing painted"
status_of addfb2fail FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_FAIL_ADDFB2=1 -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status addfb2fail 1
check addfb2fail "ADDFB2: Invalid argument" "addfb2fail: the ioctl error is reported"
check_absent addfb2fail "painted" "addfb2fail: nothing painted"
status_of heapfail FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_FAIL_HEAP_ALLOC=1 -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status heapfail 1
check heapfail "qcom,display: alloc" "heapfail: the heap and alloc size are named"
check heapfail "Invalid argument" "heapfail: the ioctl error is reported"
check_absent heapfail "painted" "heapfail: nothing painted"

echo "scanout: --- build.sh only builds for aarch64-android"
mkdir -p "$out/buildtest/bin"
cp "$here/build.sh" "$here/scanout.c" "$out/buildtest/"
printf '#!/bin/sh\nif [ "$1" = "-dumpmachine" ]; then echo aarch64-linux-gnu; exit 0; fi\nexit 99\n' \
    > "$out/buildtest/bin/gnucc"
cat > "$out/buildtest/bin/androidcc" <<'EOF'
#!/bin/sh
if [ "$1" = "-dumpmachine" ]; then echo aarch64-linux-android26; exit 0; fi
if [ "${FAKE_CC_BUILD_FAIL:-0}" = 1 ]; then exit 3; fi
printf '%s\n' "$*" > "$FAKE_CC_LOG"
out=
prev=
for a in "$@"; do
    if [ "$prev" = "-o" ]; then out=$a; fi
    prev=$a
done
: > "$out"
EOF
chmod +x "$out/buildtest/bin/gnucc" "$out/buildtest/bin/androidcc"
printf '#!/bin/sh\nif [ "$1" = "-dumpmachine" ]; then echo x86_64-linux-android14; exit 0; fi\nexit 99\n' \
    > "$out/buildtest/bin/x86cc"
printf '#!/bin/sh\necho dumpmachine-junk-stderr >&2\nexit 1\n' \
    > "$out/buildtest/bin/faildumpcc"
chmod +x "$out/buildtest/bin/x86cc" "$out/buildtest/bin/faildumpcc"
builddest=$(cd "$out/buildtest" && pwd)
b_rc=0
CC="$out/buildtest/bin/gnucc" sh "$out/buildtest/build.sh" \
    > "$out/buildgnu.log" 2>&1 || b_rc=$?
if [ "$b_rc" = 1 ] && grep -qF "does not target aarch64-android" "$out/buildgnu.log"; then
    echo "scanout: pass: buildgnu: aarch64-linux-gnu is refused by name"
else
    echo "scanout: FAIL: buildgnu: exit $b_rc" >&2
    sed 's/^/    | /' "$out/buildgnu.log" >&2
    fail=1
fi
b_rc=0
CC=pa1q-no-such-cc-xyz sh "$out/buildtest/build.sh" \
    > "$out/buildmissing.log" 2>&1 || b_rc=$?
if [ "$b_rc" = 1 ] && grep -qF "scanout: missing pa1q-no-such-cc-xyz" "$out/buildmissing.log"; then
    echo "scanout: pass: buildmissing: a missing compiler is refused by name"
else
    echo "scanout: FAIL: buildmissing: exit $b_rc" >&2
    sed 's/^/    | /' "$out/buildmissing.log" >&2
    fail=1
fi
if [ ! -e "$out/buildtest/pa1qscan" ]; then
    echo "scanout: pass: refusals produce no pa1qscan"
else
    echo "scanout: FAIL: a refused build left a pa1qscan behind" >&2
    fail=1
fi
b_rc=0
CC="$out/buildtest/bin/x86cc" sh "$out/buildtest/build.sh" \
    > "$out/buildx86.log" 2>&1 || b_rc=$?
if [ "$b_rc" = 1 ] && grep -qF "does not target aarch64-android (dumpmachine: x86_64-linux-android14)" "$out/buildx86.log"; then
    echo "scanout: pass: buildx86: x86_64-android is refused by name"
else
    echo "scanout: FAIL: buildx86: exit $b_rc" >&2
    sed 's/^/    | /' "$out/buildx86.log" >&2
    fail=1
fi
b_rc=0
CC="$out/buildtest/bin/faildumpcc" sh "$out/buildtest/build.sh" \
    > "$out/buildfaildump.log" 2>&1 || b_rc=$?
if [ "$b_rc" = 1 ] && grep -qF "does not target aarch64-android (dumpmachine: )" "$out/buildfaildump.log" \
   && ! grep -qF "dumpmachine-junk-stderr" "$out/buildfaildump.log"; then
    echo "scanout: pass: buildfaildump: a failing dumpmachine refuses, its stderr discarded"
else
    echo "scanout: FAIL: buildfaildump: exit $b_rc" >&2
    sed 's/^/    | /' "$out/buildfaildump.log" >&2
    fail=1
fi
b_rc=0
FAKE_CC_LOG="$out/buildtest/cc.log" CC="$out/buildtest/bin/androidcc" \
    sh "$out/buildtest/build.sh" > "$out/buildandroid.log" 2>&1 || b_rc=$?
want_cc="-Os -Wall -Wextra -Werror -s -o $builddest/pa1qscan $builddest/scanout.c"
if [ "$b_rc" = 0 ] && grep -qxF -- "$want_cc" "$out/buildtest/cc.log"; then
    echo "scanout: pass: buildandroid: the aarch64-android build runs with the exact flags"
else
    echo "scanout: FAIL: buildandroid: exit $b_rc" >&2
    sed 's/^/    | /' "$out/buildandroid.log" >&2
    sed 's/^/    | /' "$out/buildtest/cc.log" >&2 2>/dev/null || true
    fail=1
fi
if grep -qxF "scanout: $builddest/pa1qscan" "$out/buildandroid.log"; then
    echo "scanout: pass: buildandroid: success line names the output"
else
    echo "scanout: FAIL: buildandroid: success line missing" >&2
    fail=1
fi
b_rc=0
FAKE_CC_BUILD_FAIL=1 CC="$out/buildtest/bin/androidcc" \
    sh "$out/buildtest/build.sh" > "$out/buildccfail.log" 2>&1 || b_rc=$?
if [ "$b_rc" = 3 ] && ! grep -qF "scanout: $builddest/pa1qscan" "$out/buildccfail.log"; then
    echo "scanout: pass: buildccfail: a failing compile exits with its status, no success line"
else
    echo "scanout: FAIL: buildccfail: exit $b_rc" >&2
    sed 's/^/    | /' "$out/buildccfail.log" >&2
    fail=1
fi
mkdir -p "$out/buildtest/bin2"
cp "$out/buildtest/bin/androidcc" "$out/buildtest/bin2/aarch64-linux-android26-clang"
chmod +x "$out/buildtest/bin2/aarch64-linux-android26-clang"
b_rc=0
env -u CC PATH="$out/buildtest/bin2:$PATH" FAKE_CC_LOG="$out/buildtest/cc2.log" \
    sh "$out/buildtest/build.sh" > "$out/builddefault.log" 2>&1 || b_rc=$?
if [ "$b_rc" = 0 ] && grep -qxF -- "$want_cc" "$out/buildtest/cc2.log"; then
    echo "scanout: pass: builddefault: CC unset defaults to aarch64-linux-android26-clang"
else
    echo "scanout: FAIL: builddefault: exit $b_rc" >&2
    sed 's/^/    | /' "$out/builddefault.log" >&2
    fail=1
fi

echo "scanout: --- the same paths under ASan/UBSan"
# The tool parses a plan file and a heap directory as root; an out-of-bounds
# read there is a crash on the phone. Leaks are off: the fake card keeps its
# allocations for the life of the process, which is the point of the double.
san="-g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all"
san_skipped=0
asan_lib=$("$cc" -print-file-name=libasan.so 2>/dev/null || true)
if [ -f "$asan_lib" ] && printf 'int main(void){return 0;}\n' | "$cc" -x c - $san \
        -o "$out/san-probe" 2>/dev/null; then
    rm -f "$out/san-probe"
    "$cc" -std=gnu11 $san -Wall -Wextra -Werror \
        -o "$out/pa1qscan-san" "$here/scanout.c"
    # The runtime has to be first in the initial library list, and the double
    # is preloaded, so the runtime is preloaded ahead of it.
    san_run()
    {
        name=$1
        shift
        envs=
        while [ "$1" != "--" ]; do
            envs="$envs $1"
            shift
        done
        shift
        status=0
        # shellcheck disable=SC2086
        env LD_PRELOAD="$asan_lib:$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" \
            ASAN_OPTIONS=detect_leaks=0 $envs "$out/pa1qscan-san" "$@" \
            > "$out/$name.log" 2>&1 || status=$?
        echo "$status" > "$out/$name.status"
    }
    san_run sanquery FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous --
    san_run sanplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
        --plan "$out/plan-san.txt"
    san_run sanpaint FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
        --paint 0000ff --heap qcom,display --plan-file "$out/plan-san.txt" \
        --seconds 0
    san_run sanbad FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
        --paint 0000ff --plan-file "$out/badmode.txt"
    san_run sanmany FAKE_DRM_MODE=manyids FAKE_DRM_PAGES=contiguous --
    san_run sanplanes FAKE_DRM_MODE=manyplanes FAKE_DRM_PAGES=contiguous -- --planes
    san_run sanmanyenc FAKE_DRM_MODE=manyenc FAKE_DRM_PAGES=contiguous -- --planes
    san_run prop32name FAKE_DRM_MODE=prop32name FAKE_DRM_PAGES=contiguous -- --planes
    check_status sanquery 0
    check_status sanplan 0
    check_status sanpaint 0
    check_status sanbad 1
    check_status sanmany 1
    check_status sanplanes 1
    check_status sanmanyenc 0
    check_status prop32name 0
    check sanquery "panel connector 68 on crtc 203" "asan: query runs clean"
    check sanplan "plan written" "asan: plan write runs clean"
    check sanpaint "painted 0000ff into fb 501" "asan: replay runs clean"
    check sanbad "not a plan file" "asan: a truncated plan is rejected"
    check sanmany "too many resources" "asan: an oversized second GETRESOURCES is refused"
    check sanplanes "GETPLANERESOURCES: Argument list too long" "asan: an oversized second GETPLANERESOURCES is refused"
    check_absent sanquery "AddressSanitizer" "asan: no report in the query"
    check_absent sanmany "AddressSanitizer" "asan: no report in the oversized query"
    check_absent sanplanes "AddressSanitizer" "asan: no report in the oversized plane list"
    check_absent sanpaint "runtime error" "asan: no UBSan report in the replay"
    check_absent sanmanyenc "AddressSanitizer" "asan: no report in the clamped-encoder plane list"
    check_absent prop32name "AddressSanitizer" "asan: a 32-byte property name is clamped, not overflowed"
    check prop32name "plane 138: type 0 (overlay)" "prop32name: the clamped plane line still prints"
else
    san_skipped=1
    echo "scanout: SKIP: no ASan/UBSan runtime on this host; the sanitizer cases did not run" >&2
fi

echo "scanout: --- round-6 resource and picking boundaries"

status_of exact32 FAKE_DRM_MODE=exact32 FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status exact32 0
check exact32 "painted 0000ff into fb 501" "exact32: 32 connectors/32 crtcs is accepted"
status_of exact32planes FAKE_DRM_MODE=exact32 FAKE_DRM_PAGES=contiguous -- --planes
check_status exact32planes 0
check exact32planes "2 planes, 32 crtcs" "exact32planes: exactly MAX_IDS crtcs is accepted by --planes"

status_of enczero FAKE_DRM_MODE=enczero FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status enczero 0
check enczero "painted 0000ff into fb 501" "enczero: encoder_id 0 still paints via the live CRTC"

status_of encfailfirst FAKE_DRM_MODE=encfailfirst FAKE_DRM_PAGES=contiguous --
check_status encfailfirst 0
check encfailfirst "panel connector 68 on crtc 203, fb 394" "encfailfirst: CRTC found past the invalid first encoder"
status_of encfailplanes FAKE_DRM_MODE=encfailfirst FAKE_DRM_PAGES=contiguous -- --planes
check_status encfailplanes 0
check encfailplanes "encoder 999: GETENCODER: No such file or directory" "encfailplanes: the bogus encoder is reported in place"

status_of encfailoff FAKE_DRM_MODE=encfailoff FAKE_DRM_PAGES=contiguous --
check_status encfailoff 0
check encfailoff "panel connector 68 on crtc 203, fb 0, mode 1080x2340@120 (1080x2340x120xcmdHS) (crtc off; the panel's mode would be programmed)" "encfailoff: CRTC found past the invalid first encoder with every CRTC off"

status_of enczeroentry FAKE_DRM_MODE=enczeroentry FAKE_DRM_PAGES=contiguous -- --planes
check_status enczeroentry 0
check enczeroentry "encoder 66: crtc 203" "enczeroentry: the real encoder is listed"
check_absent enczeroentry "encoder 0:" "enczeroentry: a zero entry is skipped, not probed"

status_of connvga FAKE_DRM_MODE=connvga FAKE_DRM_PAGES=contiguous --
check_status connvga 0
check connvga "connector 68 VGA-1 connected mode 1080x2340@120" "connvga: connector type 1 prints VGA"
status_of connlvds FAKE_DRM_MODE=connlvds FAKE_DRM_PAGES=contiguous --
check_status connlvds 0
check connlvds "connector 68 LVDS-1 connected mode 1080x2340@120" "connlvds: connector type 7 prints LVDS"
status_of connhdmi FAKE_DRM_MODE=connhdmi FAKE_DRM_PAGES=contiguous --
check_status connhdmi 0
check connhdmi "connector 68 HDMI-A-1 connected mode 1080x2340@120" "connhdmi: connector type 11 prints HDMI-A"
check connhdmi "connector 39 HDMI-B-1 disconnected" "connhdmi: connector type 12 prints HDMI-B"

status_of twodsi FAKE_DRM_MODE=twodsi FAKE_DRM_PAGES=contiguous --
check_status twodsi 0
check twodsi "panel connector 68 on crtc 203" "twodsi: the first panel connector wins"

status_of crtcoffnodsi FAKE_DRM_MODE=crtcoffnodsi FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status crtcoffnodsi 1
check crtcoffnodsi "no CRTC with a valid mode" "crtcoffnodsi: an encoder-less DSI with every CRTC off is refused"

status_of twofb FAKE_DRM_MODE=twofb FAKE_DRM_PAGES=contiguous --
check_status twofb 0
check twofb "fb 394" "twofb: the first mode's fb id is taken"
status_of twovalid0 FAKE_DRM_MODE=twovalid0 FAKE_DRM_PAGES=contiguous --
check_status twovalid0 0
check twovalid0 "panel connector 68 on crtc 203, fb 0" "twovalid0: the first valid CRTC wins the fallback scan"
status_of crtcsecondfail FAKE_DRM_MODE=crtcsecondfail FAKE_DRM_PAGES=contiguous --
check_status crtcsecondfail 1
check crtcsecondfail "no CRTC with a valid mode" "crtcsecondfail: a CRTC that fails its re-read is refused"
check_absent crtcsecondfail "panel connector 68 on crtc 203" "crtcsecondfail: no panel line for the failed re-read"
status_of encboundlist0 FAKE_DRM_MODE=encboundlist0 FAKE_DRM_PAGES=contiguous --
check_status encboundlist0 0
check encboundlist0 "panel connector 68 on crtc 203, fb 0, mode 1080x2340@120 (1080x2340x120xcmdHS) (crtc off; the panel's mode would be programmed)" "encboundlist0: the bound encoder resolves the CRTC with no encoder list"

status_of fbzero FAKE_DRM_MODE=fbzero FAKE_DRM_PAGES=contiguous --
check_status fbzero 0
check fbzero "panel connector 68 on crtc 203, fb 0" "fbzero: a valid CRTC with no fb is still picked"

status_of ghostcrtc FAKE_DRM_MODE=ghostcrtc FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status ghostcrtc 1
check ghostcrtc "no CRTC with a valid mode" "ghostcrtc: an encoder crtc_id outside the resource list is refused"
status_of ghostlistplan FAKE_DRM_MODE=ghostlist FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/ghostlistplan.txt"
check_status ghostlistplan 1
check ghostlistplan "crtc 999 is not in the resource list" "ghostlistplan: a live ghost crtc is refused for a plan"
check_absent ghostlistplan "plan written to" "ghostlistplan: no plan written for the ghost"
status_of ghostlistpaint FAKE_DRM_MODE=ghostlist FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status ghostlistpaint 1
check ghostlistpaint "crtc 999 is not in the resource list; refusing" "ghostlistpaint: a live ghost crtc is refused for paint"
check_absent ghostlistpaint "painted" "ghostlistpaint: nothing painted"

status_of prop32 FAKE_DRM_MODE=prop32 FAKE_DRM_PAGES=contiguous --
check_status prop32 0
check prop32 "panel connector 68 on crtc 203" "prop32: exactly 32 connector props is accepted"

status_of cursorplane FAKE_DRM_MODE=cursorplane FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status cursorplane 0
check cursorplane "primary plane 138" "cursorplane: the primary plane is found past cursor and overlay planes"

status_of blobheadonly FAKE_DRM_MODE=blobheadonly FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status blobheadonly 0
check blobheadonly "IN_FORMATS is unreadable" "blobheadonly: a header-only blob claiming 65 formats is unreadable, not walked"
check blobheadonly "painted 0000ff into fb 501" "blobheadonly: unknown format state still paints"

status_of blob63 FAKE_DRM_MODE=blob63 FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status blob63 0
check blob63 "painted 0000ff into fb 501" "blob63: XRGB at format 63 is accepted"
check blob63 "plane 138: XRGB8888 linear" "blob63: format 63 is reported linear-ok"

status_of props64 FAKE_DRM_MODE=props64 FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status props64 0
check props64 "plane 138: XRGB8888 linear" "props64: exactly 64 plane props is accepted"

status_of twoprimary FAKE_DRM_MODE=twoprimary FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status twoprimary 0
check twoprimary "primary plane 138:" "twoprimary: the first primary plane wins"
check_absent twoprimary "primary plane 140:" "twoprimary: the second primary is not chosen"

status_of blob65536 FAKE_DRM_MODE=blob65536 FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status blob65536 0
check blob65536 "IN_FORMATS is unreadable" "blob65536: a 65536-format claim in a short blob is unreadable, not walked"
check blob65536 "painted 0000ff into fb 501" "blob65536: unknown format state still paints"


echo "scanout: --- round-7 boundaries"
check_absent query "(+0)" "query: a single mode prints no (+0) suffix"
check heap "1 run (contiguous)" "heap: one run is singular"
check_absent planq "modeset would be refused" "planq: an ok format prints no refusal"
check_absent sdeunbound "modeset would be refused" "sdeunbound: an unknown format prints no refusal"
status_of qexact32 FAKE_DRM_MODE=exact32 FAKE_DRM_PAGES=contiguous --
check_status qexact32 0
check qexact32 "panel connector 68 on crtc 203" "qexact32: exactly 32 connectors/crtcs is accepted by query"
status_of props65paint FAKE_DRM_MODE=manyprops FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status props65paint 0
check props65paint "primary plane 0: unknown (crtc 203: no plane is marked primary and none is bound)" "props65paint: 65 plane props skip every plane in the format check"
check props65paint "painted 0000ff into fb 501" "props65paint: an unknown format state still paints"
status_of cursorplanes FAKE_DRM_MODE=cursorplane FAKE_DRM_PAGES=contiguous -- --planes
check_status cursorplanes 0
check cursorplanes "plane 137: type 2 (cursor)" "cursorplanes: type 2 is named cursor"
check sdeplanes "crtc[1] 281: fb 0, mode invalid" "sdeplanes: a non-panel CRTC reports mode invalid"
check sdeplanes "connector 86: DP-1, encoder 0, 1 possible encoders" "sdeplanes: the DP connector has no attached encoder"
sleep_start=$(date +%s)
status_of sleeper FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 2
sleep_end=$(date +%s)
check_status sleeper 0
if [ $((sleep_end - sleep_start)) -ge 2 ]; then
    echo "scanout: pass: sleeper: --seconds 2 actually held for 2 s"
else
    echo "scanout: FAIL: sleeper: held $((sleep_end - sleep_start)) s, wanted >= 2" >&2
    fail=1
fi
status_of trailingplanfile FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --plan-file
check_status trailingplanfile 2
check trailingplanfile "unknown argument --plan-file" "trailingplanfile: a bare --plan-file is an unknown argument, not an empty path"
status_of argmax FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --seconds 4294967295
check_status argmax 0
check argmax "panel connector 68 on crtc 203" "argmax: UINT_MAX seconds parses (query ignores it)"
status_of negbase FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_DRM_PA=-4096 -- --paint 0000ff --heap system --seconds 0
check_status negbase 97
check negbase "FAKE_DRM_PA is not a number" "negbase: a negative PA is refused, not wrapped"
status_of atname FAKE_DRM_MODE=atname FAKE_DRM_PAGES=contiguous --
check_status atname 0
check_absent atname "(1080x2340@120)" "atname: a name restating the numbers is not printed in parentheses"
status_of dotname FAKE_DRM_MODE=dotname FAKE_DRM_PAGES=contiguous --
check_status dotname 0
check_absent dotname "(1080x2340@120.)" "dotname: a dotted restating name is not parenthesized"
status_of bareplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --plan
check_status bareplan 2
check bareplan "unknown argument --plan" "bareplan: a trailing --plan is unknown"
longheap=$(printf 'a%.0s' $(seq 300))
status_of longheap FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap "$longheap" --seconds 0
check_status longheap 1
check longheap "pa1qscan: heap path too long" "longheap: an over-long heap name is refused"
heap255=$(printf 'a%.0s' $(seq 1 $((255 - ${#heaps} - 1))))
status_of heap255 FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap "$heap255" --seconds 0
check_status heap255 1
check heap255 "No such file or directory" "heap255: a 255-byte heap path is tried, not refused early"
check_absent heap255 "heap path too long" "heap255: the exact-fit path is not too long"
heap256=$(printf 'a%.0s' $(seq 1 $((256 - ${#heaps} - 1))))
status_of heap256 FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap "$heap256" --seconds 0
check_status heap256 1
check heap256 "pa1qscan: heap path too long" "heap256: a 256-byte heap path is refused"
status_of hexpa FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_DRM_PA=0X90000000 -- \
    --paint 0000ff --heap system --seconds 0
check_status hexpa 0
check hexpa "jump with --fb 0x90000000" "hexpa: an uppercase 0X PA parses"
status_of firstbig FAKE_DRM_MODE=firstbig FAKE_DRM_PAGES=contiguous --
check_status firstbig 1
check firstbig "too many resources" "firstbig: the counting call's totals are refused"
check_absent firstbig "panel connector 68" "firstbig: no panel line after the refusal"
status_of firstbigc FAKE_DRM_MODE=firstbigc FAKE_DRM_PAGES=contiguous -- --planes
check_status firstbigc 1
check firstbigc "GETRESOURCES: Argument list too long" "firstbigc: the counting call's crtc total is refused"
status_of firstbigconn FAKE_DRM_MODE=firstbigconn FAKE_DRM_PAGES=contiguous -- --planes
check_status firstbigconn 1
check firstbigconn "GETRESOURCES: Argument list too long" "firstbigconn: the counting call's connector total is refused"
status_of firstbigconnq FAKE_DRM_MODE=firstbigconn FAKE_DRM_PAGES=contiguous --
check_status firstbigconnq 1
check firstbigconnq "too many resources" "firstbigconnq: query refuses the counting call's connector total"
check_absent firstbigconnq "connector ids:" "firstbigconnq: no connector list after the refusal"
status_of paintbigconn FAKE_DRM_MODE=firstbigconn FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status paintbigconn 1
check paintbigconn "pa1qscan: too many connectors or crtcs" "paintbigconn: counting-call connector total refused at paint"
check_absent paintbigconn "painted" "paintbigconn: nothing painted"
status_of paintbigc FAKE_DRM_MODE=firstbigc FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status paintbigc 1
check paintbigc "pa1qscan: too many connectors or crtcs" "paintbigc: counting-call crtc total refused at paint"
check_absent paintbigc "painted" "paintbigc: nothing painted"
status_of querybigc FAKE_DRM_MODE=firstbigc FAKE_DRM_PAGES=contiguous --
check_status querybigc 1
check querybigc "pa1qscan: too many resources" "querybigc: counting-call crtc total refused at query"
status_of badpropfirst FAKE_DRM_MODE=badpropfirst FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status badpropfirst 0
check badpropfirst "primary plane 138: ok" "badpropfirst: an unreadable first property does not hide the type"
status_of plane64 FAKE_DRM_MODE=plane64 FAKE_DRM_PAGES=contiguous -- --planes
check_status plane64 0
check plane64 "64 planes, 2 crtcs" "plane64: exactly 64 planes is accepted"
status_of plane64paint FAKE_DRM_MODE=plane64 FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status plane64paint 0
check plane64paint "primary plane 138: ok (plane 138: XRGB8888 linear)" "plane64paint: the 64th plane is admitted, not an error"
check_absent plane64paint "GETPLANERESOURCES" "plane64paint: no plane-resources refusal at the cap"
status_of encmaskoff FAKE_DRM_MODE=encmaskoff FAKE_DRM_PAGES=contiguous --
check_status encmaskoff 0
check encmaskoff "panel connector 68 on crtc 203" "encmaskoff: the possible_crtcs mask resolves the panel CRTC"
check encmaskoff "(crtc off; the panel's mode would be programmed)" "encmaskoff: an off CRTC borrows the connector mode"
status_of fbswap FAKE_DRM_MODE=fbswap FAKE_DRM_PAGES=contiguous --
check_status fbswap 0
check fbswap "panel connector 68 on crtc 70, fb 396" "fbswap: the first valid CRTC with an fb wins"
sed 's/^crtc 203$/crtc 0Xcb/' "$out/plan.txt" > "$out/hexXcrtc.txt"
status_of hexXcrtcplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --plan-file "$out/hexXcrtc.txt" --seconds 0
check_status hexXcrtcplan 0
check hexXcrtcplan "painted 0000ff into fb" "hexXcrtcplan: an uppercase 0X hex CRTC id parses base 0"
check_absent hexXcrtcplan "not a plan file" "hexXcrtcplan: uppercase X is not a leading-zero refusal"
sed '/^mode /s/$/00/' "$out/plan.txt" > "$out/longmode.txt"
status_of longmodeplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --plan-file "$out/longmode.txt" --seconds 0
check_status longmodeplan 1
check longmodeplan "not a plan file" "longmodeplan: a mode line two hex digits too long is refused"
check_absent longmodeplan "painted" "longmodeplan: nothing painted from an over-long mode"

# Round-10 pins: boundary/fallback branches no earlier fixture reaches.
status_of nine FAKE_DRM_MODE=nine FAKE_DRM_PAGES=contiguous --
check_status nine 0
check_absent nine "(1080x2340@129)" "nine: a name restating the numbers is not printed in parentheses"
status_of blobmodoff FAKE_DRM_MODE=blobmodoff FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status blobmodoff 0
check blobmodoff "primary plane 138: unknown (plane 138 IN_FORMATS is unreadable)" "blobmodoff: wild modifiers offset is unreadable, not walked"
check blobmodoff "painted 0000ff into fb 501" "blobmodoff: the modeset goes through"
status_of bloboff1 FAKE_DRM_MODE=bloboff1 FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status bloboff1 0
check bloboff1 "primary plane 138: ok (plane 138: XRGB8888 linear)" "bloboff1: a nonzero modifier offset window is honoured"
check bloboff1 "painted 0000ff into fb 501" "bloboff1: the modeset goes through"
status_of blobemptyhead FAKE_DRM_MODE=blobemptyhead FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status blobemptyhead 1
check blobemptyhead "primary plane 138: linear modifier not listed (plane 138 does not list XRGB8888 linear)" "blobemptyhead: an in-bounds empty table refuses linear"
check_absent blobemptyhead "painted" "blobemptyhead: nothing painted"
check_absent blobemptyhead "IN_FORMATS is unreadable" "blobemptyhead: an empty table is not unreadable"
status_of blobexact65536 FAKE_DRM_MODE=blobexact65536 FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status blobexact65536 0
check blobexact65536 "primary plane 138: ok (plane 138: XRGB8888 linear)" "blobexact65536: a blob at the exact cap is accepted"
check_absent blobexact65536 "IN_FORMATS blob is 65536 bytes" "blobexact65536: the exact cap is not refused"
status_of bloblen0 FAKE_DRM_MODE=bloblen0 FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status bloblen0 0
check bloblen0 "primary plane 138: unknown (IN_FORMATS blob is 0 bytes)" "bloblen0: a zero-length blob is unknown, tried anyway"
check bloblen0 "painted 0000ff into fb 501" "bloblen0: the modeset goes through"
status_of getplanefmtfail FAKE_DRM_MODE=getplanefmtfail FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status getplanefmtfail 0
check getplanefmtfail "primary plane 138: unknown (GETPLANE formats: Input/output error)" "getplanefmtfail: a failed format fill is unknown, tried anyway"
check getplanefmtfail "painted 0000ff into fb 501" "getplanefmtfail: the modeset goes through"
status_of getplanefmtfailplanes FAKE_DRM_MODE=getplanefmtfail FAKE_DRM_PAGES=contiguous -- --planes
check_status getplanefmtfailplanes 0
check getplanefmtfailplanes "plane 138: GETPLANE formats: Input/output error" "getplanefmtfailplanes: the failed fill is reported as an error"
check_absent getplanefmtfailplanes "plane 138: formats 00000000" "getplanefmtfailplanes: no zero format list is invented"
status_of blobdatafail FAKE_DRM_MODE=blobdatafail FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status blobdatafail 0
check blobdatafail "primary plane 138: unknown (GETPROPBLOB data: Input/output error)" "blobdatafail: a failed blob fill is unknown, tried anyway"
check blobdatafail "painted 0000ff into fb 501" "blobdatafail: the modeset goes through"
status_of blobmodcount FAKE_DRM_MODE=blobmodcount FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status blobmodcount 0
check blobmodcount "primary plane 138: unknown (plane 138 IN_FORMATS is unreadable)" "blobmodcount: a modifier count past the blob is unreadable, not walked"
check blobmodcount "painted 0000ff into fb 501" "blobmodcount: the modeset goes through"
sed '/^mode /s/00$/0G/' "$out/plan.txt" > "$out/modeug.txt"
status_of modeugplan FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --plan-file "$out/modeug.txt" --seconds 0
check_status modeugplan 1
check modeugplan "not a plan file" "modeugplan: uppercase G in the mode hex is junk"
check_absent modeugplan "painted" "modeugplan: nothing painted"
awk '/^mode /{print substr($0,1,13) "0040" substr($0,18); next} {print}' "$out/plan.txt" > "$out/exactmode.txt"
status_of exactmodeheap FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --plan-file "$out/exactmode.txt" --seconds 0
check_status exactmodeheap 1
check exactmodeheap "16384x2340 pitch 65536" "exactmodeheap: exactly 16384 wide is accepted by the heap surface"
check_absent exactmodeheap "implausible mode 16384x2340" "exactmodeheap: the boundary width is not implausible"
status_of exactmodedumb FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- --paint 0000ff --plan-file "$out/exactmode.txt" --seconds 0
check_status exactmodedumb 1
check exactmodedumb "16384x2340 pitch 65536" "exactmodedumb: exactly 16384 wide is accepted by the dumb surface"
check_absent exactmodedumb "implausible mode 16384x2340" "exactmodedumb: the boundary width is not implausible"
awk '/^mode /{print substr($0,1,33) "0040" substr($0,38); next} {print}' "$out/plan.txt" > "$out/exactmodev.txt"
status_of exactmodevdumb FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- --paint 0000ff --plan-file "$out/exactmodev.txt" --seconds 0
check_status exactmodevdumb 1
check exactmodevdumb "1080x16384 pitch 4352" "exactmodevdumb: exactly 16384 tall is accepted by the dumb surface"
check_absent exactmodevdumb "implausible mode 1080x16384" "exactmodevdumb: the boundary height is not implausible"
awk '/^mode /{print substr($0,1,33) "0040" substr($0,38); next} {print}' \
    "$out/plan.txt" > "$out/heige.txt"
status_of heapheige FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --plan-file "$out/heige.txt" --seconds 0
check_status heapheige 1
check heapheige "71303168 bytes, 1088x16384" "heapheige: exactly 16384 tall is accepted by the heap surface"
check_absent heapheige "implausible mode" "heapheige: the boundary height is not implausible"
status_of zerodisp FAKE_DRM_MODE=zerodisp FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status zerodisp 1
check zerodisp "pa1qscan: crtc 203 has no mode" "zerodisp: a valid CRTC with no width is refused by name"
check_absent zerodisp "painted" "zerodisp: nothing painted"
status_of zerodispv FAKE_DRM_MODE=zerodispv FAKE_DRM_PAGES=contiguous -- --paint 0000ff --heap qcom,display --seconds 0
check_status zerodispv 1
check zerodispv "crtc 203 has no mode" "zerodispv: a valid CRTC with no height is refused by name"
check_absent zerodispv "implausible mode" "zerodispv: zero height is not misnamed implausible"
check_absent zerodispv "painted" "zerodispv: nothing painted"
status_of emptyheapdir PA1Q_HEAP_DIR= -- --list-heaps
check_absent emptyheapdir "pa1qscan: : No such" "emptyheapdir: an empty heap dir falls back to /dev/dma_heap, not the empty string"
status_of props64planes FAKE_DRM_MODE=props64 FAKE_DRM_PAGES=contiguous -- --planes
check_status props64planes 0
check props64planes "plane 138: type 1 (primary), IN_FORMATS 300" "props64planes: exactly 64 plane props is listed, not skipped"
status_of bareheap FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --paint 0000ff --seconds 0 --heap
check_status bareheap 2
check bareheap "unknown argument --heap" "bareheap: a trailing --heap is unknown, not a silent dumb paint"
status_of emptymode FAKE_DRM_MODE= FAKE_DRM_PAGES=contiguous --
check_status emptymode 0
check emptymode "panel connector 68 on crtc 203" "emptymode: an empty mode knob defaults to dsi"
status_of bigpa FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_DRM_PA=18446744073709551616 -- --paint 0000ff --heap system --seconds 0
check_status bigpa 97
check bigpa "FAKE_DRM_PA is not a number" "bigpa: a PA past uint64 is refused, not wrapped"
status_of twofbplanes FAKE_DRM_MODE=twofb FAKE_DRM_PAGES=contiguous -- --planes
check_status twofbplanes 0
check twofbplanes "crtc[0] 70: fb 0, mode 1080x2340@120 (1080x2340x120xcmdHS)" "twofbplanes: the idle CRTC is valid with no fb"

echo "scanout: --- scan22 fidelity: caps, copy rules, masks, master, dumb offsets"
# Direct-ioctl pins for fake behaviours the tool itself never sends
# (the SETCRTC disable form, an unknown connector, a nonzero MAP_DUMB
# offset): a tiny program compiled here, run under the fake per mode.
cat > "$out/fake-direct.c" <<'EOF'
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>
#include "drm-uapi.h"
static int failures;
#define T(cond, name) do { \
    if (cond) { printf("direct: ok %s\n", name); } \
    else { printf("direct: FAIL %s (errno=%d)\n", name, errno); failures++; } \
} while (0)
int main(void)
{
    const char *mode = getenv("FAKE_DRM_MODE");
    int fd = open("/dev/dri/card0", O_RDWR | O_CLOEXEC);
    struct drm_mode_crtc crtc;
    struct drm_mode_create_dumb dumb;
    struct drm_mode_map_dumb map;
    uint32_t bad_conn[1] = {9999};
    void *pixels;

    if (!mode || !*mode) {
        mode = "dsi";
    }
    T(fd >= 0, "open card");
    if (fd < 0) {
        return 1;
    }
    T(ioctl(fd, DRM_IOCTL_SET_MASTER, NULL) == 0, "SET_MASTER");
    memset(&crtc, 0, sizeof crtc);
    crtc.crtc_id = 203;
    T(ioctl(fd, DRM_IOCTL_MODE_GETCRTC, &crtc) == 0 && crtc.mode_valid == 1,
      "GETCRTC live mode for the SETCRTC forms");
    /* The disable form: mode_valid 0 and no connectors turns the CRTC
     * off; the fb and mode bytes are not consulted. */
    {
        struct drm_mode_crtc off = crtc;

        off.mode_valid = 0;
        off.fb_id = 0;
        off.count_connectors = 0;
        off.set_connectors_ptr = 0;
        errno = 0;
        T(ioctl(fd, DRM_IOCTL_MODE_SETCRTC, &off) == 0,
          "disable SETCRTC accepted");
    }
    /* A mode with no connector is EINVAL, the kernel's consistency rule. */
    {
        struct drm_mode_crtc bare = crtc;

        bare.count_connectors = 0;
        bare.set_connectors_ptr = 0;
        errno = 0;
        T(ioctl(fd, DRM_IOCTL_MODE_SETCRTC, &bare) < 0 && errno == EINVAL,
          "SETCRTC mode without connector EINVAL");
    }
    /* Unknown connector: ENOENT under connorphan (the kernel lookup
     * errno), EINVAL in the legacy default the frozen probe pins. */
    {
        struct drm_mode_crtc try = crtc;

        try.set_connectors_ptr = (uint64_t)(uintptr_t)bad_conn;
        try.count_connectors = 1;
        errno = 0;
        if (strcmp(mode, "connorphan") == 0) {
            T(ioctl(fd, DRM_IOCTL_MODE_SETCRTC, &try) < 0 && errno == ENOENT,
              "unknown connector SETCRTC ENOENT");
        } else {
            T(ioctl(fd, DRM_IOCTL_MODE_SETCRTC, &try) < 0 && errno == EINVAL,
              "unknown connector SETCRTC EINVAL");
        }
    }
    /* msm dumb pitch: width aligned to 32px, so 1040 wide becomes 1056
     * px = 4224 bytes (a 256-byte pitch alignment would hand out 4352). */
    memset(&dumb, 0, sizeof dumb);
    dumb.width = 1040;
    dumb.height = 10;
    dumb.bpp = 32;
    errno = 0;
    T(ioctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &dumb) == 0 && dumb.pitch == 4224,
      "CREATE_DUMB pitch msm align32 (1040 -> 4224)");
    memset(&map, 0, sizeof map);
    map.handle = dumb.handle;
    T(ioctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &map) == 0, "MAP_DUMB");
    pixels = mmap(NULL, dumb.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd,
                  (off_t)map.offset);
    if (strcmp(mode, "dumboff") == 0) {
        T(map.offset == 8192 && pixels != MAP_FAILED,
          "MAP_DUMB offset 8192 served by mmap");
    } else {
        T(map.offset == 0 && pixels != MAP_FAILED,
          "MAP_DUMB offset 0 served by mmap");
    }
    printf("direct: %s (%d failures)\n", failures ? "FAIL" : "pass", failures);
    return failures != 0;
}
EOF
"$cc" -std=gnu11 -Wall -Wextra -Werror -O2 -I"$here" \
    -o "$out/fake-direct" "$out/fake-direct.c"
direct_run()
{
    name=$1
    mode=$2
    status=0
    env LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" \
        FAKE_DRM_MODE=$mode FAKE_DRM_PAGES=contiguous \
        "$out/fake-direct" > "$out/$name.log" 2>&1 || status=$?
    echo "$status" > "$out/$name.status"
}
direct_run directdsi dsi
check_status directdsi 0
check directdsi "direct: ok disable SETCRTC accepted" "direct(dsi): the disable form is accepted"
check directdsi "direct: ok SETCRTC mode without connector EINVAL" "direct(dsi): a mode without a connector is EINVAL"
check directdsi "direct: ok CREATE_DUMB pitch msm align32 (1040 -> 4224)" "direct(dsi): dumb pitch follows the msm 32px rule"
check directdsi "direct: ok MAP_DUMB offset 0 served by mmap" "direct(dsi): the default dumb offset is served"
direct_run directoff dumboff
check_status directoff 0
check directoff "direct: ok MAP_DUMB offset 8192 served by mmap" "direct(dumboff): a nonzero MAP_DUMB offset is served by mmap"
direct_run directconn connorphan
check_status directconn 0
check directconn "direct: ok unknown connector SETCRTC ENOENT" "direct(connorphan): an unknown connector is ENOENT, the kernel lookup errno"
status_of hiddenprimary FAKE_DRM_MODE=hiddenprimary FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status hiddenprimary 0
check hiddenprimary "primary plane 138: ok (plane 138: XRGB8888 linear)" "hiddenprimary: the universal-planes cap reveals the primary plane"
check hiddenprimary "painted 0000ff into fb 501" "hiddenprimary: the modeset goes through"
check_absent hiddenprimary "advisory only" "hiddenprimary: no bound-plane advisory once the primary is visible"
status_of boundrefuse FAKE_DRM_MODE=boundrefuse FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status boundrefuse 0
check boundrefuse "primary plane 139: unknown" "boundrefuse: a refusing bound plane is unknown, not a refusal"
check boundrefuse "advisory only" "boundrefuse: the bound-plane refusal is advisory"
check boundrefuse "painted 0000ff into fb 501" "boundrefuse: the modeset still goes through"
check_absent boundrefuse "refusing the modeset" "boundrefuse: nothing refuses the modeset"
status_of capfail FAKE_DRM_MODE=capfail FAKE_DRM_PAGES=contiguous --
check_status capfail 0
check capfail "SET_CLIENT_CAP (universal planes): Invalid argument" "capfail: a refused cap is reported"
check capfail "panel connector 68 on crtc 203" "capfail: probing proceeds best-effort after a refused cap"
status_of ninemodes FAKE_DRM_MODE=ninemodes FAKE_DRM_PAGES=contiguous --
check_status ninemodes 0
check ninemodes "connector 68 DSI-1 connected mode 1080x2340@120 (+8)" "ninemodes: nine modes are sized from the first call and mode[0] is real"
check_absent ninemodes "mode 0x0@0" "ninemodes: no zeroed mode hides behind the count"
status_of allmask FAKE_DRM_MODE=allmask FAKE_DRM_PAGES=contiguous --
check_status allmask 0
check allmask "panel connector 68 on crtc 203, fb 394, mode 1080x2340@120" "allmask: mask bits are probed to the scanning CRTC, not the first bit"
check_absent allmask "(crtc off" "allmask: the live CRTC behind an all-ones mask is found"
status_of allmaskpaint FAKE_DRM_MODE=allmask FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status allmaskpaint 0
check allmaskpaint "painted 0000ff into fb 501" "allmask: the paint lands on the probed CRTC"
status_of mastermodes FAKE_DRM_MODE=mastermodes FAKE_DRM_PAGES=contiguous --
check_status mastermodes 0
check mastermodes "no connector bound; crtc 203" "mastermodes: without master the panel reports no modes (query stays read-only)"
check_absent mastermodes "SET_MASTER taken" "mastermodes: the query takes no master"
status_of mastermodespaint FAKE_DRM_MODE=mastermodes FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status mastermodespaint 0
check mastermodespaint "SET_MASTER taken" "mastermodes: paint takes master before probing connectors"
check mastermodespaint "painted 0000ff into fb 501" "mastermodes: the panel mode appears once master is held"
status_of dumboff FAKE_DRM_MODE=dumboff FAKE_DRM_PAGES=contiguous -- --paint 0000ff --seconds 0
check_status dumboff 0
check dumboff "painted 0000ff into fb 500, 1080x2340 pitch 4352" "dumboff: the dumb paint mmaps at the nonzero MAP_DUMB offset"

if [ "$san_skipped" != 0 ]; then
    echo "scanout: SKIP: ASan/UBSan cases unavailable on this host (surfaced, not silent)"
fi
if [ "$fail" -ne 0 ]; then
    echo "scanout: FAIL" >&2
    exit 1
fi
echo "scanout: pass"
