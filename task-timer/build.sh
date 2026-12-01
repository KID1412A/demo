#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="TaskTimer"
BUILD_APP="$DIR/$APP_NAME.app"
INSTALL_APP="/Applications/$APP_NAME.app"

rm -rf "$BUILD_APP"
mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources"

swiftc -O -parse-as-library -framework AppKit -framework SwiftUI \
  "$DIR/Models.swift" "$DIR/AlarmUI.swift" "$DIR/AppMain.swift" \
  -o "$BUILD_APP/Contents/MacOS/$APP_NAME"

cat > "$BUILD_APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>TaskTimer</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.TaskTimer</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>TaskTimer</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Generate alarm-clock styled AppIcon.icns
ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
swift - "$ICONSET_DIR/icon_1024.png" <<'SWIFT'
import AppKit

let outPath = CommandLine.arguments[1]
let size = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

func roundRect(_ r: CGRect, _ rad: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil)
}

let bgRect = CGRect(x: 92, y: 92, width: 840, height: 840)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: NSColor.black.withAlphaComponent(0.45).cgColor)
ctx.addPath(roundRect(bgRect, 190))
ctx.clip()
let bgGrad = CGGradient(
    colorsSpace: CGColorSpaceCreateDeviceRGB(),
    colors: [
        NSColor(calibratedRed: 0.18, green: 0.16, blue: 0.22, alpha: 1).cgColor,
        NSColor(calibratedRed: 0.08, green: 0.07, blue: 0.11, alpha: 1).cgColor
    ] as CFArray,
    locations: [0, 1]
)!
ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 512, y: 932), end: CGPoint(x: 512, y: 92), options: [])
ctx.restoreGState()

let brass = NSColor(calibratedRed: 0.94, green: 0.74, blue: 0.34, alpha: 1)
let center = CGPoint(x: 512, y: 492)

// Twin bells
for (dx, deg) in [(-185.0, 32.0), (185.0, -32.0)] {
    ctx.saveGState()
    ctx.translateBy(x: center.x + dx, y: center.y + 215)
    ctx.rotate(by: deg * .pi / 180.0)
    ctx.addPath(roundRect(CGRect(x: -95, y: -38, width: 190, height: 76), 38))
    ctx.setFillColor(brass.cgColor)
    ctx.fillPath()
    ctx.restoreGState()
}

// Legs
for (dx, deg) in [(-155.0, -24.0), (155.0, 24.0)] {
    ctx.saveGState()
    ctx.translateBy(x: center.x + dx, y: center.y - 225)
    ctx.rotate(by: deg * .pi / 180.0)
    ctx.addPath(roundRect(CGRect(x: -24, y: -48, width: 48, height: 96), 20))
    ctx.setFillColor(brass.withAlphaComponent(0.85).cgColor)
    ctx.fillPath()
    ctx.restoreGState()
}

// Outer clock rim
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor.black.withAlphaComponent(0.6).cgColor)
ctx.setFillColor(brass.cgColor)
ctx.addArc(center: center, radius: 262, startAngle: 0, endAngle: .pi * 2, clockwise: false)
ctx.fillPath()
ctx.restoreGState()

// Dark dial face
ctx.setFillColor(NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.12, alpha: 1).cgColor)
ctx.addArc(center: center, radius: 224, startAngle: 0, endAngle: .pi * 2, clockwise: false)
ctx.fillPath()

// Hour ticks
for i in 0..<12 {
    let a = CGFloat(i) * .pi / 6.0
    let r1: CGFloat = (i % 3 == 0) ? 168 : 184
    let r2: CGFloat = 204
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(i % 3 == 0 ? 0.9 : 0.4).cgColor)
    ctx.setLineWidth(i % 3 == 0 ? 12 : 6)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: center.x + cos(a) * r1, y: center.y + sin(a) * r1))
    ctx.addLine(to: CGPoint(x: center.x + cos(a) * r2, y: center.y + sin(a) * r2))
    ctx.strokePath()
}

// Clock hands
ctx.setStrokeColor(NSColor.white.cgColor)
ctx.setLineWidth(18)
ctx.setLineCap(.round)
ctx.move(to: center)
ctx.addLine(to: CGPoint(x: center.x, y: center.y + 135))
ctx.strokePath()

ctx.setStrokeColor(NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.28, alpha: 1).cgColor)
ctx.setLineWidth(14)
ctx.move(to: center)
ctx.addLine(to: CGPoint(x: center.x + 108, y: center.y + 42))
ctx.strokePath()

ctx.setFillColor(brass.cgColor)
ctx.addArc(center: center, radius: 20, startAngle: 0, endAngle: .pi * 2, clockwise: false)
ctx.fillPath()

NSGraphicsContext.restoreGraphicsState()
let png = rep.representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: outPath))
SWIFT

for sz in 16 32 128 256 512; do
  sips -z $sz $sz "$ICONSET_DIR/icon_1024.png" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
  dbl=$((sz * 2))
  sips -z $dbl $dbl "$ICONSET_DIR/icon_1024.png" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
done
rm -f "$ICONSET_DIR/icon_1024.png"
iconutil -c icns "$ICONSET_DIR" -o "$BUILD_APP/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET_DIR")"

codesign --force --deep --sign - "$BUILD_APP"
"$BUILD_APP/Contents/MacOS/$APP_NAME" --self-test

rm -rf "$INSTALL_APP"
cp -R "$BUILD_APP" "$INSTALL_APP"
touch "$INSTALL_APP"
echo "Installed: $INSTALL_APP"
