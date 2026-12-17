#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="AgentTaskObserver"
BUILD_APP="$DIR/$APP_NAME.app"
INSTALL_APP="/Applications/$APP_NAME.app"

rm -rf "$BUILD_APP"
mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources"

swiftc -O -parse-as-library -framework AppKit -framework SwiftUI -framework Security -framework Network \
  "$DIR/DataCollector.swift" "$DIR/PanelUI.swift" "$DIR/AppMain.swift" "$DIR/PermissionBridge.swift" "$DIR/WebServer.swift" \
  -o "$BUILD_APP/Contents/MacOS/$APP_NAME"

cat > "$BUILD_APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>AgentTaskObserver</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.AgentTaskObserver</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>AgentTaskObserver</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Build macOS AppIcon.icns from AppIcon-source.png with clean transparent squircle mask
ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
swift - "$DIR/AppIcon-source.png" "$ICONSET_DIR/icon_1024.png" <<'SWIFT'
import AppKit

let srcPath = CommandLine.arguments[1]
let outPath = CommandLine.arguments[2]
guard let srcImg = NSImage(contentsOfFile: srcPath),
      let cgImg = srcImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fatalError("Cannot load \(srcPath)")
}

let size = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// macOS icon safe-area squircle (matches OneAboveAllAI sizing, strips outer black corners)
let tile = CGRect(x: 84, y: 84, width: 856, height: 856)
let mask = CGPath(roundedRect: tile, cornerWidth: 196, cornerHeight: 196, transform: nil)
ctx.addPath(mask)
ctx.clip()
// Slight scale-in to crop out the black outer margin from the source PNG
let drawRect = CGRect(x: 52, y: 52, width: 920, height: 920)
ctx.interpolationQuality = .high
ctx.draw(cgImg, in: drawRect)

NSGraphicsContext.restoreGraphicsState()
let png = rep.representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: outPath))
SWIFT

for sz in 16 32 128 256 512; do
  sips -z $sz $sz "$ICONSET_DIR/icon_1024.png" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
  dbl=$((sz * 2))
  sips -z $dbl $dbl "$ICONSET_DIR/icon_1024.png" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
done
sips -z 192 192 "$ICONSET_DIR/icon_1024.png" --out "$BUILD_APP/Contents/Resources/AppIcon-web.png" >/dev/null
rm -f "$ICONSET_DIR/icon_1024.png"
iconutil -c icns "$ICONSET_DIR" -o "$BUILD_APP/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET_DIR")"

# Codex 通道用的官方图标（任务卡片和额度栏里显示）以及网页版资源，要先放进去再签名
cp "$DIR/Codex-icon.png" "$DIR/iTerm-icon.png" "$DIR/Ghostty-icon.png" "$DIR/web.html" "$BUILD_APP/Contents/Resources/"

codesign --force --deep --sign - "$BUILD_APP"
"$BUILD_APP/Contents/MacOS/$APP_NAME" --self-test

rm -rf "$INSTALL_APP"
cp -R "$BUILD_APP" "$INSTALL_APP"
touch "$INSTALL_APP"
echo "Installed: $INSTALL_APP"
