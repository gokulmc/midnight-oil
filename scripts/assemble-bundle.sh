#!/usr/bin/env bash
# Shared by build.sh (local build) and release.sh (notarized DMG) so the two bundles
# can't drift. Source it, then call:  assemble_bundle <built-binary> <path/to/Midnight Oil.app>
#
# Version: VERSION (e.g. 1.0.0) -> CFBundleShortVersionString;
#          BUILD_NUMBER (an integer, bump it for every build that goes to someone else)
#          -> CFBundleVersion.

MO_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MO_APP_NAME="Midnight Oil"
MO_BUNDLE_ID="com.gokulmc.midnightoil"
MO_EXECUTABLE="MidnightOil"
MO_ENTITLEMENTS="$MO_REPO_ROOT/Support/MidnightOil.entitlements"

mo_version() { tr -d '[:space:]' < "$MO_REPO_ROOT/VERSION"; }
mo_build_number() { tr -d '[:space:]' < "$MO_REPO_ROOT/BUILD_NUMBER"; }

assemble_bundle() {
  local bin="$1" app="$2"
  local version build
  version="$(mo_version)"; build="$(mo_build_number)"
  [[ "$version" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || { echo "ERROR: VERSION '$version' is not like 1.0.0" >&2; return 1; }
  [[ "$build" =~ ^[0-9]+$ ]] || { echo "ERROR: BUILD_NUMBER '$build' is not an integer" >&2; return 1; }
  [[ -f "$bin" ]] || { echo "ERROR: built binary not found at: $bin" >&2; return 1; }

  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$bin" "$app/Contents/MacOS/$MO_EXECUTABLE"

  # App icon. Regenerated from Tools/make-icon.swift if it's missing, so a fresh
  # clone doesn't need the .icns committed.
  if [[ ! -f "$MO_REPO_ROOT/AppIcon.icns" ]]; then
    echo "AppIcon.icns missing — generating it..."
    swift "$MO_REPO_ROOT/Tools/make-icon.swift"
    iconutil -c icns "$MO_REPO_ROOT/AppIcon.iconset" -o "$MO_REPO_ROOT/AppIcon.icns"
  fi
  cp "$MO_REPO_ROOT/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"

  # The remote-side helper ships inside the app; QPCRemote installs it over ssh
  # whenever the remote machine's copy is missing or its VERSION differs.
  cp "$MO_REPO_ROOT/scripts/qpc/mo-remote" "$app/Contents/Resources/mo-remote"

  # One-click privilege setup: the app runs these as root (after the macOS password
  # prompt) from Contents/Resources.
  cp "$MO_REPO_ROOT/scripts/install-sudoers.sh" "$app/Contents/Resources/install-sudoers.sh"
  cp "$MO_REPO_ROOT/scripts/uninstall.sh" "$app/Contents/Resources/uninstall.sh"
  cp "$MO_REPO_ROOT/LaunchAgents/com.gokulmc.midnightoil.reset.plist" "$app/Contents/Resources/"
  chmod 755 "$app/Contents/Resources/install-sudoers.sh" "$app/Contents/Resources/uninstall.sh"
  cp "$MO_REPO_ROOT/VERSION" "$app/Contents/Resources/VERSION"

  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>$MO_BUNDLE_ID</string>
    <key>CFBundleName</key>
    <string>$MO_APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$MO_APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$MO_EXECUTABLE</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleShortVersionString</key>
    <string>$version</string>
    <key>CFBundleVersion</key>
    <string>$build</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Gokul. MIT License.</string>
    <key>NSLocationWhenInUseUsageDescription</key>
    <string>Midnight Oil needs location access only to see Wi-Fi network names, which macOS requires in order to rejoin your hotspot when the connection drops.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Midnight Oil asks Terminal to open a session that is running on your remote machine.</string>
    <key>LSUIElement</key>
    <true/>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
</dict>
</plist>
PLIST
}
