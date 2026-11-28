#!/usr/bin/env bash
set -euo pipefail

# Reverses install-sudoers.sh: clears the SleepDisabled flag,
# removes the sudoers drop-in, and unloads/removes the crash-safety
# LaunchAgent (com.gokulmc.midnightoil.reset.plist).
#
# Safe to run more than once - reports what it actually removed versus
# what was already absent.

# Usage:
#   sudo scripts/uninstall.sh                 # the user is $SUDO_USER
#   uninstall.sh --user <name>                # as root, for <name> (the app does this via
#                                             # AppleScript, which sets no SUDO_USER)
#   uninstall.sh --user <name> --check-args   # validate the name, print it, exit.
#                                             # Needs no root and touches nothing.

TARGET_USER=""
USER_GIVEN=0
CHECK_ARGS=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)
      [[ $# -ge 2 ]] || { echo "ERROR: --user needs a user name." >&2; exit 2; }
      TARGET_USER="$2"; USER_GIVEN=1; shift 2;;
    --check-args) CHECK_ARGS=1; shift;;
    *) echo "ERROR: unknown argument: $1" >&2; exit 2;;
  esac
done

validate_user() {
  local u="$1"
  if [[ ! "$u" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]]; then
    echo "ERROR: invalid user name: '$u'" >&2; return 1
  fi
  if [[ "$u" == "root" ]]; then
    echo "ERROR: refusing to act for root." >&2; return 1
  fi
  if ! id -u "$u" >/dev/null 2>&1; then
    echo "ERROR: no such user on this Mac: '$u'" >&2; return 1
  fi
}

if [[ "$USER_GIVEN" -eq 0 ]]; then
  TARGET_USER="${SUDO_USER:-$(whoami)}"
fi
validate_user "$TARGET_USER" || exit 2
REAL_USER="$TARGET_USER"

if [[ "$CHECK_ARGS" -eq 1 ]]; then
  echo "user=$REAL_USER"
  exit 0
fi

if [[ "$(id -u)" -ne 0 ]]; then
  echo "ERROR: this script must be run as root." >&2
  echo "       Re-run it with: sudo $0" >&2
  exit 1
fi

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
