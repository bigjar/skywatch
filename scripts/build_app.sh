#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/build/Skywatch.app"
CONTENTS="$APP_DIR/Contents"
ENTITLEMENTS="$ROOT_DIR/macos/Skywatch.entitlements"

echo "[skywatch] Building release binary..."
(cd "$ROOT_DIR/macos" && swift build -c release)

mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$ROOT_DIR/macos/.build/release/SkywatchApp" "$CONTENTS/MacOS/SkywatchApp"

cat > "$CONTENTS/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>SkywatchApp</string>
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
    <key>NSMicrophoneUsageDescription</key>
    <string>Skywatch 需要麦克风权限以支持全双工实时语音指令与打断。</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Skywatch 需要屏幕录制权限以实时查看屏幕并提供引导或自动化操作。</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Skywatch 需要自动化权限以执行安全的 macOS 应用快捷操作。</string>
</dict>
</plist>
EOF

# Pick a persistent Apple Development / Developer ID signing identity so macOS TCC
# remembers Screen Recording / Accessibility / Microphone permissions across rebuilds!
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

echo "[skywatch] Built & signed $APP_DIR"
