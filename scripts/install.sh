#!/bin/bash
# Install the release app and register its LaunchAgent.
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
cd "$SCRIPT_DIR/.."

INSTALL_DIR=${HOWMANYUSAGE_INSTALL_DIR:-/Applications}
LAUNCH_AGENTS_DIR=${HOWMANYUSAGE_LAUNCH_AGENTS_DIR:-"$HOME/Library/LaunchAgents"}
BUILD_APP_PATH=${HOWMANYUSAGE_BUILD_APP_PATH:-build/HowManyUsage.app}
LAUNCHCTL_BIN=${HOWMANYUSAGE_LAUNCHCTL_BIN:-launchctl}
PS_BIN=${HOWMANYUSAGE_PS_BIN:-ps}
LABEL=com.local.howmanyusage

mkdir -p "$INSTALL_DIR"
INSTALL_DIR=$(cd "$INSTALL_DIR" && pwd -P)
if [[ ${HOWMANYUSAGE_INSTALL_LOCKED:-0} != 1 ]]; then
    # Keep the lock file in place so waiting installers always lock the same inode.
    exec python3 -c '
import fcntl
import os
import sys

lock_path, script, *args = sys.argv[1:]
with open(lock_path, "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    # The installer itself keeps the descriptor open through its EXIT trap.
    os.set_inheritable(lock.fileno(), True)
    os.environ["HOWMANYUSAGE_INSTALL_LOCKED"] = "1"
    os.environ["HOWMANYUSAGE_INSTALL_DIR"] = os.path.dirname(lock_path)
    os.execv("/bin/bash", ["bash", script, *args])
' "$INSTALL_DIR/.$LABEL.install.lock" "$SCRIPT_DIR/${0##*/}" "$@"
fi

if [[ ${HOWMANYUSAGE_SKIP_BUILD:-0} != 1 ]]; then
    ./scripts/build-app.sh
fi

mkdir -p "$LAUNCH_AGENTS_DIR"
APP="$INSTALL_DIR/HowManyUsage.app"
EXECUTABLE=Contents/MacOS/HowManyUsage
STAGING="$INSTALL_DIR/.HowManyUsage.app.staging.$$"
BACKUP="$INSTALL_DIR/.HowManyUsage.app.backup.$$"
PLIST="$LAUNCH_AGENTS_DIR/$LABEL.plist"
PLIST_STAGING="$LAUNCH_AGENTS_DIR/.$LABEL.plist.staging.$$"
PLIST_BACKUP="$LAUNCH_AGENTS_DIR/.$LABEL.plist.backup.$$"
app_switch=0
plist_switch=0
agent_switch=0
old_agent_unloaded=0
committed=0

for transient in "$STAGING" "$BACKUP" "$PLIST_STAGING" "$PLIST_BACKUP"; do
    if [[ -e "$transient" || -L "$transient" ]]; then
        echo "Installation temporary path already exists: $transient" >&2
        exit 1
    fi
done

cleanup() {
    local status=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [[ $committed == 1 ]]; then
        rm -rf "$BACKUP" || status=1
        rm -f "$PLIST_BACKUP" || status=1
    else
        if [[ $agent_switch == 1 && $plist_switch == 1 && -f "$PLIST" ]]; then
            "$LAUNCHCTL_BIN" unload "$PLIST" 2>/dev/null || true
        fi
        if [[ $app_switch == 1 && ! -e "$STAGING" ]]; then
            rm -rf "$APP" || status=1
        fi
        if [[ ( -e "$BACKUP" || -L "$BACKUP" ) && ! -e "$APP" && ! -L "$APP" ]]; then
            mv "$BACKUP" "$APP" || status=1
        fi
        if [[ $plist_switch == 1 && ! -e "$PLIST_STAGING" ]]; then
            rm -f "$PLIST" || status=1
        fi
        if [[ -e "$PLIST_BACKUP" || -L "$PLIST_BACKUP" ]]; then
            mv "$PLIST_BACKUP" "$PLIST" || status=1
        fi
        if [[ $old_agent_unloaded == 1 && -f "$PLIST" ]]; then
            "$LAUNCHCTL_BIN" load "$PLIST" || status=1
        fi
    fi
    rm -rf "$STAGING" || status=1
    rm -f "$PLIST_STAGING" || status=1
    exit "$status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

echo "==> Installing to $INSTALL_DIR"
mkdir "$STAGING"
if ! cp -R "$BUILD_APP_PATH/." "$STAGING"; then
    echo "Could not copy the app from $BUILD_APP_PATH" >&2
    exit 1
fi
if [[ ! -f "$STAGING/$EXECUTABLE" || ! -x "$STAGING/$EXECUTABLE" ]]; then
    echo "Staged app is missing its executable at $EXECUTABLE" >&2
    exit 1
fi

plist_executable=$(printf '%s' "$APP/$EXECUTABLE" | sed 's/\&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
cat > "$PLIST_STAGING" <<PLIST_XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$plist_executable</string></array>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
PLIST_XML

if [[ -e "$APP" || -L "$APP" ]]; then
    mv "$APP" "$BACKUP"
fi
app_switch=1
mv "$STAGING" "$APP"

echo "==> Registering LaunchAgent autostart"
if [[ -e "$PLIST" || -L "$PLIST" ]]; then
    mv "$PLIST" "$PLIST_BACKUP"
fi
plist_switch=1
mv "$PLIST_STAGING" "$PLIST"
agent_switch=1
if "$LAUNCHCTL_BIN" unload "$PLIST" 2>/dev/null && [[ -e "$PLIST_BACKUP" || -L "$PLIST_BACKUP" ]]; then
    old_agent_unloaded=1
fi
if ! "$LAUNCHCTL_BIN" load "$PLIST"; then
    echo "Could not load LaunchAgent $LABEL" >&2
    exit 1
fi

if [[ ${HOWMANYUSAGE_VERIFY_PROC:-1} == 1 ]]; then
    deadline=$((SECONDS + 5))
    previous_pid=
    verified=0
    # Require the same PID on two successive checks to catch immediate exits.
    while (( SECONDS <= deadline )); do
        pid=$("$LAUNCHCTL_BIN" list "$LABEL" 2>/dev/null | awk -v label="$LABEL" '
            $1 == "PID" || $1 == "\"PID\"" { sub(/;$/, "", $3); print $3; exit }
            $3 == label { print $1; exit }
        ') || pid=
        if [[ $pid =~ ^[1-9][0-9]*$ ]] &&
            command=$("$PS_BIN" -p "$pid" -o command= 2>/dev/null) &&
            [[ $command == "$APP/$EXECUTABLE" ]]; then
            if [[ $pid == "$previous_pid" ]]; then
                verified=1
                break
            fi
            previous_pid=$pid
        else
            previous_pid=
        fi
        if (( SECONDS >= deadline )); then
            break
        fi
        sleep 1
    done
    if [[ $verified != 1 ]]; then
        echo "$LABEL did not stay running from $APP/$EXECUTABLE" >&2
        exit 1
    fi
fi

committed=1
echo "Installed. The three-bar menu bar icon should appear (click to view usage, auto-refresh every 10 min)."
printf 'To uninstall: %q unload %q && rm %q && rm -rf %q\n' "$LAUNCHCTL_BIN" "$PLIST" "$PLIST" "$APP"
