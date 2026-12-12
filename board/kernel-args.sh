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
# the array is empty, the array is malformed, or the joined list exceeds the
# loader's 1023-byte boot-args cap, 2 on a usage or file error.
set -eu
# Byte-wise shell patterns too: the awk below already pins LC_ALL=C for
# its length()/ranges, and the shell-side alphabet checks must not see a
# locale-folded range either. Values pass through as bytes unchanged.
export LC_ALL=C

usage() {
    echo "usage: $0 BOARD.TOML" >&2
    exit 2
}

[ $# -eq 1 ] || usage
file=$1
if [ -e "$file" ] && [ ! -f "$file" ]; then
    echo "kernel-args: not a regular file: $file" >&2
    exit 2
fi
[ -f "$file" ] || { echo "kernel-args: no such file: $file" >&2; exit 2; }
# An existing but unreadable file is the same file error (2), not a malformed
# array (1): without this the awk failure collapses to rc 1 below.
[ -r "$file" ] || { echo "kernel-args: cannot read $file" >&2; exit 2; }
# awk treats a slashless operand containing '=' as a variable assignment
# and '-' as stdin, so a bare board name could read stdin instead of the
# file ('--' does not stop assignments). Prefixing './' defeats both.
case $file in
    */*) awkfile=$file ;;
    *)   awkfile=./$file ;;
esac

# One array, `kernel_args = [ "..." , "..." ]`, possibly wrapped over lines.
# Values are plain boot args, so a quoted string is the whole grammar:
# elements are comma-separated quoted strings, the array opens with '['
# and closes with ']', and anything else inside is refused, not dropped.
# A value carrying whitespace, a shell metacharacter, or a backslash
# escape other than \" and \\ can never be a plain boot arg (run.sh
# refuses the same alphabet), so it is malformed here at the source.
# LC_ALL=C keeps length() a byte count below: the 1023 cap in END is
# bytes (injector/params.h strlen), and a multibyte character must not
# let a 1024-byte joined list pass as 512 characters.
command -v awk >/dev/null 2>&1 || { echo "kernel-args: missing awk" >&2; exit 1; }
line=$(LC_ALL=C awk '
    BEGIN { for (u8i = 1; u8i < 256; u8i++) u8byte[sprintf("%c", u8i)] = u8i; dq = "\""; sq = sprintf("%c", 39) }
    # Strict UTF-8 check (RFC 3629): lead ranges, continuation bytes,
    # overlong forms, surrogates, and values above U+10FFFF refuse.
    # LC_ALL=C makes length()/substr() byte-wise, so the byte table
    # above maps each single byte to its numeric value.
    function utf8ok(s,   n, i, c, by, need, code, j, b2) {
        n = length(s); i = 1
        while (i <= n) {
            c = substr(s, i, 1)
            if (!(c in u8byte)) return 0
            by = u8byte[c]
            if (by < 128) { i++; continue }
            if (by >= 194 && by <= 223) { need = 1; code = by - 192 }
            else if (by >= 224 && by <= 239) { need = 2; code = by - 224 }
            else if (by >= 240 && by <= 244) { need = 3; code = by - 240 }
            else return 0
            if (i + need > n) return 0
            for (j = 1; j <= need; j++) {
                c = substr(s, i + j, 1)
                if (!(c in u8byte)) return 0
                b2 = u8byte[c]
                if (b2 < 128 || b2 > 191) return 0
                code = code * 64 + (b2 - 128)
            }
            if (need == 2 && code < 2048) return 0
            if (need == 3 && code < 65536) return 0
            if (code > 1114111) return 0
            if (code >= 55296 && code <= 57343) return 0
            i += need + 1
        }
        return 1
    }
    function value(s,   inner, out, i, c, nxt) {
        inner = substr(s, RSTART + 1, RLENGTH - 2)
        # The single quote is named by code (39): a literal one would end
        # the shell quoting around this program.
        if (substr(s, RSTART, 1) == sprintf("%c", 39)) return inner
        # A basic string: \" and \\ are escapes for the char itself; any
        # other backslash pair is malformed, not literal.
        out = ""
        for (i = 1; i <= length(inner); i++) {
            c = substr(inner, i, 1)
            if (c == "\\") {
                nxt = substr(inner, i + 1, 1)
                if (nxt == "\"" || nxt == "\\") { out = out nxt; i++; continue }
                bad = 1
            }
            out = out c
        }
        return out
    }
    function commas(s,   t) { t = s; return gsub(/,/, "", t) }
    function junk(s,   t) { t = s; gsub(/[[:space:],]/, "", t); return t != "" }
    # Split a dotted key into segments (globals kn, k1, k2). A quoted
    # segment is one segment: a dot or spaces inside the quotes are
    # literal content, not key structure, so "payload.kernel_args" and
    # " kernel_args " name neither payload.kernel_args nor kernel_args.
    # kn = 99 marks a malformed key, which matches nothing.
    function keyparse(s,   i, n, c, q, cur, done, needseg) {
        kn = 0; k1 = ""; k2 = ""; needseg = 0
        i = 1; n = length(s)
        while (i <= n) {
            while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == "\t")) i++
            if (i > n) { if (needseg) kn = 99; break }
            needseg = 0
            c = substr(s, i, 1)
            cur = ""
            if (c == "\"" || c == sprintf("%c", 39)) {
                q = c; i++; done = 0
                while (i <= n) {
                    c = substr(s, i, 1)
                    if (q == "\"" && c == "\\" && i < n && (substr(s, i + 1, 1) == "\"" || substr(s, i + 1, 1) == "\\")) { cur = cur substr(s, i + 1, 1); i += 2; continue }
                    if (c == q) { done = 1; i++; break }
                    cur = cur c; i++
                }
                if (!done) { kn = 99; return }
            } else {
                while (i <= n) {
                    c = substr(s, i, 1)
                    if (c == "." || c == " " || c == "\t") break
                    if (c == "\"" || c == sprintf("%c", 39)) { kn = 99; return }
                    # A bare TOML key is A-Za-z0-9_- only (tomllib
                    # rejects any other bare byte); quoted segments
                    # above carry any other character literally.
                    if (c !~ /^[A-Za-z0-9_-]$/) { kn = 99; return }
                    cur = cur c; i++
                }
                if (cur == "") { kn = 99; return }
            }
            kn++
            if (kn == 1) k1 = cur
            else if (kn == 2) k2 = cur
            while (i <= n && (substr(s, i, 1) == " " || substr(s, i, 1) == "\t")) i++
            if (i > n) break
            if (substr(s, i, 1) == ".") { i++; needseg = 1; continue }
            kn = 99; return
        }
        if (needseg) kn = 99
        if (kn == 0) kn = 99
    }
    NR == 1 { sub(/^\xef\xbb\xbf/, "") }
    # Multiline-string state outside the kernel_args array: a header- or
    # entry-shaped line inside a triple-quoted value of an ignored key
    # is string content, not structure. Char-scan the line skipping
    # single-line basic/literal strings and #-comments (the pattern the
    # header scan below uses), tracking mlq across lines; in_mlq_line
    # suppresses the header, attempted-header, and entry rules until the
    # closing delimiter. Inside the array the inside-block owns the line,
    # so the scan runs only when not inside (or when a multiline string
    # opened on the entry line must be closed out).
    {
        in_mlq_line = (mlq != "")
        # Ignored-array depth, counted by the same scan below (brackets
        # outside strings, comments, and multiline strings): a line that
        # opens inside an ignored key array is array content, not
        # structure, so a nested continuation like ["x"] must not run
        # the header rule. The snapshot is taken at line start, so the
        # opening line itself still runs the entry rule; the kernel_args
        # entry assignments and the array close reset the depth, since
        # the inside-block owns those lines and the scan does not run.
        # A ']' at depth 0 outside the array closes nothing: malformed.
        in_arr_line = (arr_depth > 0)
        count_depth = !inside
        if (!inside || in_mlq_line) {
            mlq_s = $0; mlq_n = length(mlq_s); mlq_i = 1
            while (mlq_i <= mlq_n) {
                if (mlq != "") {
                    mlq_c = substr(mlq_s, mlq_i, 1)
                    if (mlq == dq && mlq_c == "\\") { mlq_i += 2; continue }
                    if (substr(mlq_s, mlq_i, 3) == mlq mlq mlq) { mlq = ""; mlq_i += 3; continue }
                    mlq_i++; continue
                }
                mlq_c = substr(mlq_s, mlq_i, 1)
                if (mlq_c == "#") break
                if (mlq_c == dq || mlq_c == sq) {
                    if (substr(mlq_s, mlq_i, 3) == mlq_c mlq_c mlq_c) { mlq = mlq_c; mlq_i += 3; continue }
                    mlq_q = mlq_c; mlq_i++
                    while (mlq_i <= mlq_n) {
                        mlq_c2 = substr(mlq_s, mlq_i, 1)
                        if (mlq_q == dq && mlq_c2 == "\\") { mlq_i += 2; continue }
                        mlq_i++
                        if (mlq_c2 == mlq_q) break
                    }
                    continue
                }
                if (count_depth && mlq_c == "[") arr_depth++
                else if (count_depth && mlq_c == "]") {
                    if (arr_depth > 0) arr_depth--
                    else bad = 1
                }
                mlq_i++
            }
        }
    }
    /^[[:space:]]*\[/ && !in_mlq_line && !in_arr_line {
        if (!(opening && !opened)) {
            # Scan to the closing bracket outside quotes: a ']' inside a
            # quoted name (["x]y"]) is content, not the close. An array
            # table ([[other]]) closes with ']]' outside quotes. If no
            # outside-quote close exists (an unterminated or mixed
            # quote, which tomllib rejects), the header is bad: never
            # fall back to a ']' inside the unterminated quote, which
            # would let a root list stand in for a malformed file.
            hdr_open = index($0, "[")
            hdr_arr = (substr($0, hdr_open + 1, 1) == "[")
            hdr_inner0 = hdr_open + 1 + hdr_arr
            hdr_q = ""; hdr_close = 0
            for (hdr_i = hdr_inner0; hdr_i <= length($0); hdr_i++) {
                hdr_c = substr($0, hdr_i, 1)
                if (hdr_q != "") {
                    if (hdr_q == "\"" && hdr_c == "\\") { hdr_i++; continue }
                    if (hdr_c == hdr_q) hdr_q = ""
                    continue
                }
                if (hdr_c == "\"" || hdr_c == sprintf("%c", 39)) { hdr_q = hdr_c; continue }
                if (hdr_c == "]") { hdr_close = hdr_i; break }
            }
            if (!hdr_close || hdr_q != "") bad_hdr = 1
            hdr_end = hdr_close
            if (hdr_arr && hdr_close) {
                if (substr($0, hdr_close + 1, 1) == "]") hdr_end = hdr_close + 1
                else bad_hdr = 1
            }
            if (hdr_close && substr($0, hdr_end + 1) !~ /^[[:space:]]*(#.*)?$/) bad_hdr = 1
            t = hdr_close ? substr($0, hdr_inner0, hdr_close - hdr_inner0) : ""
            # The inner name must be a dotted key: bare or quoted
            # segments joined by single dots (keyparse: kn = 99 on an
            # empty segment, a trailing dot, or junk after a quoted
            # segment). [""] is one empty quoted segment and stays
            # valid; "[ ]", "[a.]" and "["a"b"]" refuse as bad headers.
            # A quoted segment is literal: spaces or dots inside the
            # quotes are name content, not key structure.
            keyparse(t)
            if (kn == 99) bad_hdr = 1
            table = (kn == 1 && !hdr_arr) ? k1 : ""
            any_table = 1
            if (!hdr_arr && kn == 1 && k1 == "payload") payload_table = 1
            if (inside) bad_arr = 1
            next
        }
    }
    # Attempted header: the header rule above fires only on
    # ^[[:space:]]*\[, so a junk prefix before '[' (x[payload]) never ran
    # it and a tentative root list printed rc0 for a malformed file.
    # Outside the array, when the first '[' has a non-blank prefix with
    # no '=' (key = value lines, arr=[ included, belong to the entry
    # rule) and the line does not start with a comment or a quoted
    # key/string ("[payload]", "[" cases), that prefix is a bad header.
    # A lone BOM prefix stays exempt: only a leading BOM is stripped
    # (NR==1 above), and a line-2 BOM header is pinned as a non-header.
    !inside && !in_mlq_line && !in_arr_line {
        ah_i = index($0, "[")
        if (ah_i > 0) {
            ah_pfx = substr($0, 1, ah_i - 1)
            if (ah_pfx ~ /[^[:space:]]/ && index(ah_pfx, "=") == 0) {
                ah_t = $0; sub(/^[[:space:]]*/, "", ah_t)
                ah_fc = substr(ah_t, 1, 1)
                ah_pfx2 = ah_pfx; sub(/^[[:space:]]*/, "", ah_pfx2)
                if (ah_fc != "#" && ah_fc != dq && ah_fc != sq && ah_pfx2 != sprintf("%c%c%c", 239, 187, 191)) bad_hdr = 1
            }
        }
    }
    /^[[:space:]]*[^=]*=/ && !in_mlq_line && !in_arr_line && index($0, "kernel_args") > 0 {
        # Only the [payload] array (or a table-less file) is the boot list:
        # an array under any other table is a different setting, and a
        # second kernel_args must not concatenate onto the first. A root
        # (pre-table) array is only tentative: a later [payload] array
        # overrides it, so it cannot shadow the real list. Quoted keys and
        # the dotted payload.kernel_args form name the same arrays.
        key = $0
        sub(/=.*/, "", key)
        keyparse(key)
        if (!inside && kn == 2 && k1 == "payload" && k2 == "kernel_args" && !any_table && !done_payload) {
            inside = 1; opening = 1; opened = 0; after_value = 0; mode = "payload"; entry = NR; arr_depth = 0
        } else if (!inside && kn == 1 && k1 == "kernel_args" && !any_table && !done_root) {
            inside = 1; opening = 1; opened = 0; after_value = 0; mode = "root"; entry = NR; arr_depth = 0
        } else if (!inside && kn == 1 && k1 == "kernel_args" && table == "payload" && !done_payload) {
            inside = 1; opening = 1; opened = 0; after_value = 0; mode = "payload"; entry = NR; arr_depth = 0
        }
    }
    inside {
        s = $0
        # On the entry line only the text after '=' is array content: a
        # quoted key ("kernel_args") is not a value.
        if (entry == NR) s = substr(s, index(s, "=") + 1)
        # No triple-quote scan: a triple-quoted empty string outside a
        # value still yields an empty-string match below, which the
        # empty-value check refuses. Scanning the whole line would also
        # refuse triple quotes inside a trailing comment.
        # A '#' outside a value starts a TOML comment: nothing after it on
        # the line is array content, quoted or not, ']' included. Keep the
        # pre-'#' remainder so a ']' before the comment still closes here.
        # Single-quoted literal strings are values too. A ',' or ']' inside
        # a quoted value is content; an escaped quote (\") does not end a
        # basic string, so the closing quote is the first unescaped one.
        # Between matches only whitespace and the one separating comma may
        # appear: anything else (a bare word, a number, a second '[') is
        # content this grammar does not drop silently.
        while (match(s, /"([^"\\]|\\.)*"|'\''[^'\'']*'\''|#/)) {
            pre = substr(s, 1, RSTART - 1)
            if (substr(s, RSTART, RLENGTH) == "#") { s = pre; break }
            v = value(s)
            if (!opened) {
                bi = index(pre, "[")
                if (bi == 0) bad = 1
                else {
                    opened = 1; opening = 0
                    if (substr(pre, 1, bi - 1) ~ /[^[:space:]]/) bad = 1
                    seg = substr(pre, bi + 1)
                    if (junk(seg) || commas(seg) > 0) bad = 1
                }
            } else if (junk(pre)) {
                bad = 1
            } else {
                nc = commas(pre)
                if (after_value && nc != 1) bad = 1
                if (!after_value && nc != 0) bad = 1
            }
            if (v == "") bad = 1
            # TOML text is UTF-8: a token carrying invalid UTF-8
            # (a lone \xff, an overlong or truncated sequence) is
            # malformed, never emitted verbatim. Valid multibyte
            # characters pass utf8ok unchanged.
            if (!utf8ok(v)) bad = 1
            if (v ~ /[[:space:]]/ || v ~ /[[:cntrl:]]/) bad = 1
            if (v ~ /["$\\;|&<>()`]/) bad = 1
            if (index(v, sprintf("%c", 39)) > 0) bad = 1
            # XNU-hostile token shapes: XNU ignores a space-adjacent '='
            # (a token starting '=' joins the previous token as
            # "prev =value", and a token ending '=' joins the next as
            # "key= next"), reads a second '=' as part of the value,
            # reads a leading-zero number as octal (and 0X/0B or a '+'
            # sign as a string, where getval wants lowercase 0x/0b or
            # '-'), and takes the last of duplicate keys, bare or keyed.
            # Refuse each here, at the source.
            eq = index(v, "=")
            if (eq == 1 || (eq > 0 && eq == length(v))) bad = 1
            if (eq > 0 && split(v, eqparts, "=") > 2) bad = 1
            if (v ~ /=0[0-9]/ || v ~ /=-?0[0-9]/ || v ~ /=-?0[XB]/ || v ~ /=\+/) bad = 1
            if (eq != 1) {
                dupk = mode SUBSEP (eq > 1 ? substr(v, 1, eq - 1) : v)
                if (dupk in seenkey) bad = 1
                seenkey[dupk] = 1
            }
            if (mode == "payload") {
                payload_out = payload_out (payload_out == "" ? "" : " ") v
            } else {
                root_out = root_out (root_out == "" ? "" : " ") v
            }
            after_value = 1
            s = substr(s, RSTART + RLENGTH)
        }
        if (!opened && index(s, "[") > 0) {
            bi = index(s, "[")
            if (substr(s, 1, bi - 1) ~ /[^[:space:]]/) bad = 1
            opened = 1; opening = 0; s = substr(s, bi)
        }
        if (opened) {
            if (substr(s, 1, 1) == "[") s = substr(s, 2)
            if (index(s, "\"") > 0 || index(s, sprintf("%c", 39)) > 0) bad = 1
            bi = index(s, "]")
            if (bi > 0) {
                before = substr(s, 1, bi - 1)
                after = substr(s, bi + 1)
                if (junk(before)) bad = 1
                else {
                    nc = commas(before)
                    if (!after_value && nc > 0) bad = 1
                    if (after_value && nc > 1) bad = 1
                }
                if (after ~ /[^[:space:]]/) bad = 1
                inside = 0; opening = 0; opened = 0; after_value = 0; arr_depth = 0
                if (mode == "payload") done_payload = 1; else done_root = 1
            } else if (junk(s)) {
                bad = 1
            } else {
                nc = commas(s)
                if (!after_value && nc > 0) bad = 1
                if (after_value && nc > 1) bad = 1
                else if (after_value && nc == 1) after_value = 0
            }
        } else {
            # Still expecting the opening '[': only the key line, a
            # comment, or a blank may pass here.
            t2 = s; sub(/^[[:space:]]*/, "", t2)
            if (substr(t2, 1, 1) == "#") { }
            else if (index(s, "]") > 0 || index(s, "\"") > 0 || index(s, sprintf("%c", 39)) > 0) bad = 1
            else if (s ~ /[^[:space:]]/) bad = 1
        }
    }
    END {
        if (bad_hdr) {
            print "kernel-args: malformed kernel_args array (bad table header) in " FILENAME > "/dev/stderr"
            exit 1
        }
        if (bad_arr) {
            print "kernel-args: malformed kernel_args array (unterminated array) in " FILENAME > "/dev/stderr"
            exit 1
        }
        if (bad) {
            print "kernel-args: malformed kernel_args array in " FILENAME > "/dev/stderr"
            exit 1
        }
        if (inside) {
            print "kernel-args: malformed kernel_args array (unterminated array) in " FILENAME > "/dev/stderr"
            exit 1
        }
        if (mlq != "") {
            print "kernel-args: malformed kernel_args array in " FILENAME > "/dev/stderr"
            exit 1
        }
        # No arr_depth check here: an unterminated ignored array after
        # the payload stays lenient like other ignored-section damage
        # (pinned ignoredunterm). One opening before [payload] swallows
        # the header and entry lines, so done_payload never sets and
        # the shell refuses with no output instead.
        # The loader boot-args token caps the joined line at 1023 bytes
        # (injector/params.h PA1Q_CMDLINE_BYTES); refuse here, where the
        # metacharacter alphabet is already refused, not at jump time.
        if (done_payload && length(payload_out) > 1023) {
            print "kernel-args: malformed kernel_args array in " FILENAME > "/dev/stderr"
            exit 1
        }
        if (!done_payload && done_root && !payload_table && length(root_out) > 1023) {
            print "kernel-args: malformed kernel_args array in " FILENAME > "/dev/stderr"
            exit 1
        }
        if (done_payload) print payload_out
        else if (done_root && !payload_table) print root_out
    }
' "$awkfile")

[ -n "$line" ] || {
    echo "kernel-args: $file has no kernel_args array" >&2
    exit 1
}
printf '%s\n' "$line"
