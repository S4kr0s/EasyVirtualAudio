#!/bin/bash
# Prints one version's CHANGELOG.md section as plain HTML for the appcast's <description>:
# paragraphs and bullet lists, **bold** and `code`; links keep their text only. The update window
# shows it as is, so it needs no web page (and contacts no server) to show the release notes.
# --markdown prints the section as written (the GitHub Release's notes), with the same match.
#   scripts/changelog-html.sh [--markdown] 1.0.0 [CHANGELOG.md]
set -euo pipefail
markdown=0
if [ "${1:-}" = --markdown ]; then markdown=1; shift; fi
version="${1:?usage: changelog-html.sh [--markdown] VERSION [CHANGELOG.md]}"
awk -v v="$version" -v md="$markdown" '
    function inline(s,    n, code, i, start, t, depth, c, mark, p) {
        gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s)
        # `code` is shown as written: set aside before links and bold, put back at the end.
        # ``code`` may hold a single backtick; it goes first.
        n = 0
        while (match(s, /``[^`]+(`[^`]+)*``/)) { code[++n] = substr(s, RSTART + 2, RLENGTH - 4); s = substr(s, 1, RSTART - 1) "\001" n "\002" substr(s, RSTART + RLENGTH) }
        while (match(s, /`[^`]+`/)) { code[++n] = substr(s, RSTART + 1, RLENGTH - 2); s = substr(s, 1, RSTART - 1) "\001" n "\002" substr(s, RSTART + RLENGTH) }
        # [text](url): keep the text; the url may hold balanced parentheses ("Audio_(macOS)").
        while (match(s, /\[[^]]*\]\(/)) {
            start = RSTART; t = substr(s, RSTART + 1, RLENGTH - 3); i = RSTART + RLENGTH; depth = 1
            while (i <= length(s) && depth > 0) { c = substr(s, i, 1); if (c == "(") depth++; else if (c == ")") depth--; i++ }
            if (depth > 0) break
            s = substr(s, 1, start - 1) t substr(s, i)
        }
        while (match(s, /\*\*[^*]+\*\*/)) s = substr(s, 1, RSTART - 1) "<b>" substr(s, RSTART + 2, RLENGTH - 4) "</b>" substr(s, RSTART + RLENGTH)
        # Put back by position: in a sub() replacement "&" would stand for the matched text.
        # Last first: a later span may hold the mark of an earlier one.
        for (i = n; i >= 1; i--) {
            mark = "\001" i "\002"; p = index(s, mark)
            if (p) s = substr(s, 1, p - 1) "<code>" code[i] "</code>" substr(s, p + length(mark))
        }
        return s
    }
    function flush() {
        if (item != "") { print "<li>" inline(item) "</li>"; item = "" }
        if (para != "") { print "<p>" inline(para) "</p>"; para = "" }
    }
    # "## [1.0.1] - date" or "## 1.0.1 ...": the version must end there (1.0.1 is not 1.0.10).
    /^## / { if (found) exit; h = $0; sub(/^## \[?/, "", h); sub(/[] \t].*$/, "", h); if (h == v) { found = 1; next } }
    !found { next }
    md { print; next }
    /^[-*] / { flush(); if (!list) { print "<ul>"; list = 1 } item = substr($0, 3); next }
    /^[ \t]*$/ { flush(); if (list) { print "</ul>"; list = 0 } next }
    /^[ \t]+/ && item != "" { sub(/^[ \t]+/, ""); item = item " " $0; next }
    { if (list) { flush(); print "</ul>"; list = 0 } para = (para == "" ? $0 : para " " $0) }
    END { flush(); if (list) print "</ul>"; if (!found) exit 1 }
' "${2:-CHANGELOG.md}"
