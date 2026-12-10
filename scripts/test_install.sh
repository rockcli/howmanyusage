#!/bin/bash
set -euo pipefail

INSTALL_SCRIPT="$(cd "$(dirname "$0")" && pwd -P)/install.sh"
ROOT=$(mktemp -d)
ROOT=$(cd "$ROOT" && pwd -P)
trap 'rm -rf "$ROOT"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

MOCK_BIN="$ROOT/mock"
mkdir "$MOCK_BIN"
cat > "$MOCK_BIN/launchctl" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf '%s %s\n' "$1" "$2" >> "$TEST_ROOT/launchctl.log"
case "$1" in
    list)
        [[ $2 == com.local.howmanyusage && -f "$TEST_ROOT/loaded" ]]
        pid=$(cat "$TEST_ROOT/loaded")
        printf '{\n\t"PID" = %s;\n}\n' "${pid:-12345}"
        ;;
    load)
        [[ $2 == "$TEST_PLIST" && -f "$2" ]]
        if [[ $TEST_MODE == load-fails ]] && ! cmp -s "$TEST_ROOT/original.plist" "$2"; then
            exit 1
        fi
        if [[ $TEST_MODE == concurrent ]]; then
            if [[ $TEST_INSTALL_ID == 12346 ]]; then
                touch "$TEST_ROOT/first-loading"
                for (( attempt=0; attempt<100; attempt++ )); do
                    [[ ! -f "$TEST_ROOT/second-started" ]] || break
                    sleep 0.05
                done
                [[ -f "$TEST_ROOT/second-started" ]]
                sleep 1
            fi
            command=$(python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["ProgramArguments"][0])' "$2")
            [[ -x "$command" ]]
            printf '%s\n' "$command" > "$TEST_ROOT/loaded-command"
            cp "$command" "$TEST_ROOT/loaded"
        else
            touch "$TEST_ROOT/loaded"
        fi
        ;;
    unload)
        [[ $2 == "$TEST_PLIST" ]]
        rm -f "$TEST_ROOT/loaded"
        ;;
    *)
        exit 1
        ;;
esac
MOCK
cat > "$MOCK_BIN/ps" <<'MOCK'
#!/bin/bash
set -euo pipefail
[[ $# == 4 && $1 == -p && $3 == -o && $4 == command= ]]
[[ -f "$TEST_ROOT/loaded" ]]
pid=$(cat "$TEST_ROOT/loaded")
[[ $2 == "${pid:-12345}" ]]
if [[ $TEST_MODE == exits && -f "$TEST_ROOT/seen-process" ]]; then
    exit 1
fi
touch "$TEST_ROOT/seen-process"
if [[ $TEST_MODE == wrong-path ]]; then
    printf '%s\n' "$TEST_APP/Contents/MacOS/HowManyUsage-other"
elif [[ $TEST_MODE == concurrent ]]; then
    [[ $pid == "$TEST_INSTALL_ID" ]]
    cmp -s "$TEST_ROOT/loaded" "$TEST_APP/Contents/MacOS/HowManyUsage"
    cat "$TEST_ROOT/loaded-command"
else
    printf '%s\n' "$TEST_APP/Contents/MacOS/HowManyUsage"
fi
MOCK
chmod +x "$MOCK_BIN"/{launchctl,ps}

fail() {
    echo "FAIL: $* ($TEST_MODE)" >&2
    if [[ -f "$TEST_ROOT/output" ]]; then
        cat "$TEST_ROOT/output" >&2
    fi
    if [[ -f "$TEST_ROOT/output-second" ]]; then
        cat "$TEST_ROOT/output-second" >&2
    fi
    exit 1
}

setup_case() {
    export TEST_MODE="$1"
    export TEST_ROOT="$ROOT/$TEST_MODE"
    export HOWMANYUSAGE_INSTALL_DIR="$TEST_ROOT/isolated & Apps"
    export HOWMANYUSAGE_LAUNCH_AGENTS_DIR="$TEST_ROOT/LaunchAgents"
    export HOWMANYUSAGE_BUILD_APP_PATH="$TEST_ROOT/build/HowManyUsage.app"
    export HOWMANYUSAGE_SKIP_BUILD=1 HOWMANYUSAGE_VERIFY_PROC=1
    unset HOWMANYUSAGE_INSTALL_LOCKED
    export HOWMANYUSAGE_LAUNCHCTL_BIN="$MOCK_BIN/launchctl" HOWMANYUSAGE_PS_BIN="$MOCK_BIN/ps"
    export TEST_APP="$HOWMANYUSAGE_INSTALL_DIR/HowManyUsage.app"
    export TEST_PLIST="$HOWMANYUSAGE_LAUNCH_AGENTS_DIR/com.local.howmanyusage.plist"
    mkdir -p "$TEST_APP/Contents/MacOS" "$HOWMANYUSAGE_LAUNCH_AGENTS_DIR"
    printf 'old app\n' > "$TEST_APP/Contents/MacOS/HowManyUsage"
    chmod +x "$TEST_APP/Contents/MacOS/HowManyUsage"
    printf 'original plist\n' > "$TEST_ROOT/original.plist"
    cp "$TEST_ROOT/original.plist" "$TEST_PLIST"
    touch "$TEST_ROOT/loaded"
    if [[ $TEST_MODE != copy-fails ]]; then
        mkdir -p "$HOWMANYUSAGE_BUILD_APP_PATH/Contents/MacOS"
        printf 'new app\n' > "$HOWMANYUSAGE_BUILD_APP_PATH/Contents/MacOS/HowManyUsage"
        if [[ $TEST_MODE != invalid-bundle ]]; then
            chmod +x "$HOWMANYUSAGE_BUILD_APP_PATH/Contents/MacOS/HowManyUsage"
        fi
    fi
}

run_install() {
    bash "$INSTALL_SCRIPT" > "$TEST_ROOT/output" 2>&1
}

assert_clean() {
    local leftovers
    leftovers=$(find "$HOWMANYUSAGE_INSTALL_DIR" "$HOWMANYUSAGE_LAUNCH_AGENTS_DIR" \
        \( -name '*.staging.*' -o -name '*.backup.*' \) -print)
    [[ -z $leftovers ]] || fail "transaction left temporary paths $leftovers"
}

assert_original() {
    [[ $(cat "$TEST_APP/Contents/MacOS/HowManyUsage") == "old app" ]] || fail "original app lost"
    cmp -s "$TEST_ROOT/original.plist" "$TEST_PLIST" || fail "original plist lost"
    [[ -f "$TEST_ROOT/loaded" ]] || fail "original LaunchAgent was not restored"
    assert_clean
}

setup_case copy-fails
if run_install; then fail "copy failure returned success"; fi
grep -q 'Could not copy' "$TEST_ROOT/output" || fail "missing copy diagnostic"
[[ ! -e "$TEST_ROOT/launchctl.log" ]] || fail "touched LaunchAgent before staging succeeded"
assert_original
echo "PASS copy failure preserves the original app and LaunchAgent"

setup_case invalid-bundle
if run_install; then fail "non-executable staged bundle returned success"; fi
grep -q 'missing its executable' "$TEST_ROOT/output" || fail "missing staged bundle diagnostic"
assert_original
echo "PASS invalid staged bundle preserves the original app and LaunchAgent"

setup_case exits
if run_install; then fail "process exit returned success"; fi
[[ -f "$TEST_ROOT/seen-process" ]] || fail "mock process was never observed alive"
grep -q 'did not stay running' "$TEST_ROOT/output" || fail "missing process exit diagnostic"
assert_original
echo "PASS process exit returns failure and restores the old installation"

setup_case wrong-path
if run_install; then fail "process from a different executable returned success"; fi
grep -q 'did not stay running' "$TEST_ROOT/output" || fail "missing process path diagnostic"
assert_original
echo "PASS executable path mismatch returns failure and restores the old installation"

setup_case load-fails
if run_install; then fail "launchctl load failure returned success"; fi
assert_original
echo "PASS LaunchAgent load failure restores the old installation"

assert_plist() {
    python3 - "$TEST_PLIST" "$TEST_APP" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as stream:
    plist = plistlib.load(stream)
assert plist["Label"] == "com.local.howmanyusage", plist
assert plist["RunAtLoad"] is True, plist
assert plist["ProgramArguments"] == [sys.argv[2] + "/Contents/MacOS/HowManyUsage"], plist
PY
}

setup_case success
run_install || fail "valid install returned failure"
[[ $(cat "$TEST_APP/Contents/MacOS/HowManyUsage") == "new app" ]] || fail "new app missing"
assert_plist
[[ -f "$TEST_ROOT/seen-process" ]] || fail "never verified the new process"
[[ -f "$TEST_ROOT/loaded" ]] || fail "new LaunchAgent is not loaded"
assert_clean
echo "PASS successful installation verifies the process and removes staging and backup"

setup_case concurrent
export HOWMANYUSAGE_SKIP_BUILD=0
MOCK_SCRIPTS="$TEST_ROOT/project/scripts"
mkdir -p "$MOCK_SCRIPTS"
cp "$INSTALL_SCRIPT" "$MOCK_SCRIPTS/install.sh"
cat > "$MOCK_SCRIPTS/build-app.sh" <<'MOCK'
#!/bin/bash
set -euo pipefail
leftovers=$(find "$HOWMANYUSAGE_INSTALL_DIR" "$HOWMANYUSAGE_LAUNCH_AGENTS_DIR" \
    \( -name '*.staging.*' -o -name '*.backup.*' \) -print)
if [[ -n $leftovers ]]; then
    echo "Build started during another installation: $leftovers" >&2
    exit 1
fi
printf '%s\n' "$TEST_INSTALL_ID" > "$HOWMANYUSAGE_BUILD_APP_PATH/Contents/MacOS/HowManyUsage"
MOCK
chmod +x "$MOCK_SCRIPTS/build-app.sh"

TEST_INSTALL_ID=12346 bash "$MOCK_SCRIPTS/install.sh" > "$TEST_ROOT/output" 2>&1 &
first_pid=$!
for (( attempt=0; attempt<100; attempt++ )); do
    [[ ! -f "$TEST_ROOT/first-loading" ]] || break
    sleep 0.05
done
if [[ ! -f "$TEST_ROOT/first-loading" ]]; then
    wait "$first_pid" || true
    fail "first install did not reach the load window"
fi
TEST_INSTALL_ID=12347 bash "$MOCK_SCRIPTS/install.sh" > "$TEST_ROOT/output-second" 2>&1 &
second_pid=$!
touch "$TEST_ROOT/second-started"
first_status=0 second_status=0
wait "$first_pid" || first_status=$?
wait "$second_pid" || second_status=$?
[[ $first_status == 0 && $second_status == 0 ]] || fail "concurrent install exit codes were $first_status and $second_status"

diff -r "$HOWMANYUSAGE_BUILD_APP_PATH" "$TEST_APP" || fail "final app differs from the second build"
assert_plist
[[ $(cat "$TEST_ROOT/loaded") == 12347 ]] || fail "second install is not the running stub"
[[ $(cat "$TEST_ROOT/loaded-command") == "$TEST_APP/Contents/MacOS/HowManyUsage" ]] || fail "running stub path differs from the plist"
cmp -s "$TEST_ROOT/loaded" "$TEST_APP/Contents/MacOS/HowManyUsage" || fail "running stub differs from the installed app"
assert_clean
echo "PASS concurrent installs serialize from build through cleanup and leave the second app and LaunchAgent running"
