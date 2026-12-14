#!/bin/bash
# Builds universal (arm64 + x86_64) "Mac Duo Host.app" and "Mac Duo.app" into dist/.
set -euo pipefail
cd "$(dirname "$0")"
VERSION=$(cat VERSION)
swift build -c release --arch arm64 --arch x86_64
BIN=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
rm -rf dist && mkdir -p dist

# Stable signature so macOS keeps Screen Recording / Accessibility across rebuilds.
# Uses the local "Beam Local Signing" keychain if present, else SIGN_ID, else ad-hoc.
SIGN_KC="${SIGN_KC:-$HOME/.macduo-signing/beam.keychain-db}"
KC_ARGS=()
if [ -z "${SIGN_ID:-}" ] && [ -f "$SIGN_KC" ]; then
  security unlock-keychain -p "${SIGN_KC_PASS:-beam}" "$SIGN_KC"
  SIGN_ID=$(security find-identity -p codesigning "$SIGN_KC" | awk '/Beam Local Signing/{print $2; exit}')
  KC_ARGS=(--keychain "$SIGN_KC")
fi

# App icons are drawn in code (tools/icon.swift) → .icns per variant.
ICON_TOOL=.build/icon-tool
[ tools/icon.swift -nt "$ICON_TOOL" ] && swiftc -O tools/icon.swift -o "$ICON_TOOL"
make_icns() { # variant out.icns
  local set; set=$(mktemp -d)/AppIcon.iconset; mkdir -p "$set"
  "$ICON_TOOL" "$set/base.png" "$1" >/dev/null
  for sz in 16 32 128 256 512; do
    sips -z $sz $sz "$set/base.png" --out "$set/icon_${sz}x${sz}.png" >/dev/null
    sips -z $((sz*2)) $((sz*2)) "$set/base.png" --out "$set/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  rm "$set/base.png"
  iconutil -c icns "$set" -o "$2"
}

make_app() { # name exe bundleId uiElement iconVariant
  local app="dist/$1.app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$BIN/$2" "$app/Contents/MacOS/$2"
  make_icns "$5" "$app/Contents/Resources/AppIcon.icns"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$1</string>
  <key>CFBundleDisplayName</key><string>$1</string>
  <key>CFBundleExecutable</key><string>$2</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>$3</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><$4/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Mac Duo streams the screen between your Macs over a direct Wi-Fi link.</string>
  <key>NSBonjourServices</key><array><string>_beam._tcp</string></array>
</dict></plist>
PLIST
  codesign --force --options runtime ${KC_ARGS[@]+"${KC_ARGS[@]}"} --sign "${SIGN_ID:--}" "$app"
}
make_app "Mac Duo Host" BeamHost dev.beam.host true host
make_app "Mac Duo" BeamView dev.beam.view false viewer
lipo -archs "dist/Mac Duo.app/Contents/MacOS/BeamView"

# Apple-silicon-only copies (Mac mini, MacBook Air): thin to arm64 and re-sign with the same identity.
mkdir -p dist/arm64
for app in "Mac Duo Host" "Mac Duo"; do
  rm -rf "dist/arm64/$app.app"; cp -R "dist/$app.app" "dist/arm64/$app.app"
  exe=$(/usr/libexec/PlistBuddy -c "Print CFBundleExecutable" "dist/arm64/$app.app/Contents/Info.plist")
  lipo -thin arm64 "dist/arm64/$app.app/Contents/MacOS/$exe" -output "dist/arm64/$app.app/Contents/MacOS/$exe.thin"
  mv "dist/arm64/$app.app/Contents/MacOS/$exe.thin" "dist/arm64/$app.app/Contents/MacOS/$exe"
  codesign --force --options runtime ${KC_ARGS[@]+"${KC_ARGS[@]}"} --sign "${SIGN_ID:--}" "dist/arm64/$app.app"
done
echo "arm64: $(lipo -archs "dist/arm64/Mac Duo.app/Contents/MacOS/BeamView")"
echo "built: $(pwd)/dist"
