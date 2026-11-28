#!/usr/bin/env bash
# Builds a universal (arm64 + x86_64), Developer-ID-signed, notarized and stapled
# dist/MidnightOil-<version>.dmg for public download.
#
#   ./release.sh
#
# Needs: the Developer ID identity and the notarytool keychain profile NOTARY_PROFILE
# (both used by /usr/local/bin/notarize-app, which signs + notarizes + staples the .app).
# Version comes from VERSION, the build number from BUILD_NUMBER (bump both by hand).
#
# This never touches "Midnight Oil.app" in the repo root: that is build.sh's local build.
# Everything is assembled under .release-build/ and the DMG lands in dist/.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"
source "$REPO_ROOT/scripts/assemble-bundle.sh"

DEVELOPER_ID="${DEVELOPER_ID:-Developer ID Application: Gokul Madathupalyam Chinnappan (677Q9XB77X)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-NOTARY_PROFILE}"
NOTARIZE_APP="${NOTARIZE_APP:-/usr/local/bin/notarize-app}"

VERSION="$(mo_version)"
STAGING_DIR="$REPO_ROOT/.release-build"
APP_BUNDLE="$STAGING_DIR/app/$MO_APP_NAME.app"
DMG_ROOT="$STAGING_DIR/dmg"
DIST_DIR="$REPO_ROOT/dist"
DMG_PATH="$DIST_DIR/MidnightOil-$VERSION.dmg"

[[ -x "$NOTARIZE_APP" ]] || { echo "ERROR: $NOTARIZE_APP not found (the Developer ID sign + notarize tool)." >&2; exit 1; }
security find-identity -v -p codesigning | grep -qF "$DEVELOPER_ID" \
  || { echo "ERROR: signing identity not in the keychain: $DEVELOPER_ID" >&2; exit 1; }

echo "==> Midnight Oil $VERSION (build $(mo_build_number)): universal build"
swift build -c release --arch arm64 --arch x86_64
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path 2>/dev/null)/$MO_EXECUTABLE"
[[ -f "$BIN" ]] || { echo "ERROR: universal binary not found at $BIN" >&2; exit 1; }
ARCHS="$(lipo -info "$BIN")"
echo "$ARCHS"
[[ "$ARCHS" == *arm64* && "$ARCHS" == *x86_64* ]] || { echo "ERROR: binary is not universal" >&2; exit 1; }

echo "==> Assembling $APP_BUNDLE"
rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR/app" "$DMG_ROOT" "$DIST_DIR"
assemble_bundle "$BIN" "$APP_BUNDLE"

echo "==> Signing + notarizing the app"
"$NOTARIZE_APP" "$APP_BUNDLE" "$MO_ENTITLEMENTS"

echo "==> Building $DMG_PATH"
rm -f "$DMG_PATH"
ditto "$APP_BUNDLE" "$DMG_ROOT/$MO_APP_NAME.app"   # keeps the stapled ticket and signature
ln -s /Applications "$DMG_ROOT/Applications"
hdiutil create -volname "Midnight Oil" -srcfolder "$DMG_ROOT" -ov -format UDZO "$DMG_PATH"

echo "==> Signing the DMG"
codesign --force --sign "$DEVELOPER_ID" --timestamp "$DMG_PATH"
codesign --verify --verbose=1 "$DMG_PATH"

echo "==> Notarizing the DMG"
xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

echo "==> Gatekeeper checks"
spctl -a -t open --context context:primary-signature -vv "$DMG_PATH"
MNT="$(mktemp -d /tmp/midnightoil-verify.XXXXXX)"
trap 'hdiutil detach "$MNT" -quiet >/dev/null 2>&1 || true; rmdir "$MNT" 2>/dev/null || true' EXIT
hdiutil attach "$DMG_PATH" -mountpoint "$MNT" -nobrowse -readonly -quiet
spctl -a -t exec -vv "$MNT/$MO_APP_NAME.app"

rm -rf "$STAGING_DIR"
echo ""
echo "Done: $DMG_PATH ($(du -h "$DMG_PATH" | cut -f1))"
