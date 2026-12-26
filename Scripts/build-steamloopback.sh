#!/bin/zsh
# Build the Steam loopback fix for Wine 10's x86_64 wineserver (highball#953).
# The engine manifest lays the signed library at frameworks/libhbsteamloopback.dylib.
# Usage: Scripts/build-steamloopback.sh [tag]
set -euo pipefail
cd "$(dirname "$0")/.."
TAG="${1:-$(date +%Y%m%d)}"
OUT=dist/steamloopback
LIB=libhbsteamloopback.dylib
ARCHIVE="dist/steamloopback-$TAG.tar.xz"
mkdir -p "$OUT"
clang -arch x86_64 -dynamiclib -O2 -mmacosx-version-min=14.0 -o "$OUT/$LIB" spike/steam-loopback/loopback.c
codesign -f -s - "$OUT/$LIB"
codesign -v "$OUT/$LIB"
lipo -info "$OUT/$LIB"
tar -C "$OUT" -cJf "$ARCHIVE" "$LIB"
echo "$ARCHIVE sha256 $(shasum -a 256 "$ARCHIVE" | cut -d' ' -f1) size $(stat -f %z "$ARCHIVE")"
