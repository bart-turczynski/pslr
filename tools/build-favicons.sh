#!/usr/bin/env bash
#
# Build pkgdown/favicon/ from man/figures/logo.svg, offline. Ported from
# rurl's tools/build-favicons.sh (RURL-ujczpkqm) for seor#21, with the package
# name read from DESCRIPTION.
#
# WHY THIS EXISTS. pkgdown's init_site() calls build_favicons() whenever the
# package has a logo, pkgdown/favicon/ is missing and the CI env var is unset.
# build_favicons() uploads the logo to realfavicongenerator.net. GitLab sets
# CI=true, so the `pages` job skips the call and the site ships no favicons;
# a site build anywhere else (build_site(), build_home()) sends the logo to
# that service and fails whenever it does. Committing the set fixes both. This
# script makes the set locally instead of from the API, so regenerating it
# after a logo change needs no third-party service either.
#
# OUTPUT. The files pkgdown's BS5 head.html links (favicon-96x96.png,
# favicon.svg, apple-touch-icon.png, favicon.ico, site.webmanifest), plus the
# two icons the manifest names. Same names as build_favicons() writes, so
# pkgdown needs no configuration.
#
# Run from the repository root after changing the logo, then commit the
# result. Needs rsvg-convert (librsvg) and ImageMagick 7 (`magick`); neither
# is in the CI image, and neither needs to be, because CI only copies the
# committed files.

set -euo pipefail

logo=man/figures/logo.svg
out=pkgdown/favicon

for tool in rsvg-convert magick; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done
[ -f "$logo" ] || { echo "run from the repository root: $logo not found" >&2; exit 2; }
pkg=$(sed -n 's/^Package:[[:space:]]*//p' DESCRIPTION)
[ -n "$pkg" ] || { echo "no Package: field in DESCRIPTION" >&2; exit 2; }

# The logo is a 1732 x 2000 hexagon. A favicon is square, so center it on a
# 2000 x 2000 canvas: (2000 - 1732) / 2 = 134 units of transparent margin on
# each side. Keep only the drawing (the title and the <path> elements) and
# drop the ~10 KB of XMP/RDF metadata, which every page would otherwise load.
read -r w h < <(sed -n 's/.*viewBox="0 0 \([0-9]*\) \([0-9]*\)".*/\1 \2/p' "$logo" | head -1) || true
[ "${w:-}" = 1732 ] && [ "${h:-}" = 2000 ] || {
  echo "expected a 0 0 1732 2000 viewBox in $logo, got '${w:-} ${h:-}': recheck the square padding" >&2
  exit 1
}
paths=$(grep '^<path ' "$logo") || { echo "no <path> elements in $logo" >&2; exit 1; }
# Copying the <path> lines alone is right only while they are the whole
# drawing. Stop on anything that would be lost or misplaced without its
# context: a path that does not start its own line, a group or transform,
# defs, other shapes, text, styling (on the root <svg> too), clipping, masks,
# filters, gradients, patterns and url(#...) references.
if [ "$(grep -o '<path[[:space:]>/]' "$logo" | wc -l)" -ne "$(printf '%s\n' "$paths" | wc -l)" ] ||
  grep -Eq '<(g|defs|use|symbol|text|rect|circle|ellipse|line|polyline|polygon|image|style|clipPath|mask|filter|linearGradient|radialGradient|pattern)[[:space:]>/]|transform=|style=|class=|url\(#|<svg[^>]*(fill|stroke|opacity)' "$logo" ||
  [ "$(grep -c '<svg[[:space:]>]' "$logo")" -ne 1 ]; then
  echo "$logo has drawing beyond top-level <path> lines: update this script" >&2
  exit 1
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

{
  echo '<svg xmlns="http://www.w3.org/2000/svg" viewBox="-134 0 2000 2000">'
  echo "<title>$pkg</title>"
  echo "$paths"
  echo '</svg>'
} >"$tmp/favicon.svg"

png() { rsvg-convert --width "$1" --height "$1" -o "$2" "$tmp/favicon.svg"; }

png 96 "$tmp/favicon-96x96.png"
png 192 "$tmp/web-app-manifest-192x192.png"
png 512 "$tmp/web-app-manifest-512x512.png"
for s in 16 32 48; do png "$s" "$tmp/ico-$s.png"; done

# iOS paints a transparent apple-touch-icon's background black, which swallows
# a black hexagon, so flatten it onto white.
png 180 "$tmp/apple-touch.png"
magick "$tmp/apple-touch.png" -background white -flatten -strip \
  "$tmp/apple-touch-icon.png"

magick "$tmp/ico-16.png" "$tmp/ico-32.png" "$tmp/ico-48.png" "$tmp/favicon.ico"

# Icon paths are relative to the manifest, so they resolve under the site's
# /<package>/ prefix on GitLab Pages.
cat >"$tmp/site.webmanifest" <<EOF
{
  "name": "$pkg",
  "short_name": "$pkg",
  "icons": [
    {"src": "web-app-manifest-192x192.png", "sizes": "192x192", "type": "image/png", "purpose": "any"},
    {"src": "web-app-manifest-512x512.png", "sizes": "512x512", "type": "image/png", "purpose": "any"}
  ],
  "theme_color": "#ffffff",
  "background_color": "#ffffff",
  "display": "standalone"
}
EOF

# Stage the whole set and swap it in only once it is complete: a missing
# pkgdown/favicon/ would send the next local site build to the API again.
stage="$tmp/out"
mkdir "$stage"
for f in favicon.svg favicon.ico favicon-96x96.png apple-touch-icon.png \
  web-app-manifest-192x192.png web-app-manifest-512x512.png site.webmanifest; do
  [ -s "$tmp/$f" ] || { echo "$f was not built; $out left as it was" >&2; exit 1; }
  cp "$tmp/$f" "$stage/"
done
mkdir -p "$(dirname "$out")"
rm -rf "$out"
mv "$stage" "$out"
ls -l "$out"
