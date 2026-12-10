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
# Exit status: 0 with a non-empty line, 1 when the file has no kernel_args array,
# the array is empty, or a value string is unterminated, 2 on a usage or file error.
set -eu

usage() {
    echo "usage: $0 BOARD.TOML" >&2
    exit 2
}

[ $# -eq 1 ] || usage
file=$1
[ -f "$file" ] || { echo "kernel-args: no such file: $file" >&2; exit 2; }
# An existing but unreadable file is the same file error (2), not a malformed
# array (1): without this the awk failure collapses to rc 1 below.
[ -r "$file" ] || { echo "kernel-args: cannot read $file" >&2; exit 2; }

# One array, `kernel_args = [ "..." , "..." ]`, possibly wrapped over lines.
# Values are plain boot args, so a quoted string is the whole grammar.
line=$(awk '
    function value(s,   inner, out, i, c, nxt) {
        inner = substr(s, RSTART + 1, RLENGTH - 2)
        # The single quote is named by code (39): a literal one would end
        # the shell quoting around this program.
        if (substr(s, RSTART, 1) == sprintf("%c", 39)) return inner
        # A basic string: \" and \\ are escapes for the char itself; any
        # other backslash pair stays literal (boot args carry none today).
        out = ""
        for (i = 1; i <= length(inner); i++) {
            c = substr(inner, i, 1)
            if (c == "\\" && i < length(inner)) {
                nxt = substr(inner, i + 1, 1)
                if (nxt == "\"" || nxt == "\\") { out = out nxt; i++; continue }
            }
            out = out c
        }
        return out
    }
    /^[[:space:]]*\[[^]]+\]/ {
        t = $0
        sub(/^[[:space:]]*\[/, "", t)
        sub(/\].*/, "", t)
        gsub(/[[:space:]"]/, "", t)
        table = t
        any_table = 1
        # A table header while an array is still open means that array was
        # never closed: malformed TOML, not a silent abandonment (an open
        # root array followed by a closed [payload] array used to print
        # the payload list rc 0 over the wreckage).
        if (inside) bad = 1
        inside = 0
        next
    }
    /^[[:space:]]*kernel_args[[:space:]]*=/ {
        # Only the [payload] array (or a table-less file) is the boot list:
        # an array under any other table is a different setting, and a
        # second kernel_args must not concatenate onto the first. A root
        # (pre-table) array is only tentative: a later [payload] array
        # overrides it, so it cannot shadow the real list.
        if (!any_table && !seen_root && !done_root) {
            inside = 1; seen_root = 1; mode = "root"
        } else if (table == "payload" && !seen_payload && !done_payload) {
            inside = 1; seen_payload = 1; mode = "payload"
        }
    }
    inside {
        s = $0
        # A '#' outside a value starts a TOML comment: nothing after it on
        # the line is array content, quoted or not, ']' included. Keep the
        # pre-'#' remainder so a ']' before the comment still closes here.
        # Single-quoted literal strings are values too.
        # A ',' or ']' inside a quoted value is content; an escaped quote
        # (\") does not end a basic string, so the closing quote is the
        # first unescaped one.
        while (match(s, /"([^"\\]|\\.)*"|'\''[^'\'']*'\''|#/)) {
            if (substr(s, RSTART, RLENGTH) == "#") { s = substr(s, 1, RSTART - 1); break }
            v = value(s)
            if (mode == "payload") {
                payload_out = payload_out (payload_out == "" ? "" : " ") v
            } else {
                root_out = root_out (root_out == "" ? "" : " ") v
            }
            s = substr(s, RSTART + RLENGTH)
        }
        # Whatever quoted text the matches left behind opens a string the
        # line never closes: the value (and its ']') is not array content
        # the way a truncated list pretends. Refuse, do not drop it. The
        # single quote is named by code (39): a literal one would end the
        # shell quoting around this program.
        if (index(s, "\"") > 0 || index(s, sprintf("%c", 39)) > 0) bad = 1
        if (index(s, "]") > 0) {
            inside = 0
            if (mode == "payload") done_payload = 1; else done_root = 1
        }
    }
    END {
        if (bad) {
            print "kernel-args: malformed kernel_args array (unterminated string) in " FILENAME > "/dev/stderr"
            exit 1
        }
        # An array still open at EOF was never closed. Without this a
        # done root array printed rc 0 over an unclosed [payload] array:
        # the tentative root may only be overridden by a payload array
        # that actually closed (test 14 pins the empty-but-closed case).
        if (inside || (seen_payload && !done_payload)) {
            print "kernel-args: malformed kernel_args array (unterminated array) in " FILENAME > "/dev/stderr"
            exit 1
        }
        if (done_payload) print payload_out
        else if (done_root) print root_out
    }
' "$file") || exit 1

[ -n "$line" ] || {
    echo "kernel-args: $file has no kernel_args array" >&2
    exit 1
}
printf '%s\n' "$line"
