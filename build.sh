#!/usr/bin/env bash
set -euo pipefail

# Builds Midnight Oil.app from the SwiftPM executable and code-signs it
# with a stable local identity (MidnightOilLocalSign). A stable identity
# is required instead of ad-hoc signing: an ad-hoc signature changes on
# every rebuild, which makes macOS re-prompt for notification and
# Keychain permissions each time.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

APP_NAME="Midnight Oil"
APP_DIR="$REPO_ROOT/$APP_NAME.app"
BUNDLE_ID="com.gokulmc.midnightoil"
EXECUTABLE_NAME="MidnightOil"
PREFERRED_IDENTITY="MidnightOilLocalSign"

# Any STABLE identity is acceptable; ad-hoc is not. Priority: an explicit
# override, then the per-app local identity, then the Developer ID. All three
# keep the same signature across rebuilds, which is the property that stops
# macOS re-prompting for notification and Keychain access every build.
pick_identity() {
  if [[ -n "${SIGN_IDENTITY:-}" ]]; then echo "$SIGN_IDENTITY"; return 0; fi
  local available; available="$(security find-identity -v -p codesigning)"
  if grep -q "$PREFERRED_IDENTITY" <<<"$available"; then
    echo "$PREFERRED_IDENTITY"; return 0
  fi
  local devid
  devid="$(grep -o 'Developer ID Application: [^"]*' <<<"$available" | head -1)"
  if [[ -n "$devid" ]]; then echo "$devid"; return 0; fi
  return 1
}

if ! SIGN_IDENTITY="$(pick_identity)"; then
  cat >&2 <<EOF

ERROR: no stable code-signing identity was found in the keychain.

This build script deliberately does not fall back to ad-hoc signing: an
ad-hoc signature changes on every rebuild, which makes macOS re-prompt for
notification and Keychain permissions each time you build.

To create a stable local signing identity:
  1. Open Keychain Access.
  2. Menu bar: Keychain Access > Certificate Assistant > Create a Certificate...
  3. Name: $PREFERRED_IDENTITY
  4. Identity Type: Self Signed Root
  5. Certificate Type: Code Signing
  6. Click Create, then Done.

Or set SIGN_IDENTITY=... to name one explicitly.
Re-run this script once the identity exists.
EOF
  exit 1
fi
echo "Signing identity: $SIGN_IDENTITY"
echo ""

echo "Building release binary (swift build -c release)..."
swift build -c release
echo ""

BIN_PATH="$REPO_ROOT/.build/release/$EXECUTABLE_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "ERROR: expected built binary not found at: $BIN_PATH" >&2
  exit 1
fi

echo "Assembling app bundle: $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/$EXECUTABLE_NAME"

# App icon. Regenerated from Tools/make-icon.swift if it's missing, so a fresh
# clone doesn't need the .icns committed.
if [[ ! -f "$REPO_ROOT/AppIcon.icns" ]]; then
  echo "AppIcon.icns missing — generating it..."
  swift "$REPO_ROOT/Tools/make-icon.swift"
  iconutil -c icns "$REPO_ROOT/AppIcon.iconset" -o "$REPO_ROOT/AppIcon.icns"
fi
cp "$REPO_ROOT/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

# The QPC-side helper ships inside the app; QPCRemote installs it over ssh
# whenever QPC's copy is missing or its VERSION differs.
cp "$REPO_ROOT/scripts/qpc/mo-remote" "$APP_DIR/Contents/Resources/mo-remote"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$EXECUTABLE_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSLocationWhenInUseUsageDescription</key>
    <string>Midnight Oil needs location access only to see Wi-Fi network names, which macOS requires in order to rejoin your hotspot when the connection drops.</string>
    <key>LSUIElement</key>
    <true/>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
</dict>
</plist>
EOF

echo "Code-signing with identity: $SIGN_IDENTITY"
codesign --force --deep --sign "$SIGN_IDENTITY" --options runtime "$APP_DIR"
echo ""

echo "Build complete."
echo "$APP_DIR"
