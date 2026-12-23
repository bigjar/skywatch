#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/build/Skywatch.app"
CONTENTS="$APP_DIR/Contents"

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
    <string>en</string>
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
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Skywatch needs microphone access for real-time voice commands and steering.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Skywatch needs screen recording access to watch your screen and guide or automate tasks.</string>
</dict>
</plist>
EOF

echo "[skywatch] Built $APP_DIR"
