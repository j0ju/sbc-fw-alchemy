#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# renders bmcli's Markdown docs to static HTML for /docs/ of the API server
# usage: render-docs.sh SRCDIR OUTDIR
#  * every SRCDIR/*.md -> OUTDIR/NAME.html (lowdown, standalone, its raw
#    HTML dropped), the title from its first "# " line, a link bar on top
#  * links to a local NAME.md become NAME.html
#  * SRCDIR/docs.css -> OUTDIR/docs.css; no scripts, no inline styles (the
#    server sends CSP default-src 'self')
set -eu
PS4='> ${0##*/}: '

SRC="${1:?usage: render-docs.sh SRCDIR OUTDIR}"
OUT="${2:?usage: render-docs.sh SRCDIR OUTDIR}"
command -v lowdown > /dev/null || { echo "E: ${0##*/}: lowdown missing" >&2; exit 1; }

mkdir -p "$OUT"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
NAV='[Docs](index.md) · [Usage](README.md) · [REST API](API.md) · [Hardware](Hardware.md) · [Web GUI](/gui/)'

n=0
for md in "$SRC"/*.md; do
  [ -f "$md" ] || continue
  name="${md##*/}"
  name="${name%.md}"
  title="$(sed -n 's/^# //p' "$md" | head -n 1)"
  { printf '%s\n\n' "$NAV"; cat "$md"; } > "$tmp"
  lowdown -s -Thtml -M "title=${title:-$name}" -M css=docs.css "$tmp" | \
    sed -E 's#(href="[^":/"]+)\.md(\#[^"]*)?"#\1.html\2"#g' > "$OUT/$name.html"
  n=$((n + 1))
done
install -m 0644 "$SRC/docs.css" "$OUT/docs.css"
chmod 0644 "$OUT"/*.html
echo "I: ${0##*/}: $n pages -> $OUT"
