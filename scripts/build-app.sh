#!/bin/sh
set -eu
export PATH="$HOME/.blood/bin:$PATH"
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
OUT="${1:-Bekhoon.app}"
case "$OUT" in
    /*) ;;
    *) OUT="$ROOT/$OUT" ;;
esac
TMP="$OUT.tmp"
rm -rf "$OUT" "$TMP"
mkdir -p "$TMP"
( cd "$ROOT" && blood build bekhoon.main -o "$TMP/Bekhoon" )
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp "$TMP/Bekhoon" "$OUT/Contents/MacOS/Bekhoon"
cp "$ROOT/resources/Info.plist" "$OUT/Contents/Info.plist"
rm -rf "$TMP"
codesign --force --deep --sign - "$OUT"
printf 'built %s\n' "$OUT"
