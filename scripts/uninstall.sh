#!/usr/bin/env bash
set -euo pipefail

# Reverses scripts/install-sudoers.sh: clears the SleepDisabled flag,
# removes the sudoers drop-in, and unloads/removes the crash-safety
# LaunchAgent (LaunchAgents/com.gokulmc.midnightoil.reset.plist).
#
# Safe to run more than once - reports what it actually removed versus
# what was already absent.

if [[ "$(id -u)" -ne 0 ]]; then
  echo "ERROR: this script must be run as root." >&2
  echo "       Re-run it with: sudo $0" >&2
  exit 1
fi

REAL_USER="${SUDO_USER:-$(whoami)}"
REAL_UID="$(id -u "$REAL_USER")"
REAL_HOME="$(dscl . -read "/Users/$REAL_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
if [[ -z "$REAL_HOME" ]]; then
  echo "ERROR: could not determine home directory for user: $REAL_USER" >&2
  exit 1
fi

SUDOERS_FILE="/etc/sudoers.d/midnight-oil"
AGENT_LABEL="com.gokulmc.midnightoil.reset"
AGENT_PLIST="$REAL_HOME/Library/LaunchAgents/${AGENT_LABEL}.plist"

echo "Uninstalling Midnight Oil root helpers for user: $REAL_USER"
echo ""

# 1. Clear the SleepDisabled flag first, unconditionally, so uninstalling
#    can never leave a Mac that refuses to sleep.
echo "Clearing SleepDisabled flag (pmset -a disablesleep 0)..."
if /usr/bin/pmset -a disablesleep 0; then
  echo "  Done."
else
  echo "  WARNING: pmset failed to clear the flag. Check manually with:" >&2
  echo "           pmset -g | grep SleepDisabled" >&2
fi
echo ""

# 2. Remove the sudoers drop-in.
if [[ -f "$SUDOERS_FILE" ]]; then
  rm -f "$SUDOERS_FILE"
  echo "Removed: $SUDOERS_FILE"
else
  echo "Already absent: $SUDOERS_FILE"
fi

# 3. Unload the LaunchAgent. Tolerate it not being loaded.
if launchctl bootout "gui/${REAL_UID}/${AGENT_LABEL}" >/dev/null 2>&1; then
  echo "Unloaded LaunchAgent: $AGENT_LABEL"
else
  echo "LaunchAgent was not loaded (nothing to unload): $AGENT_LABEL"
fi

# 4. Remove the LaunchAgent plist.
if [[ -f "$AGENT_PLIST" ]]; then
  rm -f "$AGENT_PLIST"
  echo "Removed: $AGENT_PLIST"
else
  echo "Already absent: $AGENT_PLIST"
fi

echo ""
echo "Uninstall complete."
