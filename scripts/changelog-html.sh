#!/bin/bash
# Prints one version's CHANGELOG.md section as HTML (or --markdown) for appcast / GitHub Release.
set -euo pipefail
md=0; [ "${1:-}" != --markdown ] || { md=1; shift; }
ver="${1:?usage: changelog-html.sh [--markdown] VERSION [CHANGELOG.md]}"
awk -v v="$ver" -v md="$md" '
function inline(s,   n,code,i,st,t,d,c,mk,p) {
    gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s); n = 0
    while (match(s, /``[^`]+(`[^`]+)*``/)) { code[++n] = substr(s, RSTART+2, RLENGTH-4); s = substr(s,1,RSTART-1) "\001" n "\002" substr(s,RSTART+RLENGTH) }
    while (match(s, /`[^`]+`/)) { code[++n] = substr(s, RSTART+1, RLENGTH-2); s = substr(s,1,RSTART-1) "\001" n "\002" substr(s,RSTART+RLENGTH) }
    while (match(s, /\[[^]]*\]\(/)) {
        st = RSTART; t = substr(s, RSTART+1, RLENGTH-3); i = RSTART+RLENGTH; d = 1
        while (i <= length(s) && d > 0) { c = substr(s,i,1); if (c=="(") d++; else if (c==")") d--; i++ }
        if (d > 0) break
        s = substr(s,1,st-1) t substr(s,i)
    }
    while (match(s, /\*\*[^*]+\*\*/)) s = substr(s,1,RSTART-1) "<b>" substr(s,RSTART+2,RLENGTH-4) "</b>" substr(s,RSTART+RLENGTH)
    for (i = n; i >= 1; i--) { mk = "\001" i "\002"; p = index(s, mk); if (p) s = substr(s,1,p-1) "<code>" code[i] "</code>" substr(s,p+length(mk)) }
    return s
}
function flush() { if (item != "") { print "<li>" inline(item) "</li>"; item = "" }; if (para != "") { print "<p>" inline(para) "</p>"; para = "" } }
/^## / { if (found) exit; h = $0; sub(/^## \[?/, "", h); sub(/[] \t].*$/, "", h); if (h == v) { found = 1; next } }
!found { next }
md { print; next }
/^[-*] / { flush(); if (!list) { print "<ul>"; list = 1 }; item = substr($0, 3); next }
/^[ \t]*$/ { flush(); if (list) { print "</ul>"; list = 0 }; next }
/^[ \t]+/ && item != "" { sub(/^[ \t]+/, ""); item = item " " $0; next }
{ if (list) { flush(); print "</ul>"; list = 0 }; para = (para == "" ? $0 : para " " $0) }
END { flush(); if (list) print "</ul>"; if (!found) exit 1 }
' "${2:-CHANGELOG.md}"
