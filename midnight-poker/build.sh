#!/bin/bash
# Run with bash build.sh [output-directory]. Never replace an existing application.
set -euo pipefail
src="$(dirname "$0")"
out="${1:-$src}"
name='Midnight Poker.app'
if [[ -e "$out/$name" || -L "$out/$name" ]]; then
  printf 'Already exists: %s. Choose a new output directory.\n' "$out/$name" >&2
  exit 1
fi
mkdir -p "$out"
work="$(mktemp -d "$out/.poker-build.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
app="$work/$name/Contents"
mkdir -p "$app/MacOS" "$app/Resources" "$work/Club.iconset"
cp "$src/Build/Info.plist" "$app/Info.plist"
/usr/bin/plutil -lint "$app/Info.plist"
/usr/bin/xcrun swiftc -swift-version 5 "$src/Sources/Portrait.swift" "$src/Build/Icon.swift" -o "$work/icon"
"$work/icon" "$work/Club.iconset"
/usr/bin/iconutil -c icns "$work/Club.iconset" -o "$app/Resources/Club.icns"
/usr/bin/xcrun swiftc -swift-version 5 -O -whole-module-optimization "$src"/Sources/*.swift -o "$app/MacOS/MidnightPoker"
/usr/bin/codesign --sign - --timestamp=none "$work/$name"
/usr/bin/codesign --verify --strict "$work/$name"
mv -n "$work/$name" "$out/"
test ! -e "$work/$name"
printf '%s\n' "$out/$name"
