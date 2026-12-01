#!/bin/zsh
set -euo pipefail

project_dir=${0:A:h}
build_dir=${CURSOR_GHOST_BUILD_DIR:-${project_dir}/build}
app_dir=${build_dir}/CursorGhostTrail.app
developer_dir=/Applications/Xcode.app/Contents/Developer
swift_compiler=${developer_dir}/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc
sdk_dir=${developer_dir}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk

mkdir -p "${app_dir}/Contents/MacOS" "${app_dir}/Contents/Resources" "${build_dir}/ModuleCache"
plutil -lint "${project_dir}/Info.plist"
env DEVELOPER_DIR="${developer_dir}" "${swift_compiler}" \
    -module-cache-path "${build_dir}/ModuleCache" -sdk "${sdk_dir}" \
    -target arm64-apple-macosx13.0 -O \
    "${project_dir}/CursorGhostTrail.swift" -o "${app_dir}/Contents/MacOS/CursorGhostTrail"
cp "${project_dir}/Info.plist" "${app_dir}/Contents/Info.plist"
cp "${project_dir}/AppIcon.icns" "${app_dir}/Contents/Resources/AppIcon.icns"
codesign --force --sign - "${app_dir}"
print -r -- "Built ${app_dir}"
