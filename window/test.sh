#!/bin/sh
# Build and run the window-layout, framebuffer and stage-renderer harnesses.
#
#   window/test.sh
#
# Needs a host C compiler (CC, defaults to cc, single word: no args; OUT
# names the build directory). Nothing here touches a phone or QEMU: the
# layout, the framebuffer decision and the on-screen fill are pure
# arithmetic over a buffer, so they are tested as such.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-cc}

command -v "$cc" >/dev/null 2>&1 || { echo "window: missing $cc (CC must be one word, no arguments)" >&2; exit 1; }
mkdir -p "$out"

checks="window-check map-check video-check video-depth-check screen-check boot-cpu-check live-soc-check"

# Purge every managed output up front: a stale binary from an earlier build
# must never masquerade as this run's build (a no-op CC passed the gate and
# ran pre-seeded stubs to a clean pass before).
for name in $checks; do
    rm -f "$out/$name" "$out/$name-san"
done
rm -f "$out/san-probe" "$out/san-probe-plain" "$out/san-viol-asan" "$out/san-viol-ubsan"

# Build one check binary; a warning anywhere fails (the -Werror in the
# flags is load-bearing only while it stays in every line). test -x after
# proves the build actually produced the binary it claims.
build() {
    _name=$1; shift
    "$cc" "$@" >"$out/build-$name.log" 2>&1 || {
        cat "$out/build-$name.log" >&2
        echo "window: FAIL: building $_name failed" >&2
        exit 1
    }
    if grep -q 'warning:' "$out/build-$name.log"; then
        cat "$out/build-$name.log" >&2
        echo "window: FAIL: building $_name emitted warnings" >&2
        exit 1
    fi
    [ -x "$out/$_name" ] || { echo "window: FAIL: building $_name produced no executable" >&2; exit 1; }
}

build window-check -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/window-check" "$here/pa1q_window.c" "$here/check.c"
build map-check -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/map-check" "$here/pa1q_window.c" "$here/check-map.c"
build video-check -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/video-check" "$here/pa1q_video.c" "$here/video-check.c"
build video-depth-check -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/video-depth-check" "$here/pa1q_video.c" "$here/check-video-depth.c"
build screen-check -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/screen-check" "$here/pa1q_screen.c" "$here/check-screen.c"
build boot-cpu-check -std=c11 -O2 -Wall -Wextra -Werror -I"$here" -I"$here/../adt" \
    -o "$out/boot-cpu-check" "$here/pa1q_window.c" "$here/check-boot-cpu.c" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c"
build live-soc-check -std=c11 -O2 -Wall -Wextra -Werror -I"$here" -I"$here/../adt" \
    -o "$out/live-soc-check" "$here/pa1q_window.c" "$here/check-live-soc.c" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c"

# Run one check: rc must be 0, the output must carry no failure marker
# (rc-only checking let a stub print FAIL and exit 0), and the name is
# recorded so the executed list can be compared exactly below -- deleting
# a run line used to pass with one fewer verification.
: > "$out/executed.txt"
run_check() {
    _name=$1
    _rc=0
    "$out/$_name" >"$out/run-$_name.log" 2>&1 || _rc=$?
    cat "$out/run-$_name.log"
    echo "$_name" >> "$out/executed.txt"
    if [ "$_rc" != 0 ]; then
        echo "window: FAIL: $_name exited $_rc" >&2
        exit 1
    fi
    if grep -Eq 'FAIL|runtime error:|AddressSanitizer|UndefinedBehaviorSanitizer' "$out/run-$_name.log"; then
        echo "window: FAIL: $_name printed a failure marker despite exiting 0" >&2
        exit 1
    fi
}

for name in $checks; do
    run_check "$name"
done
printf '%s\n' $checks > "$out/want-plain.txt"
cmp -s "$out/executed.txt" "$out/want-plain.txt" || {
    echo "window: FAIL: the plain runs executed are not exactly the seven checks" >&2
    echo "want:" >&2; cat "$out/want-plain.txt" >&2
    echo "got:" >&2; cat "$out/executed.txt" >&2
    exit 1
}

# The same checks under ASan/UBSan. These parsers run in the kernel on the
# phone, where an out-of-bounds read is an oops, so a host build that can
# see one is worth the extra compile. Skipped only if the compiler has no
# runtime (exact linker phrases below -- a substring match let unrelated
# failures skip it).
san="-O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all"
printf 'int main(void){return 0;}\n' >"$out/san-probe.c"
# A probe that cannot build a plain program means the environment is broken,
# not that the sanitizer runtime is absent: failing here keeps an unrelated
# probe failure (disk full, bad flags) from silently skipping the sanitizer
# pass below. Only a plain program that builds while the sanitizer one does
# not is the documented missing-runtime skip.
if ! "$cc" -x c "$out/san-probe.c" -o "$out/san-probe-plain" 2>"$out/san-probe-plain.err"; then
    echo "window: FAIL: $cc cannot build a plain program; the sanitizer probe cannot be trusted" >&2
    cat "$out/san-probe-plain.err" >&2
    exit 1
fi
"$out/san-probe-plain"
rm -f "$out/san-probe-plain"
if "$cc" -x c "$out/san-probe.c" $san -o "$out/san-probe" 2>"$out/san-probe.err"; then
    rm -f "$out/san-probe"
    # Deliberate-violation probes, executed: stripping $san from the builds
    # (or dropping -fno-sanitize-recover=all) left plain binaries that the
    # driver called sanitizer-clean. Each violation must abort nonzero
    # with its sanitizer diagnostic; anything else is a driver FAIL.
    printf '#include <stdlib.h>\n__attribute__((noinline)) static volatile char *reach(volatile char *p, int i){return p + i;}\nint main(int argc, char **argv){volatile char *p = (volatile char *)malloc(4); return *reach(p, argc + argv[0][0] + 100);}\n' \
        > "$out/san-viol-asan.c"
    printf '#include <limits.h>\nint main(void){volatile int x = INT_MAX; return x + 1;}\n' \
        > "$out/san-viol-ubsan.c"
    "$cc" -x c "$out/san-viol-asan.c" $san -o "$out/san-viol-asan" || {
        echo "window: FAIL: cannot build the ASan violation probe" >&2; exit 1; }
    "$cc" -x c "$out/san-viol-ubsan.c" $san -o "$out/san-viol-ubsan" || {
        echo "window: FAIL: cannot build the UBSan violation probe" >&2; exit 1; }
    if "$out/san-viol-asan" >"$out/san-viol-asan.log" 2>&1; then
        echo "window: FAIL: the ASan violation probe exited 0 (sanitizer not armed)" >&2
        exit 1
    fi
    grep -q 'AddressSanitizer' "$out/san-viol-asan.log" || {
        echo "window: FAIL: the ASan violation probe gave no ASan diagnostic" >&2
        cat "$out/san-viol-asan.log" >&2
        exit 1
    }
    if "$out/san-viol-ubsan" >"$out/san-viol-ubsan.log" 2>&1; then
        echo "window: FAIL: the UBSan violation probe exited 0 (recover mode or unsanitized)" >&2
        exit 1
    fi
    grep -q 'runtime error:' "$out/san-viol-ubsan.log" || {
        echo "window: FAIL: the UBSan violation probe gave no runtime diagnostic" >&2
        cat "$out/san-viol-ubsan.log" >&2
        exit 1
    }
    build window-check-san -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/window-check-san" "$here/pa1q_window.c" "$here/check.c"
    build map-check-san -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/map-check-san" "$here/pa1q_window.c" "$here/check-map.c"
    build video-check-san -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/video-check-san" "$here/pa1q_video.c" "$here/video-check.c"
    build video-depth-check-san -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/video-depth-check-san" "$here/pa1q_video.c" "$here/check-video-depth.c"
    build screen-check-san -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/screen-check-san" "$here/pa1q_screen.c" "$here/check-screen.c"
    build live-soc-check-san -std=c11 $san -Wall -Wextra -Werror -I"$here" -I"$here/../adt" \
        -o "$out/live-soc-check-san" "$here/pa1q_window.c" "$here/check-live-soc.c" \
        "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c"
    build boot-cpu-check-san -std=c11 $san -Wall -Wextra -Werror -I"$here" -I"$here/../adt" \
        -o "$out/boot-cpu-check-san" "$here/pa1q_window.c" "$here/check-boot-cpu.c" \
        "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c"
    # The probes prove the runtime works; this proves the check binaries
    # themselves were built sanitized (a build line without $san produced
    # plain binaries the driver called clean).
    for name in $checks; do
        grep -aq '__asan_init' "$out/$name-san" || {
            echo "window: FAIL: $name-san carries no ASan instrumentation" >&2
            exit 1
        }
        grep -aq '__ubsan' "$out/$name-san" || {
            echo "window: FAIL: $name-san carries no UBSan instrumentation" >&2
            exit 1
        }
    done
    : > "$out/executed.txt"
    for name in $checks; do
        run_check "$name-san"
    done
    for name in $checks; do echo "$name-san"; done > "$out/want-san.txt"
    cmp -s "$out/executed.txt" "$out/want-san.txt" || {
        echo "window: FAIL: the sanitizer runs executed are not exactly the seven checks" >&2
        echo "want:" >&2; cat "$out/want-san.txt" >&2
        echo "got:" >&2; cat "$out/executed.txt" >&2
        exit 1
    }
    echo "window: sanitizer pass clean"
else
    # Only a missing sanitizer runtime is the documented skip. Any other
    # probe failure (disk full, compiler crash) means the environment is
    # broken: skipping then would let the whole suite pass with no
    # sanitizer coverage, so fail by name instead. Named, not silent.
    if grep -Eq 'cannot find -lasan|cannot find -lubsan|libclang_rt\.asan|library not found for -lasan|undefined reference to __(asan|ubsan)_' "$out/san-probe.err"; then
        echo "window: WARNING: sanitizer pass skipped (no runtime: $(sed -n '1p' "$out/san-probe.err"))" >&2
    else
        echo "window: FAIL: sanitizer probe failed for a non-runtime reason; refusing to skip the sanitizer pass" >&2
        cat "$out/san-probe.err" >&2
        exit 1
    fi
fi
