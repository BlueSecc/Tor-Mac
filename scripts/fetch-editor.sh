#!/usr/bin/env bash
# Downloads the code editor engine for the BLUESECC Code window:
#   Monaco  — the editor that powers VS Code (MIT, Microsoft)
#   Emmet   — HTML/CSS abbreviations like in VS Code (emmet-monaco-es, MIT)
# Versions are pinned and checked against their npm integrity hashes. Nothing is run:
# the files are only copied into the app bundle by build.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

MONACO_VERSION=0.58.0
MONACO_SHA512='Lj5hlfT4zdM5GSG9VxTHslWnwibGBvO6d9Mq/+9zmb1CkTZnib4+uAZUKl1zg+tMHRgY2OGax6hHKZNBtldR1g=='
EMMET_VERSION=5.7.0
EMMET_SHA512='q8jtgsEWWaXHnAJ6HAcwMB7WHraRtf032TWpeOpN6SGLtwxr7hd6RgF3Kbj2rPxb6Q19fYVVafAFODYRYUS8NQ=='

OUT=vendor
STAMP="monaco $MONACO_VERSION emmet $EMMET_VERSION"
if [[ -f "$OUT/.versions" && "$(cat "$OUT/.versions")" == "$STAMP" ]]; then exit 0; fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

get() {  # package version sha512
  echo "[*] downloading $1@$2…"
  curl -sSfL --retry 2 -o "$tmp/$1.tgz" "https://registry.npmjs.org/$1/-/$1-$2.tgz"
  local got
  got=$(openssl dgst -sha512 -binary "$tmp/$1.tgz" | base64 | tr -d '\n')
  if [[ "$got" != "$3" ]]; then echo "[!] $1@$2: checksum mismatch, refusing to use it" >&2; exit 1; fi
  mkdir -p "$tmp/$1"
  tar -xzf "$tmp/$1.tgz" -C "$tmp/$1"
}

get monaco-editor "$MONACO_VERSION" "$MONACO_SHA512"
get emmet-monaco-es "$EMMET_VERSION" "$EMMET_SHA512"

rm -rf "$OUT"
mkdir -p "$OUT/monaco" "$OUT/emmet"
cp -R "$tmp/monaco-editor/package/min/vs" "$OUT/monaco/vs"
cp "$tmp/monaco-editor/package/LICENSE" "$OUT/monaco/LICENSE"
cp "$tmp/monaco-editor/package/ThirdPartyNotices.txt" "$OUT/monaco/ThirdPartyNotices.txt"
cp "$tmp/emmet-monaco-es/package/dist/emmet-monaco.min.js" "$OUT/emmet/emmet-monaco.min.js"
cp "$tmp/emmet-monaco-es/package/LICENSE" "$OUT/emmet/LICENSE"
echo "$STAMP" > "$OUT/.versions"
echo "[+] editor engine ready in $OUT/"
