#!/bin/bash
# macOS GUI session with Accessibility permission. No installed app or real session data.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
lab=$(mktemp -d /tmp/ow.XXXXXX)
trap 'rm -rf -- "$lab"' EXIT
swiftc -parse-as-library -emit-library -emit-module -enable-testing -module-name ObserverKit \
  -emit-module-path "$lab/ObserverKit.swiftmodule" "$root"/*.swift -o "$lab/libObserverKit.dylib"
swiftc -parse-as-library -I "$lab" -L "$lab" -lObserverKit -Xlinker -rpath -Xlinker "$lab" \
  "$root/Tests/ReviewWindowTests.swift" -o "$lab/windows"
mkdir "$lab/home"
HOME="$lab/home" CFFIXED_USER_HOME="$lab/home" "$lab/windows"
