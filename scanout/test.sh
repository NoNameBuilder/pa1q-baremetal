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
run query FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous --
check query "connector 68 DSI-1 connected mode 1080x2340@120" "query: DSI connector and mode"
check query "connector 39 DP-1 disconnected" "query: the idle connector is reported"
check query "panel connector 68 on crtc 203, fb 394, mode 1080x2340" "query: live crtc and fb"
check query "dma-buf heaps:" "query: heaps are listed"
check query "qcom,display" "query: qcom,display is listed"
check_absent query "Bad address" "query: the reply struct is cleared before the second call"

echo "scanout: --- the plane list is readable without master"
status_of planes FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --planes
check_status planes 0
check planes "2 planes, 2 crtcs" "planes: the list is read"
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
check planes "connector 39: DP-1, encoder 0, 0 possible encoders" \
    "planes: the idle connector reports its real (zero) encoder count"
check_absent planes "SET_MASTER taken" "planes: no master is taken"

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
run sdeplan FAKE_DRM_MODE=sde FAKE_DRM_PAGES=contiguous -- \
    --plan "$out/sde.plan"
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
run dumb FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=scattered -- --paint 0000ff
check dumb "painted 0000ff into fb 500, 1080x2340 pitch 4320" "dumb: painted its own buffer"
check dumb "NOT contiguous" "dumb: reports the scatter"
check dumb "not one physical run" "dumb: tells the caller XNU cannot use it"
check dumb "pa1qscan --list-heaps" "dumb: points at the heap path"

echo "scanout: --- a heap buffer is one run, so it is usable"
status_of heap FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display --seconds 0
check_status heap 0
check heap "10183680 bytes, 1088x2340 pitch 4352" "heap: composer geometry"
check heap "(contiguous)" "heap: one physical run"
check heap "jump with --fb 0x90000000 --fb-row 4352 --fb-width 1088 --fb-height 2340" \
    "heap: the exact pa1qgo arguments"
check heap "showing for 0 s" "heap: the timed path runs"
check heap "the CRTC is released" "heap: says how to get the display back"
check heap "SET_MASTER taken" "heap: master is taken before SETCRTC (fake enforces it)"

echo "scanout: --- a different base address comes back"
run base FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous FAKE_DRM_PA=0x80000000 -- \
    --paint 0000ff --heap system --seconds 0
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
check partial "not one physical run" "partial: tells the caller the address is unproven"
check_absent partial "jump with --fb" "partial: no --fb base is invented from half the pages"

echo "scanout: --- the CRTC refuses a linear primary plane"
status_of setcrtc FAKE_DRM_MODE=setcrtc-fail FAKE_DRM_PAGES=contiguous -- --paint 0000ff
check_status setcrtc 1
check setcrtc "SETCRTC: Invalid argument" "setcrtc: the ioctl error is reported"

echo "scanout: --- no connector, but a CRTC that is still scanning"
status_of none FAKE_DRM_MODE=none FAKE_DRM_PAGES=contiguous --
check_status none 1
check none "connector 68 DSI-1 disconnected" "none: the panel reads disconnected"
check none "no CRTC with a valid mode" "none: nothing to take"

echo "scanout: --- the connector reads unknown without master"
status_of unknown FAKE_DRM_MODE=unknown FAKE_DRM_PAGES=contiguous --
check_status unknown 0
check unknown "panel connector 68 on crtc 203" "unknown: an unknown status is still tried"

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

echo "scanout: --- the composer is stopped, so the CRTC is off but the panel is not"
run crtcoffquery FAKE_DRM_MODE=crtc-off FAKE_DRM_PAGES=contiguous --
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
run unboundquery FAKE_DRM_MODE=unbound FAKE_DRM_PAGES=contiguous --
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
run fmtok FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --paint 0000ff
check fmtok "primary plane 138: ok (plane 138: XRGB8888 linear)" \
    "fmtok: the plane's own table accepts the buffer"
status_of nofmt FAKE_DRM_MODE=nofmt FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display
check_status nofmt 1
check nofmt "does not list XRGB8888" "nofmt: the format is refused before SETCRTC"
check nofmt "refusing the modeset" "nofmt: says why it stopped"
status_of nomod FAKE_DRM_MODE=nomod FAKE_DRM_PAGES=contiguous -- \
    --paint 0000ff --heap qcom,display
check_status nomod 1
check nomod "does not list XRGB8888 linear" "nomod: the linear modifier is refused"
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

echo "scanout: --- the filling GETRESOURCES call outgrows the id arrays"
# manyids mirrors the kernel: the counting call says 2/2, the filling call
# copies 32 ids and reports the actual total, 40. Every second-call consumer
# must refuse that instead of indexing its 32-entry arrays with it.
status_of manyids FAKE_DRM_MODE=manyids FAKE_DRM_PAGES=contiguous --
check_status manyids 1
check manyids "too many resources" "manyids: query refuses the oversized second response"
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

echo "scanout: --- --list-heaps"
status_of list FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- --list-heaps
check_status list 0
check list "qcom,display" "list: qcom,display"
check list "qcom,camera" "list: qcom,camera"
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

echo "scanout: --- --hold keeps the buffer alive"
LD_PRELOAD="$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" \
    FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous \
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
# A full device refuses the plan write (buffered, so it surfaces at close):
# the tool must fail, not print "plan written" over a partial plan.
if [ -w /dev/full ]; then
    status_of fullplan FAKE_DRM_MODE=dsi FAKE_DRM_PAGES=contiguous -- \
        --plan /dev/full
    check_status fullplan 1
    check fullplan "write failed" "fullplan: a plan write to /dev/full is refused"
else
    echo "scanout: WARNING: /dev/full plan-write case skipped (not writable); a close-error mutant would slip here" >&2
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
    echo "scanout: WARNING: /dev/full flush case skipped (not writable); a flush-error mutant would slip here" >&2
fi

echo "scanout: --- the same paths under ASan/UBSan"
# The tool parses a plan file and a heap directory as root; an out-of-bounds
# read there is a crash on the phone. Leaks are off: the fake card keeps its
# allocations for the life of the process, which is the point of the double.
san="-g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all"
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
        # shellcheck disable=SC2086
        env LD_PRELOAD="$asan_lib:$out/fake-drm.so" PA1Q_HEAP_DIR="$heaps" \
            ASAN_OPTIONS=detect_leaks=0 $envs "$out/pa1qscan-san" "$@" \
            > "$out/$name.log" 2>&1 || true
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
else
    echo "scanout: sanitizers skipped (no ASan/UBSan runtime)"
fi

if [ "$fail" -ne 0 ]; then
    echo "scanout: FAIL" >&2
    exit 1
fi
echo "scanout: pass"
