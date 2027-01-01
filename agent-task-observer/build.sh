#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="AgentTaskObserver"
# Each build gets its own private directory. Building never replaces a running bundle.
[[ $# == 0 ]] || { echo 'build.sh takes no installation arguments' >&2; exit 2; }
OUT=$(mktemp -d "$DIR/.build.XXXXXXXX")
BUILD_APP="$OUT/$APP_NAME.app"
INPUTS=$(/usr/bin/python3 -I "$DIR/deploy.py" --inputs)
ICON_ROOT=$(mktemp -d)
trap 'rm -rf -- "$ICON_ROOT"' EXIT
mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources"

swiftc -O -parse-as-library -framework AppKit -framework SwiftUI -framework Security -framework Network \
  "$DIR/DataCollector.swift" "$DIR/CodexRecovery.swift" "$DIR/PinnedSessionsStore.swift" "$DIR/PanelUI.swift" "$DIR/GitWorkspace.swift" "$DIR/TaskCenter.swift" "$DIR/WorkspaceDetail.swift" "$DIR/WorkReview.swift" "$DIR/ReviewHistory.swift" "$DIR/ReviewModels.swift" "$DIR/AppMain.swift" "$DIR/PermissionBridge.swift" "$DIR/WebServer.swift" \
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
    <key>ObserverDeploymentProtocol</key>
    <integer>1</integer>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>私有模式下，让已配对的手机在本地网络重新找到这台 Mac。</string>
    <key>NSBonjourServices</key>
    <array><string>_ato-mac._tcp</string></array>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Build macOS AppIcon.icns from AppIcon-source.png with clean transparent squircle mask
ICONSET_DIR="$ICON_ROOT/AppIcon.iconset"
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

# Codex 通道用的官方图标（任务卡片和额度栏里显示）以及网页版资源，要先放进去再签名
cp "$DIR/Codex-icon.png" "$DIR/iTerm-icon.png" "$DIR/Ghostty-icon.png" "$DIR/web.html" "$BUILD_APP/Contents/Resources/"

/usr/bin/python3 -I "$DIR/deploy.py" --client-manifest > "$BUILD_APP/Contents/Resources/observer-clients.json"
codesign --force --deep --sign - "$BUILD_APP"
codesign --verify --deep --strict "$BUILD_APP"
"$BUILD_APP/Contents/MacOS/$APP_NAME" --self-test
/usr/bin/python3 -I "$DIR/deploy.py" --seal "$OUT" "$INPUTS"
echo "Built only: $BUILD_APP"
