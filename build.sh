#!/usr/bin/env bash
set -euo pipefail

# Builds Midnight Oil.app from the SwiftPM executable and code-signs it
# with a stable local identity (MidnightOilLocalSign). A stable identity
# is required instead of ad-hoc signing: an ad-hoc signature changes on
# every rebuild, which makes macOS re-prompt for notification and
# Keychain permissions each time.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

# Bundle layout, Info.plist and bundled resources live in scripts/assemble-bundle.sh,
# shared with release.sh. Version comes from VERSION; build number from BUILD_NUMBER.
source "$REPO_ROOT/scripts/assemble-bundle.sh"
APP_NAME="$MO_APP_NAME"
APP_DIR="$REPO_ROOT/$APP_NAME.app"
EXECUTABLE_NAME="$MO_EXECUTABLE"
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

echo "Assembling app bundle: $APP_DIR"
assemble_bundle "$REPO_ROOT/.build/release/$EXECUTABLE_NAME" "$APP_DIR"

echo "Code-signing with identity: $SIGN_IDENTITY"
codesign --force --deep --sign "$SIGN_IDENTITY" --options runtime --entitlements "$MO_ENTITLEMENTS" "$APP_DIR"
echo ""

echo "Build complete: Midnight Oil $(mo_version) (build $(mo_build_number))"
echo "$APP_DIR"
