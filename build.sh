#!/bin/bash
# Builds build/Redpen.app. macOS ties the Accessibility permission to the signed app bundle,
# so the tool must run as a bundle, not as a bare binary.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
APP=build/Redpen.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/Redpen "$APP/Contents/MacOS/"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.redpen</string>
  <key>CFBundleName</key><string>Redpen</string>
  <key>CFBundleExecutable</key><string>Redpen</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

# A stable signing identity keeps the Accessibility permission across rebuilds.
# Ad-hoc signing ("-") changes the signature on every build, so macOS asks again each time.
IDENTITY="${REDPEN_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk 'NR==1 && /\)/ {print $2}')}"
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "Built $APP (signed with ${IDENTITY:-ad-hoc})"
