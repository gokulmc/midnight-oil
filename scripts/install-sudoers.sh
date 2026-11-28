#!/usr/bin/env bash
set -euo pipefail

# Installs a narrow sudoers rule so Midnight Oil can toggle the kernel
# SleepDisabled flag without a password prompt. This is what lets the app
# (and the crash-safety LaunchAgent, com.gokulmc.midnightoil.reset.plist)
# call pmset as root without interactive auth.
#
# The rule permits exactly three literal commands, no wildcards:
#   /usr/bin/pmset -a disablesleep 1
#   /usr/bin/pmset -a disablesleep 0
#   /usr/bin/pmset sleepnow
#
# Usage:
#   sudo scripts/install-sudoers.sh            # the user is $SUDO_USER
#   install-sudoers.sh --user <name>           # as root, for <name> (the app does this
#                                              # via AppleScript, which sets no SUDO_USER)
#   install-sudoers.sh --user <name> --check-args   # validate the name, print it, exit.
#                                                   # Needs no root and touches nothing.
#
# Reversed by uninstall.sh (scripts/ in the repo, Contents/Resources in the app).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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

# A user name goes into a sudoers file, so it is validated hard: a conservative
# POSIX-style name, known to this Mac, and never root.
validate_user() {
  local u="$1"
  if [[ ! "$u" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]]; then
    echo "ERROR: invalid user name: '$u'" >&2; return 1
  fi
  if [[ "$u" == "root" ]]; then
    echo "ERROR: refusing to grant the rule to root." >&2; return 1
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

SUDOERS_FILE="/etc/sudoers.d/midnight-oil"

echo "Installing sudoers rule for user: $REAL_USER"

# /etc/sudoers must actually pull in /etc/sudoers.d, or a drop-in file here
# is silently ignored. The directive may be written as "#includedir" or
# "@includedir" - both are real sudoers syntax, NOT comments, despite the
# leading '#' on the first form.
# macOS writes this directive as "@includedir /private/etc/sudoers.d". /etc is a
# symlink to /private/etc, so both spellings name the same directory and both
# must be accepted — matching only "/etc/sudoers.d" fails on a stock Mac.
if ! grep -qE '^[#@]includedir[[:space:]]+(/private)?/etc/sudoers\.d' /etc/sudoers; then
  echo "ERROR: /etc/sudoers has no includedir directive for the sudoers.d directory." >&2
  echo "       Any rule installed here would be silently ignored." >&2
  echo "       Found these includedir lines:" >&2
  grep -nE '^[#@]includedir' /etc/sudoers >&2 || echo "       (none at all)" >&2
  echo "       Add '@includedir /private/etc/sudoers.d' to /etc/sudoers" >&2
  echo "       (edit it with 'sudo visudo') and re-run this script." >&2
  exit 1
fi

TMP_FILE="$(mktemp /tmp/midnight-oil-sudoers.XXXXXX)"
trap 'rm -f "$TMP_FILE"' EXIT

cat > "$TMP_FILE" <<EOF
# Midnight Oil - lets $REAL_USER run exactly these pmset invocations as
# root without a password prompt. Installed by Midnight Oil's install-sudoers.sh,
# removed by its uninstall.sh. Intentionally narrow: no wildcards.
Cmnd_Alias MIDNIGHT_OIL_PMSET = /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset sleepnow
$REAL_USER ALL=(root) NOPASSWD: MIDNIGHT_OIL_PMSET
EOF

echo "Validating generated sudoers file with visudo -cf..."
if ! visudo -cf "$TMP_FILE"; then
  echo "ERROR: generated sudoers file FAILED validation." >&2
  echo "       Nothing was installed. Aborting to avoid locking out sudo." >&2
  exit 1
fi
echo "Validation passed."

mv "$TMP_FILE" "$SUDOERS_FILE"
chown root:wheel "$SUDOERS_FILE"
chmod 0440 "$SUDOERS_FILE"

echo ""
echo "Installed: $SUDOERS_FILE"
echo "Permits (as $REAL_USER, no password prompt) exactly:"
echo "  /usr/bin/pmset -a disablesleep 1"
echo "  /usr/bin/pmset -a disablesleep 0"
echo "  /usr/bin/pmset sleepnow"
echo ""

echo "Verifying the rule actually works..."
if sudo -u "$REAL_USER" sudo -n /usr/bin/pmset -a disablesleep 0; then
  echo ""
  echo "SUCCESS: passwordless sudo for the Midnight Oil pmset commands is working."
else
  echo ""
  echo "FAILURE: verification command did not succeed." >&2
  echo "         The sudoers file was installed but does not appear to work." >&2
  echo "         Check $SUDOERS_FILE and /etc/sudoers by hand." >&2
  exit 1
fi


# --- Crash-safety LaunchAgent -------------------------------------------------
# SleepDisabled is system-wide and outlives the app. If Midnight Oil is force-quit
# or crashes while holding it, the Mac would never sleep again and would drain
# silently. This agent clears the flag at every login so an orphaned hold heals
# itself. It depends on the sudoers rule installed above, hence the ordering.

# In the app bundle the plist sits next to this script (Contents/Resources); in the
# repo it lives in ../LaunchAgents.
PLIST_SRC="$SCRIPT_DIR/com.gokulmc.midnightoil.reset.plist"
[[ -f "$PLIST_SRC" ]] || PLIST_SRC="$SCRIPT_DIR/../LaunchAgents/com.gokulmc.midnightoil.reset.plist"
USER_HOME="$(dscl . -read "/Users/$REAL_USER" NFSHomeDirectory | awk '{print $2}')"
AGENT_DIR="$USER_HOME/Library/LaunchAgents"
PLIST_DST="$AGENT_DIR/com.gokulmc.midnightoil.reset.plist"
USER_UID="$(id -u "$REAL_USER")"

if [[ -f "$PLIST_SRC" ]]; then
  echo ""
  echo "Installing crash-safety LaunchAgent..."
  install -d -o "$REAL_USER" -g staff "$AGENT_DIR"
  install -m 0644 -o "$REAL_USER" -g staff "$PLIST_SRC" "$PLIST_DST"

  # Reload rather than assume a clean slate — re-running this script should work.
  launchctl bootout "gui/$USER_UID/com.gokulmc.midnightoil.reset" 2>/dev/null || true
  if launchctl bootstrap "gui/$USER_UID" "$PLIST_DST" 2>/dev/null; then
    echo "Installed and loaded: $PLIST_DST"
  else
    echo "Installed: $PLIST_DST"
    echo "NOTE: could not load it now; it will load at your next login."
  fi
else
  echo ""
  echo "WARNING: $PLIST_SRC not found — crash-safety agent NOT installed." >&2
fi

echo ""
echo "To remove this rule and the crash-safety LaunchAgent, use \"Remove Sleep Permission…\" in the Midnight Oil menu (or run uninstall.sh)."
