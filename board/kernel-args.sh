#!/bin/sh
# Print the boot arguments the board package gives XNU, as one line.
#
#   ./kernel-args.sh BOARD.TOML
#
# The board's `[payload] kernel_args` array is the configuration the kernel and
# its drivers were built and tested for: `serial=0` stops XNU looking for a
# console this phone does not expose, `cpus=8`/`sheng-smp=1` start the
# secondaries, and the `offline-legacy-*` set is what lets NativeMobileDisplay
# register and flip. A late load that passes only `-v` runs a different kernel
# from the one the board port measured. Read the list from the package instead
# of copying it here, so the two cannot drift.
#
# Exit status: 0 with a non-empty line, 1 when the file has no kernel_args array
# or the array is empty, 2 on a usage or file error.
set -eu

usage() {
    echo "usage: $0 BOARD.TOML" >&2
    exit 2
}

[ $# -eq 1 ] || usage
file=$1
[ -f "$file" ] || { echo "kernel-args: no such file: $file" >&2; exit 2; }

# One array, `kernel_args = [ "..." , "..." ]`, possibly wrapped over lines.
# Values are plain boot args, so a quoted string is the whole grammar.
line=$(awk '
    function value(s) { return substr(s, RSTART + 1, RLENGTH - 2) }
    /^[[:space:]]*\[[^]]+\]/ {
        t = $0
        sub(/^[[:space:]]*\[/, "", t)
        sub(/\].*/, "", t)
        gsub(/[[:space:]"]/, "", t)
        table = t
        inside = 0
        next
    }
    /^[[:space:]]*kernel_args[[:space:]]*=/ {
        # Only the [payload] array (or a table-less file) is the boot list:
        # an array under any other table is a different setting, and a
        # second kernel_args must not concatenate onto the first.
        if (!done && !seen && (table == "" || table == "payload")) {
            inside = 1
            seen = 1
        }
    }
    inside {
        s = $0
        # A '#' outside a value starts a TOML comment: nothing after it on
        # the line is array content, quoted or not, ']' included. Keep the
        # pre-'#' remainder so a ']' before the comment still closes here.
        # Single-quoted literal strings are values too.
        while (match(s, /"[^"]*"|'\''[^'\'']*'\''|#/)) {
            if (substr(s, RSTART, RLENGTH) == "#") { s = substr(s, 1, RSTART - 1); break }
            out = out (out == "" ? "" : " ") value(s)
            s = substr(s, RSTART + RLENGTH)
        }
        if (index(s, "]") > 0) { inside = 0; done = 1 }
    }
    END { if (done) print out }
' "$file")

[ -n "$line" ] || {
    echo "kernel-args: $file has no kernel_args array" >&2
    exit 1
}
printf '%s\n' "$line"
