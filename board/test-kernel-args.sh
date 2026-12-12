#!/bin/sh
# Host test of board/kernel-args.sh: the boot args a late load sends must be the
# board package's own list, not a copy that can drift.
#
#   ./test-kernel-args.sh
#
# OUT names the work directory (default out/).
set -eu
command -v dirname >/dev/null 2>&1 || { echo "kernel-args-test: missing dirname" >&2; exit 1; }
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
if [ -s "$work/none.out" ]; then
    echo "FAIL: a missing kernel_args array printed a list" >&2; fail=1
fi
grep -q "has no kernel_args array" "$work/none.err" ||
    { echo "FAIL: a missing kernel_args array was not refused by name" >&2; fail=1; }

# 4. An empty array is the same failure.
printf 'kernel_args = []\n' >"$work/empty.toml"
rc=0; "$tool" "$work/empty.toml" >"$work/empty.out" 2>"$work/empty.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: an empty kernel_args array gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/empty.out" ]; then
    echo "FAIL: an empty kernel_args array printed a list" >&2; fail=1
fi
grep -q "has no kernel_args array" "$work/empty.err" ||
    { echo "FAIL: an empty kernel_args array was not refused by name" >&2; fail=1; }

# 4b. Malformed key names match nothing (has-no, rc1, empty stdout):
# an unterminated quoted key and a space-separated dotless key.
# Accepting any of them would boot -v alone.
for spec in badquote dotless; do
    case $spec in
        badquote) printf '%s\n' '"kernel_args=["-v"]' >"$work/$spec.toml" ;;
        dotless) printf '%s\n' 'payload kernel_args=["-v"]' >"$work/$spec.toml" ;;
    esac
    rc=0; "$tool" "$work/$spec.toml" >"$work/$spec.out" 2>"$work/$spec.err" || rc=$?
    if [ "$rc" != 1 ]; then
        echo "FAIL: $spec gave rc $rc, not 1" >&2; fail=1
    fi
    if [ -s "$work/$spec.out" ]; then
        echo "FAIL: $spec printed a list" >&2; fail=1
    fi
    grep -q "has no kernel_args array" "$work/$spec.err" ||
        { echo "FAIL: $spec was not refused by name" >&2; fail=1; }
done
# 4c. A mixed-quote header is a bad table header, not merely a name
# that matches nothing: tomllib rejects ["payload'] ("Illegal
# character" on the unterminated basic string), so the refusal is
# the bad-header channel and nothing is printed.
printf '%s\n' '["payload'"'"']' 'kernel_args=["-v"]' >"$work/badhdr.toml"
rc=0; "$tool" "$work/badhdr.toml" >"$work/badhdr.out" 2>"$work/badhdr.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: badhdr gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/badhdr.out" ]; then
    echo "FAIL: badhdr printed a list" >&2; fail=1
fi
grep -q "bad table header" "$work/badhdr.err" ||
    { echo "FAIL: badhdr was not refused by name" >&2; fail=1; }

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
if [ -s "$work/absent.out" ]; then
    echo "FAIL: a missing file printed a list" >&2; fail=1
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
if [ -s "$work/argc0.out" ]; then
    echo "FAIL: zero arguments printed a list" >&2; fail=1
fi
grep -q "usage:" "$work/argc0.err" ||
    { echo "FAIL: zero arguments were not refused by name" >&2; fail=1; }
rc=0; "$tool" "$work/one.toml" "$work/board.toml" >"$work/argc2.out" 2>"$work/argc2.err" || rc=$?
if [ "$rc" != 2 ]; then
    echo "FAIL: two arguments gave rc $rc, not 2" >&2; fail=1
fi
if [ -s "$work/argc2.out" ]; then
    echo "FAIL: two arguments printed a list" >&2; fail=1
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
    if [ -s "$work/unread.out" ]; then
        echo "FAIL: an unreadable file printed a list" >&2; fail=1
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

# 19. An escaped quote decodes to a bare '"' in the value, and run.sh
#     refuses '"' in a boot arg: malformed here at the source, rc 1,
#     nothing on stdout.
cat >"$work/escaped.toml" <<'EOF'
[payload]
kernel_args = ["a\"b", "-v"]
EOF
rc=0; "$tool" "$work/escaped.toml" >"$work/esc.out" 2>"$work/esc.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: an escaped-quote value gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/esc.out" ]; then
    echo "FAIL: an escaped-quote value printed a partial list" >&2; fail=1
fi
grep -q "malformed kernel_args array" "$work/esc.err" ||
    { echo "FAIL: an escaped-quote value was not refused by name" >&2; fail=1; }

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
grep -q "unterminated array" "$work/ur.err" ||
    { echo "FAIL: an unclosed root array was not refused by name" >&2; fail=1; }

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

# 23. A backslash escape decodes to a bare '\' in the value, which
#     run.sh refuses in a boot arg: malformed here, rc 1, empty stdout.
cat >"$work/backslash.toml" <<'EOF'
[payload]
kernel_args = ["a\\b", "-v"]
EOF
rc=0; "$tool" "$work/backslash.toml" >"$work/bs.out" 2>"$work/bs.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: a backslash value gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/bs.out" ]; then
    echo "FAIL: a backslash value printed a partial list" >&2; fail=1
fi
grep -q "malformed kernel_args array" "$work/bs.err" ||
    { echo "FAIL: a backslash value was not refused by name" >&2; fail=1; }

# 24. Any other backslash pair is not a plain boot arg: \n is malformed,
#     not passed through literally.
cat >"$work/literaln.toml" <<'EOF'
[payload]
kernel_args = ["a\nb", "-v"]
EOF
rc=0; "$tool" "$work/literaln.toml" >"$work/ln.out" 2>"$work/ln.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: a backslash-n value gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/ln.out" ]; then
    echo "FAIL: a backslash-n value printed a partial list" >&2; fail=1
fi
grep -q "malformed kernel_args array" "$work/ln.err" ||
    { echo "FAIL: a backslash-n value was not refused by name" >&2; fail=1; }

# 25. A single-quoted literal keeps its backslash and quote, so 'a\"b'
#     is a value run.sh refuses: malformed here, rc 1, empty stdout.
cat >"$work/literalquote.toml" <<'EOF'
[payload]
kernel_args = ['a\"b', "-v"]
EOF
rc=0; "$tool" "$work/literalquote.toml" >"$work/lq.out" 2>"$work/lq.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: a literal backslash-quote value gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/lq.out" ]; then
    echo "FAIL: a literal backslash-quote value printed a partial list" >&2; fail=1
fi
grep -q "malformed kernel_args array" "$work/lq.err" ||
    { echo "FAIL: a literal backslash-quote value was not refused by name" >&2; fail=1; }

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

# 27+. Audit pins: shapes the parser accepts or refuses deliberately.
# expect_ok NAME WANT LABEL reads the file body from stdin.
expect_ok() {
    _n=$1; _want=$2; _label=$3
    cat >"$work/$_n.toml"
    _got=$("$tool" "$work/$_n.toml" 2>"$work/$_n.err") || { echo "FAIL: $_label rejected" >&2; fail=1; return; }
    [ "$_got" = "$_want" ] || { echo "FAIL: $_label: got '$_got'" >&2; fail=1; }
}
# expect_rc NAME RC LABEL PATTERN reads the file body from stdin.
expect_rc() {
    _n=$1; _want=$2; _label=$3; _pat=$4
    cat >"$work/$_n.toml"
    _rc=0; "$tool" "$work/$_n.toml" >"$work/$_n.out" 2>"$work/$_n.err" || _rc=$?
    [ "$_rc" = "$_want" ] || { echo "FAIL: $_label gave rc $_rc, not $_want" >&2; fail=1; }
    if [ -s "$work/$_n.out" ]; then
        echo "FAIL: $_label printed a list" >&2; fail=1
    fi
    grep -q "$_pat" "$work/$_n.err" ||
        { echo "FAIL: $_label was not refused by name" >&2; fail=1; }
}

expect_ok indented '-v' 'indented header and key' <<'EOF'
  [payload]
  kernel_args = ["-v"]
EOF

printf '[payload]\nkernel_args\t=\t["-v"]\n' >"$work/tabkey.toml"
want='-v'
got=$("$tool" "$work/tabkey.toml") || { echo "FAIL: tabbed key rejected" >&2; fail=1; }
[ "$got" = "$want" ] || { echo "FAIL: tabbed key: got '$got'" >&2; fail=1; }

expect_ok nospace 'x' 'no-space key' <<'EOF'
[payload]
kernel_args=["x"]
EOF

printf '[\tpayload\t]\nkernel_args=["-v"]\n' >"$work/tabhdr.toml"
got=$("$tool" "$work/tabhdr.toml") || { echo "FAIL: tabbed header rejected" >&2; fail=1; }
[ "$got" = '-v' ] || { echo "FAIL: tabbed header: got '$got'" >&2; fail=1; }

expect_ok hdrquote '-v' 'quoted header' <<'EOF'
[ "payload" ]
kernel_args=["-v"]
EOF

expect_ok hdrcomment '-v' 'header trailing comment' <<'EOF'
[payload] # hi
kernel_args=["-v"]
EOF

expect_rc rootunclosed 1 'root unclosed at EOF' 'unterminated array' <<'EOF'
kernel_args=["-v"
EOF

expect_rc rootunterm 1 'root unterminated string' 'malformed kernel_args array' <<'EOF'
kernel_args=["x]
EOF

expect_ok samedup '-v' 'same-section duplicate' <<'EOF'
[payload]
kernel_args=["-v"]
kernel_args=["wrong"]
EOF

expect_ok ignoredunterm '-v' 'ignored-section unterminated after valid payload' <<'EOF'
[payload]
kernel_args=["-v"]
[other]
kernel_args=["x]
EOF

printf '[payload]\r\nkernel_args=["-v"]\r\n' >"$work/crlf.toml"
got=$("$tool" "$work/crlf.toml") || { echo "FAIL: CRLF file rejected" >&2; fail=1; }
[ "$got" = '-v' ] || { echo "FAIL: CRLF file: got '$got'" >&2; fail=1; }

printf '[payload]\nkernel_args=["-v"]' >"$work/nonl.toml"
got=$("$tool" "$work/nonl.toml") || { echo "FAIL: no-final-newline file rejected" >&2; fail=1; }
[ "$got" = '-v' ] || { echo "FAIL: no-final-newline file: got '$got'" >&2; fail=1; }

expect_ok contlines '-v y' 'comment and blank continuation' <<'EOF'
[payload]
kernel_args=["-v",
# note ] "x"

"y"]
EOF

expect_ok sqhash 'a#b x]y -v' 'single-quoted hash and bracket values' <<'EOF'
[payload]
kernel_args=['a#b','x]y','-v']
EOF

# [pay load] is not a dotted key at all (tomllib: "Expected ']' at
# the end of a table declaration"), so it refuses as a bad header,
# not as a valid non-payload table holding no array.
expect_rc payspace 1 'spaced payload name' 'bad table header' <<'EOF'
[pay load]
kernel_args=["-v"]
EOF

expect_ok sqhdr '-v' 'single-quoted payload header' <<'EOF'
kernel_args=["root"]
['payload']
kernel_args=["-v"]
EOF

printf '\357\273\277kernel_args=["root"]\n[payload]\nkernel_args=["-v"]\n' >"$work/bom.toml"
got=$("$tool" "$work/bom.toml") || { echo "FAIL: BOM file rejected" >&2; fail=1; }
[ "$got" = '-v' ] || { echo "FAIL: BOM file: got '$got'" >&2; fail=1; }

expect_rc hdrnoend 1 'header without close' 'bad table header' <<'EOF'
[payload
kernel_args=["-v"]
EOF

expect_rc hdrempty 1 'empty header' 'bad table header' <<'EOF'
[]
kernel_args=["-v"]
EOF

expect_rc hdrjunk 1 'header junk after close' 'bad table header' <<'EOF'
[payload] junk
kernel_args=["-v"]
EOF

expect_rc hdrdouble 1 'header double close' 'bad table header' <<'EOF'
[payload]]
kernel_args=["-v"]
EOF

# Round-7: two spaces of padding inside the brackets still name the
# payload section (the strip is *-wide, not exactly-one), and a bad
# header while an array is open refuses as the header, not as the
# unterminated array (END checks bad_hdr before bad_arr).
expect_ok hdr2lead '-v' 'two leading spaces in header' <<'EOF'
[  payload ]
kernel_args=["-v"]
EOF

expect_ok hdr2trail '-v' 'two trailing spaces in header' <<'EOF'
[payload  ]
kernel_args=["-v"]
EOF

expect_rc r7bothflags 1 'bad header while array open' 'bad table header' <<'EOF'
kernel_args=["wrong"
[payload junk
kernel_args=["-v"]
EOF

expect_ok wrapeq '-v x' 'array opening on the next line' <<'EOF'
[payload]
kernel_args=
["-v","x"]
EOF

expect_ok wrapeqcomment '-v' 'array opening after a comment' <<'EOF'
[payload]
kernel_args = # c
["-v"]
EOF

expect_ok quotedkey '-v' 'quoted key' <<'EOF'
"kernel_args"=["-v"]
EOF

expect_ok dottedkey '-v' 'dotted payload key' <<'EOF'
payload.kernel_args=["-v"]
EOF

# Round-8: the wrap-to-next-line opening applies to the dotted and
# root branches too, not only the payload-table branch (wrapeq).
expect_ok dottedwrap '-v' 'dotted array opening on the next line' <<'EOF'
payload.kernel_args=
["-v"]
EOF

expect_ok rootwrap '-v' 'root array opening on the next line' <<'EOF'
kernel_args=
["-v"]
EOF

# Round-8: a lone comma is malformed in the dotted and root branches
# too, refused by name rather than reported as absent.
expect_rc dottedcomma 1 'dotted lone comma' 'malformed kernel_args array' <<'EOF'
payload.kernel_args=[,]
EOF

expect_rc rootcomma 1 'root lone comma' 'malformed kernel_args array' <<'EOF'
kernel_args=[,]
EOF

# Round-8: a multi-segment key under [payload] is not the payload
# array; the table holds no kernel_args array.
expect_rc paymulti 1 'payload-table multi-segment key' 'has no kernel_args array' <<'EOF'
[payload]
kernel_args.x=["-v"]
EOF

# Round-8: an over-long closed payload list followed by an unclosed
# array refuses as unterminated, not plain malformed (END order).
{
    printf 'payload.kernel_args=["'
    printf 'a%.0s' $(seq 1024)
    printf '"]\nkernel_args=["-v"\n'
} >"$work/endorder.toml"
rc=0; "$tool" "$work/endorder.toml" >"$work/endorder.out" 2>"$work/endorder.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: over-long closed list plus unclosed array gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/endorder.out" ]; then
    echo "FAIL: over-long closed list plus unclosed array printed a list" >&2; fail=1
fi
grep -q "(unterminated array)" "$work/endorder.err" ||
    { echo "FAIL: over-long closed list plus unclosed array was not refused as unterminated" >&2; fail=1; }

expect_rc triple 1 'triple-quoted value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["""-v"""]
EOF

rc=0; "$tool" "$work" >"$work/dir.out" 2>"$work/dir.err" || rc=$?
if [ "$rc" != 2 ]; then
    echo "FAIL: a directory argument gave rc $rc, not 2" >&2; fail=1
fi
if [ -s "$work/dir.out" ]; then
    echo "FAIL: a directory argument printed a list" >&2; fail=1
fi
grep -q "not a regular file" "$work/dir.err" ||
    { echo "FAIL: a directory argument was not refused by name" >&2; fail=1; }

expect_rc spaceval 1 'space inside a value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a b","-v"]
EOF

printf '[payload]\nkernel_args=["a\tb"]\n' >"$work/tabval.toml"
rc=0; "$tool" "$work/tabval.toml" >"$work/tabval.out" 2>"$work/tabval.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: a tab inside a value gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/tabval.out" ]; then
    echo "FAIL: a tab inside a value printed a list" >&2; fail=1
fi
grep -q "malformed kernel_args array" "$work/tabval.err" ||
    { echo "FAIL: a tab inside a value was not refused by name" >&2; fail=1; }

expect_rc metaval 1 'semicolon inside a value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v;id"]
EOF

expect_rc quoteval 1 'single quote inside a value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a'b"]
EOF

expect_rc emptyel 1 'empty-string element' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a","","b"]
EOF

expect_rc nummixed 1 'number element' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v",42]
EOF

expect_rc misscomma 1 'missing comma' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v" "x"]
EOF

expect_rc afterclose 1 'junk after the closing bracket' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v"] "bogus"]
EOF

expect_rc dupinside 1 'duplicate key inside an open array' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v",
kernel_args=["wrong"]
EOF

expect_rc noopen 1 'missing opening bracket' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args="-v"]
EOF

expect_rc rootbare 1 'root array with a bare payload header' 'has no kernel_args array' <<'EOF'
kernel_args=["root"]
[payload]
title="x"
EOF

expect_ok trailcomma '-v' 'trailing comma' <<'EOF'
[payload]
kernel_args=["-v",]
EOF

# Round-2 audit pins: every rejected metacharacter on its own (a combined
# fixture cannot kill single-char mutants of the L137 alphabet).
expect_rc metadollar 1 'dollar value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a$b","-v"]
EOF

expect_rc metapipe 1 'pipe value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a|b","-v"]
EOF

expect_rc metaamp 1 'ampersand value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a&b","-v"]
EOF

expect_rc metaless 1 'less-than value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a<b","-v"]
EOF

expect_rc metagreater 1 'greater-than value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a>b","-v"]
EOF

expect_rc metaparenopen 1 'open-paren value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a(b","-v"]
EOF

expect_rc metaparenclose 1 'close-paren value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a)b","-v"]
EOF

expect_rc metabacktick 1 'backtick value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["a`b","-v"]
EOF

expect_ok sqkey '-v' 'single-quoted literal key' <<'EOF'
[payload]
'kernel_args'=["-v"]
EOF

expect_ok dottedspaced '-v' 'spaced dotted key' <<'EOF'
payload . kernel_args=["-v"]
EOF

expect_rc spacedbarekey 1 'spaced bare key' 'has no kernel_args array' <<'EOF'
kernel_ args=["-v"]
EOF

expect_ok indhdrroot '-v' 'indented payload header overrides root' <<'EOF'
kernel_args=["root"]
  [payload]
kernel_args=["-v"]
EOF

expect_rc dottedinside 1 'dotted key inside an open array' 'malformed kernel_args array' <<'EOF'
payload.kernel_args=["-v",
payload.kernel_args=["wrong"]
EOF

expect_rc rootinside 1 'bare key inside an open root array' 'malformed kernel_args array' <<'EOF'
kernel_args=["-v",
kernel_args=["wrong"]
EOF

expect_ok dotteddup '-v' 'duplicate dotted key keeps the first' <<'EOF'
payload.kernel_args=["-v"]
payload.kernel_args=["wrong"]
EOF

expect_ok dottedbare '-v' 'dotted key then bare payload header' <<'EOF'
payload.kernel_args=["-v"]
[payload]
EOF

expect_ok quoteddottedkey '-v' 'quoted dotted key' <<'EOF'
"payload"."kernel_args"=["-v"]
EOF

expect_ok quotedpayloadkey '-v' 'quoted key under payload header' <<'EOF'
[payload]
"kernel_args"=["-v"]
EOF

expect_rc noopennext 1 'quoted value then bracket on next line' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args="-v"
["x"]
EOF

expect_rc segjunk 1 'junk before first value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=[junk"-v"]
EOF

expect_rc segcomma 1 'comma before first value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=[,"-v"]
EOF

expect_rc splitdoublecomma 1 'double comma across lines' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v",
,"x"]
EOF

expect_rc onlycomma 1 'lone comma array' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=[,]
EOF

expect_rc doubletrailcomma 1 'double trailing comma' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v",,]
EOF

expect_rc afterjunk 1 'bare junk after the closing bracket' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v"] junk
EOF

expect_rc contjunk 1 'bare word on a continuation line' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v",
junk
"x"]
EOF

expect_rc commaline 1 'comma alone on a continuation line' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v",
,
"x"]
EOF

expect_rc splitcommas 1 'split double comma' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v"
,,
,"x"]
EOF

expect_rc bracketeq 1 'bracket before equals' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=]=
["-v"]
EOF

expect_rc junkbeforeopen 1 'junk before the opening bracket' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=
junk
["-v"]
EOF

expect_ok triplecomment '-v' 'triple quotes in a trailing comment' <<'EOF'
[payload]
kernel_args=["-v"] # """
EOF

expect_ok triplesqcomment '-v' 'triple single quotes in a trailing comment' <<'EOF'
[payload]
kernel_args=["-v"] # '''
EOF

expect_ok dottedshadow '-v' 'dotted key under another table is ignored' <<'EOF'
[other]
payload.kernel_args=["wrong"]
[payload]
kernel_args=["-v"]
EOF

expect_ok dottednested '-v' 'dotted key nested under payload is ignored' <<'EOF'
[payload]
payload.kernel_args=["wrong"]
kernel_args=["-v"]
EOF

# printf-built fixtures: control char, BOM-root, CRLF continuation, length cap.
printf '[payload]\nkernel_args=["a\001b"]\n' >"$work/cntrl.toml"
rc=0; "$tool" "$work/cntrl.toml" >"$work/cntrl.out" 2>"$work/cntrl.err" || rc=$?
[ "$rc" = 1 ] || { echo "FAIL: control-char value gave rc $rc, not 1" >&2; fail=1; }
[ -s "$work/cntrl.out" ] && { echo "FAIL: control-char value printed a list" >&2; fail=1; }
grep -q "malformed kernel_args array" "$work/cntrl.err" ||
    { echo "FAIL: control-char value was not refused by name" >&2; fail=1; }

printf '\357\273\277kernel_args=["-v"]\n' >"$work/bomroot.toml"
got=$("$tool" "$work/bomroot.toml") || { echo "FAIL: BOM root-only file rejected" >&2; fail=1; }
[ "$got" = '-v' ] || { echo "FAIL: BOM root-only: got '$got'" >&2; fail=1; }

printf '[payload]\r\nkernel_args=["-v",\r\n"x"]\r\n' >"$work/crlfmod.toml"
got=$("$tool" "$work/crlfmod.toml") || { echo "FAIL: CRLF continuation file rejected" >&2; fail=1; }
[ "$got" = '-v x' ] || { echo "FAIL: CRLF continuation: got '$got'" >&2; fail=1; }

longval=$(head -c 1024 /dev/zero | tr '\0' 'a')
printf '[payload]\nkernel_args=["%s"]\n' "$longval" >"$work/toolong.toml"
rc=0; "$tool" "$work/toolong.toml" >"$work/toolong.out" 2>"$work/toolong.err" || rc=$?
[ "$rc" = 1 ] || { echo "FAIL: 1024-byte joined list gave rc $rc, not 1" >&2; fail=1; }
[ -s "$work/toolong.out" ] && { echo "FAIL: 1024-byte joined list printed" >&2; fail=1; }
grep -q "malformed kernel_args array" "$work/toolong.err" ||
    { echo "FAIL: 1024-byte joined list was not refused by name" >&2; fail=1; }

longval=$(head -c 1023 /dev/zero | tr '\0' 'a')
printf '[payload]\nkernel_args=["%s"]\n' "$longval" >"$work/longok.toml"
got=$("$tool" "$work/longok.toml") || { echo "FAIL: 1023-byte joined list rejected" >&2; fail=1; }
[ "$got" = "$longval" ] || { echo "FAIL: 1023-byte joined list: length ${#got}" >&2; fail=1; }

# Round-3 pins: quoted-key segments are literal, the length cap counts
# bytes, a bare operand cannot become an awk assignment/stdin, and only
# a blank/comment may precede the opening bracket.
expect_ok qshadow '-v' 'quoted dotted-shadow key does not shadow payload' <<'EOF'
"payload.kernel_args"=["wrong"]
[payload]
kernel_args=["-v"]
EOF

expect_ok sqshadow '-v' 'single-quoted dotted-shadow key does not shadow payload' <<'EOF'
'payload.kernel_args'=["wrong"]
[payload]
kernel_args=["-v"]
EOF

expect_rc qspacekey 1 'spaces inside a quoted key are literal' 'has no kernel_args array' <<'EOF'
[payload]
" kernel_args "=["-v"]
EOF

expect_rc qtrailspace 1 'trailing space inside a quoted key is literal' 'has no kernel_args array' <<'EOF'
[payload]
"kernel_args "=["-v"]
EOF

expect_rc qpayspace 1 'space inside a quoted dotted segment is literal' 'has no kernel_args array' <<'EOF'
"pay load.kernel_args"=["-v"]
EOF

expect_rc hdrspacequote 1 'spaces inside a quoted header are literal' 'has no kernel_args array' <<'EOF'
[" payload "]
kernel_args=["-v"]
EOF

expect_rc traildotkey 1 'trailing dot in a quoted key' 'has no kernel_args array' <<'EOF'
"kernel_args".=["-v"]
EOF

expect_rc preopenjunk 1 'junk=a=b before the opening bracket' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=
junk=1
["-v"]
EOF

expect_rc preopeneq 1 'bare equals before the opening bracket' 'malformed kernel_args array' <<'EOF'
kernel_args=
=
["-v"]
EOF

expect_rc unclosedq 1 'unclosed quote before the opening bracket' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=
"x=
["-v"]
EOF

expect_rc doublecomma1 1 'double comma on one line' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v",, "x"]
EOF

expect_rc squadlead 1 'single quote at the start of a value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["'ab"]
EOF

expect_ok acceptset 'a*b?c:d/e[f{g}h~i!j%k,l@m^n' 'accept-set complement of the refused alphabet' <<'EOF'
[payload]
kernel_args=["a*b?c:d/e[f{g}h~i!j%k,l@m^n"]
EOF

printf 'kernel_args=["root"]\n\357\273\277[payload]\nkernel_args=["-v"]\n' >"$work/bomline2.toml"
got=$("$tool" "$work/bomline2.toml") || { echo "FAIL: line-2 BOM file rejected" >&2; fail=1; }
[ "$got" = 'root' ] || { echo "FAIL: line-2 BOM is not stripped (only a leading BOM is): got '$got'" >&2; fail=1; }

# The output carries its trailing newline (command substitution in
# expect_ok hides it): exactly one line.
"$tool" "$work/longok.toml" >"$work/nl.out" 2>/dev/null || { echo "FAIL: newline pin run rejected" >&2; fail=1; }
[ "$(wc -l <"$work/nl.out" | tr -d ' ')" = 1 ] ||
    { echo "FAIL: output is not exactly one line" >&2; fail=1; }
[ "$(tail -c 1 "$work/nl.out" | od -An -tx1 | tr -d ' \n')" = 0a ] ||
    { echo "FAIL: output does not end with a newline" >&2; fail=1; }

# A slashless operand must name its file, never an awk assignment or
# stdin: stdin here carries a different list and must stay unread.
mkdir -p "$work/inj"
printf '[payload]\nkernel_args=["fromfile"]\n' >"$work/inj/a=b"
printf '[payload]\nkernel_args=["fromdashfile"]\n' >"$work/inj/-"
printf '[payload]\nkernel_args=["fromstdin"]\n' >"$work/inj/other.toml"
rc=0; (cd "$work/inj" && "$tool" 'a=b' <other.toml >out1 2>err1) || rc=$?
[ "$rc" = 0 ] && grep -qxF 'fromfile' "$work/inj/out1" ||
    { echo "FAIL: bare a=b operand gave rc $rc or read stdin instead of its file" >&2; fail=1; }
rc=0; (cd "$work/inj" && "$tool" - <other.toml >out2 2>err2) || rc=$?
[ "$rc" = 0 ] && grep -qxF 'fromdashfile' "$work/inj/out2" ||
    { echo "FAIL: bare - operand gave rc $rc or read stdin instead of its file" >&2; fail=1; }

# The 1023 cap counts bytes, not characters, payload and root alike:
# 511 two-byte chars (1022 bytes) pass, 512 (1024 bytes) refuse.
ebyte=$(printf '\303\251')
emb511=""; _i=0
while [ "$_i" -lt 511 ]; do emb511="$emb511$ebyte"; _i=$((_i + 1)); done
emb512="$emb511$ebyte"
printf '[payload]\nkernel_args=["%s"]\n' "$emb512" >"$work/mb512.toml"
rc=0; "$tool" "$work/mb512.toml" >"$work/mb512.out" 2>"$work/mb512.err" || rc=$?
[ "$rc" = 1 ] || { echo "FAIL: 512 multibyte chars (1024 bytes) payload gave rc $rc, not 1" >&2; fail=1; }
[ -s "$work/mb512.out" ] && { echo "FAIL: 512 multibyte payload printed a list" >&2; fail=1; }
grep -q "malformed kernel_args array" "$work/mb512.err" ||
    { echo "FAIL: 512 multibyte payload was not refused by name" >&2; fail=1; }
printf '[payload]\nkernel_args=["%s"]\n' "$emb511" >"$work/mb511.toml"
got=$("$tool" "$work/mb511.toml") || { echo "FAIL: 511 multibyte chars payload rejected" >&2; fail=1; }
[ "$got" = "$emb511" ] || { echo "FAIL: 511 multibyte payload list changed" >&2; fail=1; }
printf 'kernel_args=["%s"]\n' "$emb512" >"$work/mbroot512.toml"
rc=0; "$tool" "$work/mbroot512.toml" >"$work/mbroot512.out" 2>"$work/mbroot512.err" || rc=$?
[ "$rc" = 1 ] || { echo "FAIL: 512 multibyte chars root gave rc $rc, not 1" >&2; fail=1; }
printf 'kernel_args=["%s"]\n' "$emb511" >"$work/mbroot511.toml"
got=$("$tool" "$work/mbroot511.toml") || { echo "FAIL: 511 multibyte chars root rejected" >&2; fail=1; }
[ "$got" = "$emb511" ] || { echo "FAIL: 511 multibyte root list changed" >&2; fail=1; }

# Root length boundaries mirror the payload ones, and the root guard's
# conditions name their case: a bare [payload] makes an overlong root
# "has no kernel_args array", not "malformed"; a later dotted payload
# array overrides the overlong root entirely.
longval=$(head -c 1024 /dev/zero | tr '\0' 'a')
printf 'kernel_args=["%s"]\n' "$longval" >"$work/rootlong.toml"
rc=0; "$tool" "$work/rootlong.toml" >"$work/rootlong.out" 2>"$work/rootlong.err" || rc=$?
[ "$rc" = 1 ] || { echo "FAIL: 1024-byte root list gave rc $rc, not 1" >&2; fail=1; }
grep -q "malformed kernel_args array" "$work/rootlong.err" ||
    { echo "FAIL: 1024-byte root list was not refused by name" >&2; fail=1; }
printf 'kernel_args=["%s"]\n[payload]\ntitle="x"\n' "$longval" >"$work/rootlongbare.toml"
rc=0; "$tool" "$work/rootlongbare.toml" >"$work/rootlongbare.out" 2>"$work/rootlongbare.err" || rc=$?
[ "$rc" = 1 ] || { echo "FAIL: overlong root under a bare payload gave rc $rc, not 1" >&2; fail=1; }
grep -q "has no kernel_args array" "$work/rootlongbare.err" ||
    { echo "FAIL: overlong root under a bare payload was not refused by the has-no name" >&2; fail=1; }
printf 'kernel_args=["%s"]\npayload.kernel_args=["-v"]\n' "$longval" >"$work/rootlongdotted.toml"
got=$("$tool" "$work/rootlongdotted.toml") || { echo "FAIL: overlong root with a dotted payload override rejected" >&2; fail=1; }
[ "$got" = '-v' ] || { echo "FAIL: dotted payload override of an overlong root: got '$got'" >&2; fail=1; }
longval=$(head -c 1023 /dev/zero | tr '\0' 'a')
printf 'kernel_args=["%s"]\n' "$longval" >"$work/rootok.toml"
got=$("$tool" "$work/rootok.toml") || { echo "FAIL: 1023-byte root list rejected" >&2; fail=1; }
[ "$got" = "$longval" ] || { echo "FAIL: 1023-byte root list changed" >&2; fail=1; }

# Round-4 pins: segment-separator and continuation shapes a weakened
# keyparse/tail scan would silently accept or refuse.
printf 'payload.\tkernel_args=["-v"]\n' >"$work/tabdot.toml"
got=$("$tool" "$work/tabdot.toml" 2>"$work/tabdot.err") || { echo "FAIL: tab after dotted dot rejected" >&2; fail=1; }
[ "$got" = '-v' ] || { echo "FAIL: tab after dotted dot: got '$got'" >&2; fail=1; }

expect_rc badesc 1 'invalid escape in quoted key' 'has no kernel_args array' <<'EOF'
[payload]
"kern\el_args"=["kernel_args"]
EOF

expect_rc seg2quote 1 'quote in second bare segment' 'has no kernel_args array' <<'EOF'
kernel_args.x"y=["-v"]
EOF

expect_rc doubledot 1 'double dot after kernel_args' 'has no kernel_args array' <<'EOF'
kernel_args..=["-v"]
EOF

expect_rc segjunk2 1 'junk after dotted segment' 'has no kernel_args array' <<'EOF'
payload.kernel_args junk=["-v"]
EOF

expect_ok openalone '-v' 'opening bracket alone on line' <<'EOF'
[payload]
kernel_args=[
"-v"]
EOF

expect_rc junk1 1 'one-char junk after close' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v"]x
EOF

printf '[payload]\nkernel_args=\n\t\n["-v"]\n' >"$work/preopentab.toml"
got=$("$tool" "$work/preopentab.toml" 2>"$work/preopentab.err") || { echo "FAIL: tab-only line before opening bracket rejected" >&2; fail=1; }
[ "$got" = '-v' ] || { echo "FAIL: tab-only line before opening bracket: got '$got'" >&2; fail=1; }

# Round-5 pins: exact refusal channels a weakened guard would blur
# (fifo read instead of refused, a second stderr line appended to a
# named refusal, usage text drift, a readable read-only file refused).
mkfifo "$work/fifo.toml"
_rc=0; "$tool" "$work/fifo.toml" >"$work/fifo.out" 2>"$work/fifo.err" || _rc=$?
[ "$_rc" = 2 ] || { echo "FAIL: fifo gave rc $_rc, not 2" >&2; fail=1; }
[ -s "$work/fifo.out" ] && { echo "FAIL: fifo printed a list" >&2; fail=1; }
printf 'kernel-args: not a regular file: %s\n' "$work/fifo.toml" >"$work/fifo.want"
cmp -s "$work/fifo.want" "$work/fifo.err" ||
    { echo "FAIL: fifo refusal stderr wrong" >&2; fail=1; }

printf '[payload]\nkernel_args=["-v", "serial=0]\n' >"$work/malformed.toml"
_rc=0; "$tool" "$work/malformed.toml" >"$work/malformed.out" 2>"$work/malformed.err" || _rc=$?
[ "$_rc" = 1 ] || { echo "FAIL: malformed array gave rc $_rc, not 1" >&2; fail=1; }
[ -s "$work/malformed.out" ] && { echo "FAIL: malformed array printed a list" >&2; fail=1; }
printf 'kernel-args: malformed kernel_args array in %s\n' "$work/malformed.toml" >"$work/malformed.want"
cmp -s "$work/malformed.want" "$work/malformed.err" ||
    { echo "FAIL: malformed array stderr not exact" >&2; fail=1; }

_rc=0; "$tool" >"$work/usage.out" 2>"$work/usage.err" || _rc=$?
[ "$_rc" = 2 ] || { echo "FAIL: no-args gave rc $_rc, not 2" >&2; fail=1; }
[ -s "$work/usage.out" ] && { echo "FAIL: no-args printed a list" >&2; fail=1; }
printf 'usage: %s BOARD.TOML\n' "$tool" >"$work/usage.want"
cmp -s "$work/usage.want" "$work/usage.err" ||
    { echo "FAIL: usage stderr wrong" >&2; fail=1; }

printf 'kernel_args."x=["-v"]\n' >"$work/dottedjunk.toml"
_rc=0; "$tool" "$work/dottedjunk.toml" >"$work/dottedjunk.out" 2>"$work/dottedjunk.err" || _rc=$?
[ "$_rc" = 1 ] || { echo "FAIL: dottedjunk gave rc $_rc, not 1" >&2; fail=1; }
[ -s "$work/dottedjunk.out" ] && { echo "FAIL: dottedjunk printed a list" >&2; fail=1; }
printf 'kernel-args: %s has no kernel_args array\n' "$work/dottedjunk.toml" >"$work/dottedjunk.want"
cmp -s "$work/dottedjunk.want" "$work/dottedjunk.err" ||
    { echo "FAIL: dottedjunk stderr not exact" >&2; fail=1; }

printf '[payload]\nkernel_args=\n@\n["-v"]\n' >"$work/atpre.toml"
_rc=0; "$tool" "$work/atpre.toml" >"$work/atpre.out" 2>"$work/atpre.err" || _rc=$?
[ "$_rc" = 1 ] || { echo "FAIL: at-before-open gave rc $_rc, not 1" >&2; fail=1; }
[ -s "$work/atpre.out" ] && { echo "FAIL: at-before-open printed a list" >&2; fail=1; }
printf 'kernel-args: malformed kernel_args array in %s\n' "$work/atpre.toml" >"$work/atpre.want"
cmp -s "$work/atpre.want" "$work/atpre.err" ||
    { echo "FAIL: at-before-open stderr not exact" >&2; fail=1; }

printf '[payload]\nkernel_args=[\n@\n"-v"]\n' >"$work/atinside.toml"
_rc=0; "$tool" "$work/atinside.toml" >"$work/atinside.out" 2>"$work/atinside.err" || _rc=$?
[ "$_rc" = 1 ] || { echo "FAIL: at-inside gave rc $_rc, not 1" >&2; fail=1; }
[ -s "$work/atinside.out" ] && { echo "FAIL: at-inside printed a list" >&2; fail=1; }
printf 'kernel-args: malformed kernel_args array in %s\n' "$work/atinside.toml" >"$work/atinside.want"
cmp -s "$work/atinside.want" "$work/atinside.err" ||
    { echo "FAIL: at-inside stderr not exact" >&2; fail=1; }

printf '[payload]\nkernel_args=["-v"]\n' >"$work/readonly.toml"
chmod 444 "$work/readonly.toml"
_rc=0; _got=$("$tool" "$work/readonly.toml" 2>"$work/readonly.err") || _rc=$?
[ "$_rc" = 0 ] || { echo "FAIL: read-only file gave rc $_rc, not 0" >&2; fail=1; }
[ "$_got" = '-v' ] || { echo "FAIL: read-only file: got '$_got'" >&2; fail=1; }
[ -s "$work/readonly.err" ] && { echo "FAIL: read-only file printed a diagnostic" >&2; fail=1; }
chmod 644 "$work/readonly.toml"

# Round-6 pins: '.' and '+' are plain boot-arg characters (run.sh
# accepts both, so neither joins the refused alphabet); a comma may
# not trail the closing bracket or precede the opening one; every
# END refusal is a single exact stderr line with rc 1 and no list,
# so an END exit 0 (which would fall through to the has-no-array
# line) is caught; the file-error lines keep their exact colon.
expect_ok dotval 'a.b' 'dot inside a value' <<'EOF'
[payload]
kernel_args=["a.b"]
EOF

expect_ok plusval 'a+b' 'plus inside a value' <<'EOF'
[payload]
kernel_args=["a+b"]
EOF

expect_rc commaafter 1 'comma after close bracket' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v"],
EOF

expect_rc preopencomma 1 'comma before opening bracket' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=
,
["-v"]
EOF

r6_exact() {
    _n=$1; _wantrc=$2; _label=$3; _want=$4
    printf '%s\n' "$_want" >"$work/$_n.want"
    _rc=0; "$tool" "$work/$_n.toml" >"$work/$_n.out" 2>"$work/$_n.err" || _rc=$?
    [ "$_rc" = "$_wantrc" ] || { echo "FAIL: $_label gave rc $_rc, not $_wantrc" >&2; fail=1; }
    [ -s "$work/$_n.out" ] && { echo "FAIL: $_label printed a list" >&2; fail=1; }
    cmp -s "$work/$_n.want" "$work/$_n.err" ||
        { echo "FAIL: $_label stderr not exact" >&2; fail=1; }
}

printf '[payload\nkernel_args=["-v"]\n' >"$work/r6badhdr.toml"
r6_exact r6badhdr 1 'bad table header' \
    "kernel-args: malformed kernel_args array (bad table header) in $work/r6badhdr.toml"

printf 'kernel_args=["wrong"\n[payload]\nkernel_args=["-v"]\n' >"$work/r6badarr.toml"
r6_exact r6badarr 1 'unclosed root at a table header' \
    "kernel-args: malformed kernel_args array (unterminated array) in $work/r6badarr.toml"

printf '[payload]\nkernel_args=["-v"\n' >"$work/r6inside.toml"
r6_exact r6inside 1 'unclosed payload at EOF' \
    "kernel-args: malformed kernel_args array (unterminated array) in $work/r6inside.toml"

longval=$(head -c 1024 /dev/zero | tr '\0' 'a')
printf '[payload]\nkernel_args=["%s"]\n' "$longval" >"$work/r6paylen.toml"
r6_exact r6paylen 1 '1024-byte payload list' \
    "kernel-args: malformed kernel_args array in $work/r6paylen.toml"

printf 'kernel_args=["%s"]\n' "$longval" >"$work/r6rootlen.toml"
r6_exact r6rootlen 1 '1024-byte root list' \
    "kernel-args: malformed kernel_args array in $work/r6rootlen.toml"

rm -f "$work/r6absent.toml"
r6_exact r6absent 2 'absent file' \
    "kernel-args: no such file: $work/r6absent.toml"

chmod 000 "$work/unreadable.toml"
_rc=0; run_unreadable >"$work/r6unread.out" 2>"$work/r6unread.err" || _rc=$?
chmod 644 "$work/unreadable.toml"
printf 'kernel-args: cannot read %s\n' "$work/unreadable.toml" >"$work/r6unread.want"
[ "$_rc" = 2 ] || { echo "FAIL: unreadable file (round-6 rerun) gave rc $_rc, not 2" >&2; fail=1; }
[ -s "$work/r6unread.out" ] && { echo "FAIL: unreadable file (round-6 rerun) printed a list" >&2; fail=1; }
cmp -s "$work/r6unread.want" "$work/r6unread.err" ||
    { echo "FAIL: unreadable file (round-6 rerun) stderr not exact" >&2; fail=1; }

# Round-9 pins: prefix junk before '[' is not dropped (quoted and
# no-quote paths alike), XNU-hostile token shapes refuse at the
# source, and a ']' inside a quoted table name is content.
expect_rc r9prefixjunkq 1 'junk before opening bracket (quoted path)' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=junk["-no_corpses"]
EOF

expect_rc r9prefixcommaq 1 'comma before opening bracket (quoted path)' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=,["-no_corpses"]
EOF

expect_rc r9prefixjunknq 1 'junk before opening bracket (no-quote path)' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=junk[
"-no_corpses"]
EOF

expect_rc r9prefixcommanq 1 'comma before opening bracket (no-quote path)' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=,[
"-no_corpses"]
EOF

expect_rc r9emptyval 1 'empty-value token' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["serial=", "-no_corpses"]
EOF

expect_rc r9secondeq 1 'second equals in a value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["debug=0x1=2", "-no_corpses"]
EOF

expect_rc r9leadzero 1 'leading-zero numeric value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["cpus=08", "-no_corpses"]
EOF

expect_rc r9dupkey 1 'duplicate key' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["serial=0", "serial=1", "-no_corpses"]
EOF

expect_rc r9spaceadj 1 'space-adjacent equals (leading-equals token)' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["serial", "=0", "-no_corpses"]
EOF

expect_ok r9tokok 'debug=0x14e serial=0 -no_corpses' 'zero and hex values are not leading-zero numerics' <<'EOF'
[payload]
kernel_args=["debug=0x14e", "serial=0", "-no_corpses"]
EOF

expect_ok r9hdrclose '-no_corpses' 'closing bracket inside a quoted header name' <<'EOF'
["x]y"]
[payload]
kernel_args=["-no_corpses"]
EOF

expect_ok r9hdrsqclose '-no_corpses' 'closing bracket inside a single-quoted header name' <<'EOF'
['x]y']
[payload]
kernel_args=["-no_corpses"]
EOF

# Model-fuzz round vs tomllib: F1 unterminated-quote header fallback,
# F2 header inner name as a dotted key, F3 invalid UTF-8 tokens,
# F4a array-table headers.
# F1: tomllib rejects ["payload] (unterminated basic string). The
# old first-']' fallback named a non-payload table and let the root
# list print rc0; a quote-unterminated header is a bad header.
expect_rc f1rootbad 1 'F1 root list then unterminated-quote header' 'bad table header' <<'EOF'
kernel_args=["root"]
["payload]
kernel_args=["-v"]
EOF

expect_rc f1latebad 1 'F1 unterminated-quote header after a valid payload list' 'bad table header' <<'EOF'
[payload]
kernel_args=["-v"]
["x]
EOF

# F2: tomllib rejects "[ ]", "[a.]" and "["a"b"]"; [""] is a valid
# empty quoted key. Bare segments are A-Za-z0-9_- only ([a@b] rejects).
expect_rc f2space 1 'F2 empty bare header name' 'bad table header' <<'EOF'
[ ]
kernel_args=["-v"]
EOF

expect_rc f2traildot 1 'F2 trailing-dot header name' 'bad table header' <<'EOF'
[a.]
kernel_args=["-v"]
EOF

expect_rc f2midjunk 1 'F2 junk after quoted header segment' 'bad table header' <<'EOF'
["a"b"]
kernel_args=["-v"]
EOF

expect_rc f2midjunk2 1 'F2 junk after quoted header segment without a trailing quote' 'bad table header' <<'EOF'
["a"b]
kernel_args=["-v"]
EOF

expect_rc f2badbare 1 'F2 invalid bare header character' 'bad table header' <<'EOF'
[a@b]
kernel_args=["-v"]
EOF

expect_ok f2emptyq '-v' 'F2 empty quoted header name stays valid' <<'EOF'
[""]
kernel_args=["wrong"]
[payload]
kernel_args=["-v"]
EOF

# F4a: tomllib accepts [[other]] array-table headers (spaced, and a
# ']' inside a quoted name is still content); [[other] rejects.
expect_ok f4aother '-v' 'F4a array-table other header' <<'EOF'
[[other]]
kernel_args=["wrong"]
[payload]
kernel_args=["-v"]
EOF

expect_ok f4aspaced '-v' 'F4a spaced array-table header' <<'EOF'
[[ other ]]
[payload]
kernel_args=["-v"]
EOF

expect_ok f4aquotedclose '-v' 'F4a closing bracket inside a quoted array-table name' <<'EOF'
[["x]y"]]
[payload]
kernel_args=["-v"]
EOF

expect_rc f4asingle 1 'F4a array-table header with a single close' 'bad table header' <<'EOF'
[[other]
[payload]
kernel_args=["-v"]
EOF

expect_rc f4apayload 1 'F4a array-table payload is not the payload table' 'has no kernel_args array' <<'EOF'
[[payload]]
kernel_args=["-v"]
EOF

# F3: tomllib rejects invalid UTF-8 in a token outright; the token
# must refuse malformed here, never print verbatim. Valid multibyte
# (2-byte é, 4-byte emoji) still passes.
for spec in f3ff f3overlong f3trunc f3surrogate f3cont; do
    case $spec in
        f3ff) printf '[payload]\nkernel_args=["a\377b"]\n' >"$work/$spec.toml" ;;
        f3overlong) printf '[payload]\nkernel_args=["a\300\257b"]\n' >"$work/$spec.toml" ;;
        f3trunc) printf '[payload]\nkernel_args=["a\303b"]\n' >"$work/$spec.toml" ;;
        f3surrogate) printf '[payload]\nkernel_args=["a\355\240\200b"]\n' >"$work/$spec.toml" ;;
        f3cont) printf '[payload]\nkernel_args=["a\200b"]\n' >"$work/$spec.toml" ;;
    esac
    rc=0; "$tool" "$work/$spec.toml" >"$work/$spec.out" 2>"$work/$spec.err" || rc=$?
    if [ "$rc" != 1 ]; then
        echo "FAIL: $spec gave rc $rc, not 1" >&2; fail=1
    fi
    if [ -s "$work/$spec.out" ]; then
        echo "FAIL: $spec printed a list" >&2; fail=1
    fi
    grep -q "malformed kernel_args array" "$work/$spec.err" ||
        { echo "FAIL: $spec was not refused by name" >&2; fail=1; }
done

printf '[payload]\nkernel_args=["a\303\251b"]\n' >"$work/f3valid2.toml"
got=$("$tool" "$work/f3valid2.toml") || { echo "FAIL: F3 valid 2-byte token rejected" >&2; fail=1; }
[ "$got" = "$(printf 'a\303\251b')" ] || { echo "FAIL: F3 valid 2-byte token changed" >&2; fail=1; }

printf '[payload]\nkernel_args=["a\360\237\230\200b"]\n' >"$work/f3valid4.toml"
got=$("$tool" "$work/f3valid4.toml") || { echo "FAIL: F3 valid 4-byte token rejected" >&2; fail=1; }
[ "$got" = "$(printf 'a\360\237\230\200b')" ] || { echo "FAIL: F3 valid 4-byte token changed" >&2; fail=1; }

# D1: a junk prefix before '[' never ran the ^[[:space:]]*\[ header
# rule, so the tentative root list printed rc0 for a malformed file.
# The attempted-header rule refuses it as a bad table header instead.
expect_rc d1prefix 1 'D1 junk prefix before payload header' 'bad table header' <<'EOF'
kernel_args=["root"]
x[payload]
kernel_args=["-v"]
EOF

printf '\000[payload]\nkernel_args=["-v"]\n' >"$work/d1nul.toml"
rc=0; "$tool" "$work/d1nul.toml" >"$work/d1nul.out" 2>"$work/d1nul.err" || rc=$?
if [ "$rc" != 1 ]; then
    echo "FAIL: D1 NUL-prefixed header gave rc $rc, not 1" >&2; fail=1
fi
if [ -s "$work/d1nul.out" ]; then
    echo "FAIL: D1 NUL-prefixed header printed a list" >&2; fail=1
fi
grep -q "bad table header" "$work/d1nul.err" ||
    { echo "FAIL: D1 NUL-prefixed header was not refused by name" >&2; fail=1; }

# D1 guards: '=' lines, quoted-key lines, and comments keep their
# intended tokens (arr=[, title="[", "[payload]" as a quoted key).
expect_ok d1arr '-v' 'D1 guard ignored arr bracket line' <<'EOF'
[payload]
arr=[1,2]
kernel_args=["-v"]
EOF

expect_ok d1titlebracket '-v' 'D1 guard title bracket string' <<'EOF'
[payload]
title="["
kernel_args=["-v"]
EOF

expect_ok d1quotedkey '-v' 'D1 guard quoted bracket key' <<'EOF'
"[payload]"=["x"]
[payload]
kernel_args=["-v"]
EOF

expect_ok d1comment '-v' 'D1 guard comment bracket prefix' <<'EOF'
# x[payload]
[payload]
kernel_args=["-v"]
EOF

expect_ok r2_08 '-v' 'r2_08 same-line payload string token' <<'EOF'
[payload]
title="[payload]"
kernel_args=["-v"]
EOF

expect_ok r2_09 '[payload]' 'r2_09 bracket token inside kernel_args' <<'EOF'
[payload]
kernel_args=["[payload]"]
EOF

# D2: header/entry shapes inside a triple-quoted value of an ignored
# key are string content: with no real array the file has-no, with a
# real array after it the real list stands.
expect_rc d2fake 1 'D2 fake payload inside multiline title' 'has no kernel_args array' <<'EOF'
title="""
[payload]
kernel_args=["wrong"]
"""
EOF

expect_ok d2real '-v' 'D2 multiline title does not shadow real payload' <<'EOF'
[payload]
title="""
[payload]
kernel_args=["wrong"]
"""
kernel_args=["-v"]
EOF

expect_rc d2sqfake 1 'D2 fake payload inside multiline literal' 'has no kernel_args array' <<'EOF'
title='''
[payload]
kernel_args=["wrong"]
'''
EOF

expect_ok d2sqreal '-v' 'D2 multiline literal does not shadow real payload' <<'EOF'
[payload]
title='''
[payload]
kernel_args=["wrong"]
'''
kernel_args=["-v"]
EOF

expect_ok d2arr '-v' 'D2 multiline string inside an ignored array' <<'EOF'
[payload]
arr=["""
[payload]
kernel_args=["wrong"]
"""]
kernel_args=["-v"]
EOF

expect_ok d2content '-v' 'D2 quotes and escapes inside multiline content' <<'EOF'
[payload]
title="""
a " b "" c \""" d
[payload]
kernel_args=["wrong"]
"""
kernel_args=["-v"]
EOF

expect_ok d2sameline '-v' 'D2 same-line triple title' <<'EOF'
[payload]
title="""x"""
kernel_args=["-v"]
EOF

expect_ok d2samefake '-v' 'D2 same-line triple containing a fake header' <<'EOF'
title="""[payload]"""
[payload]
kernel_args=["-v"]
EOF

expect_ok d2commenttriple '-v' 'D2 triple quotes in a leading comment' <<'EOF'
# """
[payload]
kernel_args=["-v"]
EOF

expect_rc d2eofopen 1 'D2 unterminated multiline string at EOF' 'malformed kernel_args array' <<'EOF'
[payload]
title="""
never closed
EOF

# XNU getval numerics: only lowercase 0x/0b and a '-' sign parse as
# numbers; 0X/0B, a leading-zero octal after '-', and a '+' sign fall
# to a string or octal value XNU does not mean. Refuse at the source,
# while =0, =-0, =-0x10, and lowercase 0x/0b stay legal.
expect_rc numupperx 1 'uppercase 0X hex value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["debug=0X14e", "-v"]
EOF

expect_rc numupperb 1 'uppercase 0B binary value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["x=0B101", "-v"]
EOF

expect_rc numnegoct 1 'negative leading-zero octal value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["x=-010", "-v"]
EOF

expect_rc numplus 1 'plus-signed value' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["x=+5", "-v"]
EOF

expect_ok numneghex 'x=-0x10 -v' 'negative lowercase hex stays legal' <<'EOF'
[payload]
kernel_args=["x=-0x10", "-v"]
EOF

expect_ok numzero 'x=0 -v' 'plain zero stays legal' <<'EOF'
[payload]
kernel_args=["x=0", "-v"]
EOF

expect_ok numlowerb 'x=0b101 -v' 'lowercase binary stays legal' <<'EOF'
[payload]
kernel_args=["x=0b101", "-v"]
EOF

# XNU takes the last of duplicate keys, bare or keyed: cpus=8 then a
# bare cpus flips cpus back to its boolean 1. Register bare tokens
# under their whole name too; distinct bare flags still pass.
expect_rc dupbarekeyed 1 'keyed then bare duplicate name' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["cpus=8", "cpus"]
EOF

expect_rc dupkeyedbare 1 'bare then keyed duplicate name' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["cpus", "cpus=8"]
EOF

expect_rc dupbarebare 1 'repeated bare flag' 'malformed kernel_args array' <<'EOF'
[payload]
kernel_args=["-v", "-v"]
EOF

expect_ok dupdistinct '-v -no_corpses' 'distinct bare flags pass' <<'EOF'
[payload]
kernel_args=["-v", "-no_corpses"]
EOF

# An ignored key may hold a nested array over lines: a continuation
# starting with '[' is array content, not a table header. Depth is
# counted outside strings, comments, and multiline strings; an
# unterminated ignored array, or a stray ']' closing nothing, refuses
# instead of printing the payload section of a malformed file.
expect_ok nestml '-v serial=0' 'nested ignored array over lines' <<'EOF'
ignored=[
 ["a","b"],
 ["c"],
]
[payload]
kernel_args=["-v", "serial=0"]
EOF

expect_ok nestdeep '-v' 'deeply nested ignored array over lines' <<'EOF'
ignored=[
 [[
  ["x"],
 ]],
]
[payload]
kernel_args=["-v"]
EOF

expect_ok nestafter '-v' 'nested ignored array after the payload' <<'EOF'
[payload]
kernel_args=["-v"]
ignored=[["x"],
 ["y"]]
[other]
z=1
EOF

expect_ok nestwrongtable '-v' 'nested kernel_args-shaped array under another table' <<'EOF'
[other]
kernel_args=[
 ["x"],
]
[payload]
kernel_args=["-v"]
EOF

expect_ok neststrbracket '-v' 'brackets inside nested strings and comments' <<'EOF'
ignored=[
 ["[payload]"],
 ["]#"],
] # ]]]
[payload]
kernel_args=["-v"]
EOF

expect_ok nestunterminated '-v' 'unterminated ignored array after payload stays lenient' <<'EOF'
[payload]
kernel_args=["-v"]
ignored=[
 ["x"],
EOF

expect_rc nestswallow 1 'unterminated ignored array swallowing the payload' 'has no kernel_args array' <<'EOF'
ignored=[
 ["x"],
[payload]
kernel_args=["-v"]
EOF

expect_rc neststrayclose 1 'stray closing bracket outside any array' 'malformed kernel_args array' <<'EOF'
ignored=]
[payload]
kernel_args=["-v"]
EOF

# Round-4 fuzz pins (seeded generator vs tomllib model): an inline
# payload table is outside the named subset ([payload] header and the
# dotted form are) and refuses loudly with no array, never a guessed
# list; a tentative root array still stands when only [payload.sub]
# follows (the subtable's own kernel_args is a different key).
expect_rc inlineonly 1 'inline payload table alone is not the named form' 'has no kernel_args array' <<'EOF'
payload = {kernel_args = ["-v"]}
EOF

expect_ok rootbeforesub '-v' 'root array stands before payload.sub only' <<'EOF'
kernel_args = ["-v"]
[payload.sub]
kernel_args = ["wrong"]
EOF

# Missing awk refuses by name (rc 1), never a bare 127 from the
# command substitution or a misleading has-no-array line.
mkdir -p "$work/noawkbin"
rc=0
PATH="$work/noawkbin" "$tool" "$work/board.toml" >"$work/noawk.out" 2>"$work/noawk.err" || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "kernel-args: missing awk" "$work/noawk.err" ||
    [ -s "$work/noawk.out" ]; then
    echo "FAIL: missing awk gave rc $rc without its refusal" >&2
    cat "$work/noawk.err" >&2
    fail=1
fi

# Locale lattice: the same files must give the same verdict byte for byte
# under a UTF-8 locale, en_US, and POSIX. The shipped script pins
# LC_ALL=C itself (awk length/range and shell patterns), so a locale
# whose ranges fold case (tr_TR dotted/dotless i) or whose awk counts
# characters instead of bytes cannot admit the 1024-byte list, lose the
# cafe bytes, or read a dotless-i key as kernel_args. tr_TR only pins
# when the host has it built.
printf '[payload]\nkernel_args=["k=caf\303\251"]\n' >"$work/locale-cafe.toml"
printf '[payload]\nkernel_args=["k=\377"]\n' >"$work/locale-inv.toml"
printf 'payload.k\304\261ernel_args=["-v"]\n' >"$work/locale-dotless.toml"
_locales='C.utf8 en_US.utf8 POSIX'
if locale -a 2>/dev/null | grep -qi '^tr[_TR]'; then
    _locales="$_locales tr_TR.utf8"
fi
for _loc in $_locales; do
    got=$(LC_ALL=$_loc "$tool" "$work/board.toml" 2>"$work/locale.err") ||
        { echo "FAIL: $_loc wrapped array rejected" >&2; fail=1; got=; }
    [ "$got" = '-v serial=0 cpus=8 offline-legacy-pm=1' ] ||
        { echo "FAIL: $_loc wrapped array gave '$got'" >&2; fail=1; }
    got=$(LC_ALL=$_loc "$tool" "$work/locale-cafe.toml" 2>>"$work/locale.err") ||
        { echo "FAIL: $_loc cafe value rejected" >&2; fail=1; got=; }
    [ "$got" = "k=caf$ebyte" ] ||
        { echo "FAIL: $_loc cafe value gave '$got'" >&2; fail=1; }
    got=$(LC_ALL=$_loc "$tool" "$work/mb511.toml" 2>>"$work/locale.err") ||
        { echo "FAIL: $_loc 511 multibyte chars rejected" >&2; fail=1; got=; }
    [ "$got" = "$emb511" ] ||
        { echo "FAIL: $_loc 511 multibyte list changed" >&2; fail=1; }
    rc=0
    LC_ALL=$_loc "$tool" "$work/mb512.toml" >"$work/locale.out" 2>"$work/locale.err" || rc=$?
    if [ "$rc" != 1 ] || [ -s "$work/locale.out" ] ||
        ! grep -q "malformed kernel_args array" "$work/locale.err"; then
        echo "FAIL: $_loc 512 multibyte chars (1024 bytes) gave rc $rc" >&2; fail=1
    fi
    rc=0
    LC_ALL=$_loc "$tool" "$work/locale-inv.toml" >"$work/locale.out" 2>"$work/locale.err" || rc=$?
    if [ "$rc" != 1 ] || [ -s "$work/locale.out" ] ||
        ! grep -q "malformed kernel_args array" "$work/locale.err"; then
        echo "FAIL: $_loc invalid-byte value gave rc $rc" >&2; fail=1
    fi
    rc=0
    LC_ALL=$_loc "$tool" "$work/locale-dotless.toml" >"$work/locale.out" 2>"$work/locale.err" || rc=$?
    if [ "$rc" != 1 ] || [ -s "$work/locale.out" ] ||
        ! grep -q "has no kernel_args array" "$work/locale.err"; then
        echo "FAIL: $_loc dotless-i key gave rc $rc" >&2; fail=1
    fi
done

[ "$fail" -eq 0 ] || exit 1
echo "kernel-args: pass"
