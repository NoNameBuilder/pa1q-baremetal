#!/bin/sh
# Host test of board/kernel-args.sh: the boot args a late load sends must be the
# board package's own list, not a copy that can drift.
#
#   ./test-kernel-args.sh
#
# OUT names the work directory (default out/).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
work=$out/kernel-args-test
rm -rf "$work"
mkdir -p "$work"
trap 'rm -rf "$work"' EXIT INT TERM

tool=$here/kernel-args.sh
[ -x "$tool" ] || { echo "kernel-args-test: $tool is not executable" >&2; exit 1; }

fail=0

# 1. The actual shape: the array is wrapped over lines and every value is kept
#    in order.
cat >"$work/board.toml" <<'EOF'
schema_version = 2
[payload]
title = "board"
kernel_args = ["-v", "serial=0",
  "cpus=8", "offline-legacy-pm=1"]
EOF
want='-v serial=0 cpus=8 offline-legacy-pm=1'
got=$("$tool" "$work/board.toml") || { echo "FAIL: wrapped array rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: wrapped array: got '$got'" >&2; fail=1; }

# 2. One line, with a value that contains an equals sign and a dash.
cat >"$work/one.toml" <<'EOF'
kern = 1
kernel_args = ["debug=0x14e", "-no_corpses"]
EOF
want='debug=0x14e -no_corpses'
got=$("$tool" "$work/one.toml") || { echo "FAIL: one-line array rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: one-line array: got '$got'" >&2; fail=1; }

# 3. A file with no array is an error, not an empty command line: an empty
#    string would silently boot with XNU's defaults. Exit 1, per the header.
printf 'title = "no args"\n' >"$work/none.toml"
rc=0; "$tool" "$work/none.toml" >"$work/none.out" 2>"$work/none.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: a missing kernel_args array gave rc $rc, not 1" >&2; fail=1
fi
grep -q "has no kernel_args array" "$work/none.err" ||
    { echo "FAIL: a missing kernel_args array was not refused by name" >&2; fail=1; }

# 4. An empty array is the same failure.
printf 'kernel_args = []\n' >"$work/empty.toml"
rc=0; "$tool" "$work/empty.toml" >"$work/empty.out" 2>"$work/empty.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: an empty kernel_args array gave rc $rc, not 1" >&2; fail=1
fi
grep -q "has no kernel_args array" "$work/empty.err" ||
    { echo "FAIL: an empty kernel_args array was not refused by name" >&2; fail=1; }

# 5. A comment inside the array ends the line's content: a ']' in the comment
#    must not close the array early, and a quoted word in it is not a value.
cat >"$work/comment.toml" <<'EOF'
kernel_args = ["-v", # done ] "not-a-value"
  "serial=0"]
EOF
want='-v serial=0'
got=$("$tool" "$work/comment.toml") || { echo "FAIL: comment array rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: comment array: got '$got'" >&2; fail=1; }

# 6. The mirror case: the closing ']' comes before a trailing comment on
#    the same line (discarding the line at '#' must not lose it), and a '#'
#    or ']' inside a quoted value is content, not comment or close.
cat >"$work/tail.toml" <<'EOF'
kernel_args = [ "a#b", "x]y", "-v" ] # done ]
EOF
want='a#b x]y -v'
got=$("$tool" "$work/tail.toml") || { echo "FAIL: trailing-comment array rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: trailing-comment array: got '$got'" >&2; fail=1; }

# 7. A missing file is a usage error (2), not a silent empty line.
rc=0; "$tool" "$work/absent.toml" >"$work/absent.out" 2>"$work/absent.err" || rc=$?
if [ "$rc" != 2 ]; then
    echo "FAIL: a missing file gave rc $rc, not 2" >&2; fail=1
fi
grep -q "no such file" "$work/absent.err" ||
    { echo "FAIL: a missing file was not refused by name" >&2; fail=1; }

# 8. Only the [payload] array is the boot list: an array under another table
#    is a different setting and must not concatenate onto it.
cat >"$work/tables.toml" <<'EOF'
[other]
kernel_args = ["wrong"]
[payload]
kernel_args = ["-v", "serial=0"]
EOF
want='-v serial=0'
got=$("$tool" "$work/tables.toml") || { echo "FAIL: two-table file rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: two-table file: got '$got'" >&2; fail=1; }
printf '[other]\nkernel_args = ["wrong"]\n' >"$work/otheronly.toml"
rc=0; "$tool" "$work/otheronly.toml" >"$work/otheronly.out" 2>"$work/otheronly.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: an other-table-only array gave rc $rc, not 1" >&2; fail=1
fi
grep -q "has no kernel_args array" "$work/otheronly.err" ||
    { echo "FAIL: an other-table-only array was not refused by name" >&2; fail=1; }

# 9. Single-quoted TOML literal strings are values too.
cat >"$work/literal.toml" <<'EOF'
[payload]
kernel_args = ['-v', "serial=0", 'cpus=8']
EOF
want='-v serial=0 cpus=8'
got=$("$tool" "$work/literal.toml") || { echo "FAIL: literal-string array rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: literal-string array: got '$got'" >&2; fail=1; }

# 10. A root (pre-table) array is tentative only: a later [payload] array
#     overrides it instead of being shadowed by it.
cat >"$work/rootpayload.toml" <<'EOF'
kernel_args = ["wrong"]
[payload]
kernel_args = ["-v", "serial=0"]
EOF
want='-v serial=0'
got=$("$tool" "$work/rootpayload.toml") || { echo "FAIL: root+payload file rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: root+payload: got '$got'" >&2; fail=1; }

# 11. An unterminated value string is malformed, not a shorter list: exit 1,
#     nothing on stdout, the refusal named on stderr.
cat >"$work/unterminated.toml" <<'EOF'
[payload]
kernel_args = ["-v", "serial=0]
EOF
rc=0; "$tool" "$work/unterminated.toml" >"$work/unterm.out" 2>"$work/unterm.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: an unterminated value gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/unterm.out" ]; then
    echo "FAIL: an unterminated value printed a partial list" >&2; fail=1
fi
grep -q "malformed kernel_args array" "$work/unterm.err" ||
    { echo "FAIL: an unterminated value was not refused by name" >&2; fail=1; }

# 12. Argument count is exact: zero or two arguments are usage errors (2),
#     never a partial read of the first file.
rc=0; "$tool" >"$work/argc0.out" 2>"$work/argc0.err" || rc=$?
if [ "$rc" != 2 ]; then
    echo "FAIL: zero arguments gave rc $rc, not 2" >&2; fail=1
fi
rc=0; "$tool" "$work/one.toml" "$work/board.toml" >"$work/argc2.out" 2>"$work/argc2.err" || rc=$?
if [ "$rc" != 2 ]; then
    echo "FAIL: two arguments gave rc $rc, not 2" >&2; fail=1
fi
grep -q "usage:" "$work/argc2.err" ||
    { echo "FAIL: two arguments were not refused by name" >&2; fail=1; }

# 13. An array the file never closes is no array: exit 1, nothing printed,
#     not the values collected before EOF.
cat >"$work/unclosed.toml" <<'EOF'
[payload]
kernel_args = ["-v", "serial=0"
EOF
rc=0; "$tool" "$work/unclosed.toml" >"$work/unclosed.out" 2>"$work/unclosed.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: an unclosed array gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/unclosed.out" ]; then
    echo "FAIL: an unclosed array printed a partial list" >&2; fail=1
fi
grep -q "unterminated array" "$work/unclosed.err" ||
    { echo "FAIL: an unclosed array was not refused by name" >&2; fail=1; }

# 14. A present-but-empty [payload] array overrides a valid root array: the
#     empty list is the refusal, never a fallback to the root values.
cat >"$work/rootemptypayload.toml" <<'EOF'
kernel_args = ["wrong"]
[payload]
kernel_args = []
EOF
rc=0; "$tool" "$work/rootemptypayload.toml" >"$work/rep.out" 2>"$work/rep.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: an empty payload array over a root array gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/rep.out" ]; then
    echo "FAIL: an empty payload array fell back to the root list" >&2; fail=1
fi
grep -q "has no kernel_args array" "$work/rep.err" ||
    { echo "FAIL: an empty payload array was not refused by name" >&2; fail=1; }
if grep -q "malformed" "$work/rep.err"; then
    echo "FAIL: an empty payload array was refused as malformed, not as empty" >&2; fail=1
fi

# 15. A kernel_args under a table after [payload] is not concatenated onto
#     the payload list.
cat >"$work/payloadother.toml" <<'EOF'
[payload]
kernel_args = ["-v"]
[other]
kernel_args = ["wrong"]
EOF
want='-v'
got=$("$tool" "$work/payloadother.toml") || { echo "FAIL: payload-then-other file rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: payload-then-other: got '$got'" >&2; fail=1; }

# 16. An unterminated single-quoted literal is malformed like a double-quoted
#     one: exit 1, nothing on stdout.
cat >"$work/unterm-literal.toml" <<'EOF'
[payload]
kernel_args = ['x]
EOF
rc=0; "$tool" "$work/unterm-literal.toml" >"$work/unlit.out" 2>"$work/unlit.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: an unterminated literal gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/unlit.out" ]; then
    echo "FAIL: an unterminated literal printed a partial list" >&2; fail=1
fi
grep -q "malformed kernel_args array" "$work/unlit.err" ||
    { echo "FAIL: an unterminated literal was not refused by name" >&2; fail=1; }

# 17. An existing but unreadable file is a file error (2), not rc 1.
#     As root a 000 file is still readable, which used to skip this pin
#     silently: under root the tool runs as nobody (setpriv/su) so the
#     clause is exercised either way, and fails loudly if neither exists.
cp "$work/one.toml" "$work/unreadable.toml"
chmod 000 "$work/unreadable.toml"
run_unreadable() {
    if [ "$(id -u)" != 0 ]; then
        "$tool" "$work/unreadable.toml"
    elif command -v setpriv >/dev/null 2>&1; then
        setpriv --reuid=65534 --regid=65534 --clear-groups "$tool" "$work/unreadable.toml"
    elif command -v su >/dev/null 2>&1; then
        su -s /bin/sh nobody -c '"$0" "$1"' "$tool" "$work/unreadable.toml"
    else
        echo "FAIL: cannot exercise the unreadable-file clause as root (no setpriv, no su)" >&2
        return 126
    fi
}
rc=0; run_unreadable >"$work/unread.out" 2>"$work/unread.err" || rc=$?
if [ "$rc" != 126 ]; then
    if [ "$rc" != 2 ]; then
        echo "FAIL: an unreadable file gave rc $rc, not 2" >&2; fail=1
    fi
    grep -q "cannot read" "$work/unread.err" ||
        { echo "FAIL: an unreadable file was not refused by name" >&2; fail=1; }
else
    fail=1
fi
chmod 644 "$work/unreadable.toml"

# 18. An unclosed [payload] array over a closed root array is malformed,
#     not a fallback to the tentative root list.
cat >"$work/unclosedpayload.toml" <<'EOF'
kernel_args = ["wrong"]
[payload]
kernel_args = ["-v"
EOF
rc=0; "$tool" "$work/unclosedpayload.toml" >"$work/up.out" 2>"$work/up.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: an unclosed payload array over a root array gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/up.out" ]; then
    echo "FAIL: an unclosed payload array fell back to the root list" >&2; fail=1
fi
grep -q "unterminated array" "$work/up.err" ||
    { echo "FAIL: an unclosed payload array was not refused by name" >&2; fail=1; }

# 19. An escaped quote inside a basic string does not end it: the value
#     keeps the quote itself.
cat >"$work/escaped.toml" <<'EOF'
[payload]
kernel_args = ["a\"b", "-v"]
EOF
want='a"b -v'
got=$("$tool" "$work/escaped.toml") || { echo "FAIL: escaped-quote array rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: escaped-quote array: got '$got'" >&2; fail=1; }

# 20. An unclosed root array abandoned at a new table header is malformed
#     even when the [payload] array after it closes cleanly.
cat >"$work/unclosedroot.toml" <<'EOF'
kernel_args = ["wrong"
[payload]
kernel_args = ["-v"]
EOF
rc=0; "$tool" "$work/unclosedroot.toml" >"$work/ur.out" 2>"$work/ur.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: an unclosed root array before [payload] gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/ur.out" ]; then
    echo "FAIL: an unclosed root array printed a list" >&2; fail=1
fi

# 21. A second [payload] table must not concatenate onto the first list:
#     only the first payload array is the boot list.
cat >"$work/duppayload.toml" <<'EOF'
[payload]
kernel_args = ["-v"]
[payload]
kernel_args = ["wrong"]
EOF
want='-v'
got=$("$tool" "$work/duppayload.toml") || { echo "FAIL: duplicate-payload file rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: duplicate-payload: got '$got'" >&2; fail=1; }

# 22. A second root (pre-table) array must not concatenate onto the first.
cat >"$work/duproot.toml" <<'EOF'
kernel_args = ["-v"]
kernel_args = ["wrong"]
EOF
want='-v'
got=$("$tool" "$work/duproot.toml") || { echo "FAIL: duplicate-root file rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: duplicate-root: got '$got'" >&2; fail=1; }

# 23. A backslash escape in a basic string: \\ is one literal backslash.
cat >"$work/backslash.toml" <<'EOF'
[payload]
kernel_args = ["a\\b", "-v"]
EOF
want='a\b -v'
got=$("$tool" "$work/backslash.toml") || { echo "FAIL: backslash array rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: backslash: got '$got'" >&2; fail=1; }

# 24. Any other backslash pair stays literal: \n is backslash-n, not an
#     escape that drops the backslash.
cat >"$work/literaln.toml" <<'EOF'
[payload]
kernel_args = ["a\nb", "-v"]
EOF
want='a\nb -v'
got=$("$tool" "$work/literaln.toml") || { echo "FAIL: literal-backslash array rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: literal-backslash: got '$got'" >&2; fail=1; }

# 25. A single-quoted literal string is taken as-is, escapes included:
#     'a\"b' keeps both the backslash and the quote.
cat >"$work/literalquote.toml" <<'EOF'
[payload]
kernel_args = ['a\"b', "-v"]
EOF
want='a\"b -v'
got=$("$tool" "$work/literalquote.toml") || { echo "FAIL: literal-quote array rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: literal-quote: got '$got'" >&2; fail=1; }

# 26. A spaced table header [ payload ] names the payload table: header
#     whitespace is stripped, so the array under it overrides a root array.
cat >"$work/spacedpayload.toml" <<'EOF'
kernel_args = ["wrong"]
[ payload ]
kernel_args = ["-v", "serial=0"]
EOF
want='-v serial=0'
got=$("$tool" "$work/spacedpayload.toml") || { echo "FAIL: spaced-payload file rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: spaced-payload: got '$got'" >&2; fail=1; }

[ "$fail" -eq 0 ] || exit 1
echo "kernel-args: pass"
