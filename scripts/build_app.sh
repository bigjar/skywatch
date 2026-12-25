#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/build/Skywatch.app"
CONTENTS="$APP_DIR/Contents"
ENTITLEMENTS="$ROOT_DIR/macos/Skywatch.entitlements"
INSTALL_TO_APPS="${SKYWATCH_INSTALL_APPS:-0}"

echo "[skywatch] Building release binary..."
(cd "$ROOT_DIR/macos" && swift build -c release)

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$ROOT_DIR/macos/.build/release/SkywatchApp" "$CONTENTS/MacOS/SkywatchApp"

# Generate a clean native macOS AppIcon.icns using AppKit + iconutil
ICONSET_DIR="$ROOT_DIR/build/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"
swift - "$ICONSET_DIR" <<'SWIFT'
import AppKit

let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png")
]

for (px, name) in sizes {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let size = CGFloat(px)
    let inset = size * 0.08
    let rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let path = NSBezierPath(roundedRect: rect, xRadius: size * 0.22, yRadius: size * 0.22)
    let grad = NSGradient(
        starting: NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.99, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.09, green: 0.42, blue: 0.92, alpha: 1.0)
    )!
    grad.draw(in: path, angle: -55)

    let cfg = NSImage.SymbolConfiguration(pointSize: size * 0.44, weight: .bold)
    if let sym = NSImage(systemSymbolName: "cloud.bolt.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
        let tinted = NSImage(size: sym.size)
        tinted.lockFocus()
        NSColor.white.set()
        NSRect(origin: .zero, size: sym.size).fill()
        sym.draw(in: NSRect(origin: .zero, size: sym.size), from: .zero, operation: .destinationIn, fraction: 1.0)
        tinted.unlockFocus()
        let drawRect = NSRect(
            x: (size - sym.size.width) / 2,
            y: (size - sym.size.height) / 2,
            width: sym.size.width,
            height: sym.size.height
        )
        tinted.draw(in: drawRect)
    }
    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
    }
}
SWIFT
iconutil -c icns "$ICONSET_DIR" -o "$CONTENTS/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR"

cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>SkywatchApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.skywatch.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Skywatch</string>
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
    <key>SkywatchBrainPath</key>
    <string>${ROOT_DIR}/brain</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Skywatch 需要麦克风权限以支持全双工实时语音指令与打断。</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Skywatch 需要屏幕录制权限以实时查看屏幕并提供引导或自动化操作。</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Skywatch 需要自动化权限以执行安全的 macOS 应用快捷操作。</string>
</dict>
</plist>
EOF

SIGN_ID="${SKYWATCH_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}' || true)"
fi

if [[ -n "$SIGN_ID" ]]; then
  echo "[skywatch] Signing $APP_DIR with: $SIGN_ID"
  codesign --force --deep --options runtime --timestamp=none \
    --entitlements "$ENTITLEMENTS" \
    --sign "$SIGN_ID" \
    "$APP_DIR"
else
  echo "[skywatch] Warning: No Apple Development certificate found; falling back to ad-hoc signing."
  codesign --force --deep --sign - "$APP_DIR"
fi

echo "[skywatch] Verifying signature & Designated Requirement..."
codesign --verify --deep --strict "$APP_DIR"
codesign -dr - "$APP_DIR"

if [[ "$INSTALL_TO_APPS" == "1" ]]; then
  echo "[skywatch] Installing to /Applications/Skywatch.app..."
  rm -rf /Applications/Skywatch.app
  ditto "$APP_DIR" /Applications/Skywatch.app
  codesign --verify --deep --strict /Applications/Skywatch.app
  echo "[skywatch] Installed /Applications/Skywatch.app"
fi

echo "[skywatch] Built & signed $APP_DIR"
