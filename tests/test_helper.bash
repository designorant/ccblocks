#!/usr/bin/env bash

# Test helper for ccblocks tests
# Provides mocking utilities and shared setup/teardown

# Load bats-support and bats-assert
# Try multiple locations: Homebrew, system install, or local install
if command -v brew &>/dev/null; then
	BATS_LIB_PREFIX="$(brew --prefix)"
elif [ -d "/usr/local/lib" ]; then
	BATS_LIB_PREFIX="/usr/local"
elif [ -d "/usr/lib" ]; then
	BATS_LIB_PREFIX="/usr"
else
	echo "Error: bats-support and bats-assert not found" >&2
	echo "Install via: make install-deps" >&2
	exit 1
fi

load "${BATS_LIB_PREFIX}/lib/bats-support/load.bash"
load "${BATS_LIB_PREFIX}/lib/bats-assert/load.bash"

# Get the root directory of the project
PROJECT_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
PROJECT_RUNTIME_DIR="${PROJECT_ROOT}/libexec"
PROJECT_BIN_DIR="${PROJECT_RUNTIME_DIR}/bin"
PROJECT_LIB_DIR="${PROJECT_RUNTIME_DIR}/lib"

# Test-specific temporary directory
setup_test_dir() {
    TEST_TEMP_DIR="$(mktemp -d)"
    export TEST_TEMP_DIR

    # Sandbox the config dir so no script under test can touch the
    # user's real ~/.config/ccblocks; tests may re-export their own
    # temp path on top of this default.
    export CCBLOCKS_CONFIG="${TEST_TEMP_DIR}/.config/ccblocks"
}

teardown_test_dir() {
    if [ -n "${TEST_TEMP_DIR}" ] && [ -d "${TEST_TEMP_DIR}" ]; then
        rm -rf "${TEST_TEMP_DIR}"
    fi
}

# Mock commands by creating temporary scripts in PATH
mock_command() {
    local cmd_name="$1"
    local mock_script="$2"

    # Create mock bin directory if it doesn't exist
    if [ -z "${MOCK_BIN_DIR}" ]; then
        MOCK_BIN_DIR="${TEST_TEMP_DIR}/mock_bin"
        mkdir -p "${MOCK_BIN_DIR}"

        # Copy lib directory to mock bin for scripts that need it
        if [ -d "${PROJECT_ROOT}/libexec/lib" ]; then
            cp -r "${PROJECT_ROOT}/libexec/lib" "${MOCK_BIN_DIR}/"
        fi

        export PATH="${MOCK_BIN_DIR}:${PATH}"
    fi

    # Create mock script
    cat > "${MOCK_BIN_DIR}/${cmd_name}" << EOF
#!/usr/bin/env bash
${mock_script}
EOF
    chmod +x "${MOCK_BIN_DIR}/${cmd_name}"
}

# Canonical `claude auth status --json` payload used by all claude mocks
claude_auth_json() {
    local logged_in="${1:-true}"
    local auth_method="${2:-subscription}"
    local api_provider="${3:-firstParty}"
    printf '{"loggedIn":%s,"authMethod":"%s","apiProvider":"%s"}' \
        "$logged_in" "$auth_method" "$api_provider"
}

# Build a claude mock that answers `auth status` with $1 and otherwise runs $2
mock_claude_with_auth() {
    local auth_json="$1"
    local body="$2"
    mock_command "claude" "
if [ \"\$1\" = \"auth\" ] && [ \"\$2\" = \"status\" ]; then
    echo '${auth_json}'
    exit 0
fi
${body}"
}

# Write a standalone auth-aware claude mock script to an arbitrary path
write_claude_mock_script() {
    local path="$1"
    local auth_json="${2:-$(claude_auth_json)}"
    mkdir -p "$(dirname "$path")"
    cat > "$path" << EOF
#!/usr/bin/env bash
if [ "\$1" = "auth" ] && [ "\$2" = "status" ]; then
    echo '${auth_json}'
    exit 0
fi
exit 0
EOF
    chmod +x "$path"
}

# Mock claude command that simulates successful execution
mock_claude_success() {
    mock_claude_with_auth "$(claude_auth_json)" '
if [ -n "${CCBLOCKS_CLAUDE_ARGS_LOG:-}" ]; then
    printf "%s\n" "$*" >> "$CCBLOCKS_CLAUDE_ARGS_LOG"
fi
echo "Claude mock: Success"
exit 0'
}

# Mock claude command that fails
mock_claude_failure() {
    mock_claude_with_auth "$(claude_auth_json)" '
echo "Claude mock: Failed" >&2
exit 1'
}

# Mock claude command with a non-subscription auth status
mock_claude_auth_method() {
    local auth_method="$1"
    local api_provider="${2:-firstParty}"
    mock_claude_with_auth "$(claude_auth_json true "$auth_method" "$api_provider")" '
echo "Claude mock: Success"
exit 0'
}

# Mock claude command with no authenticated user
mock_claude_logged_out() {
    mock_claude_with_auth "$(claude_auth_json false none)" '
echo "Claude mock: Success"
exit 0'
}

# Mock claude command with subscription auth but failing trigger
mock_claude_trigger_timeout() {
    mock_claude_with_auth "$(claude_auth_json)" 'exit 124'
}

# Mock claude command that records all invocations
mock_claude_call_recorder() {
    local calls_file="$1"
    mock_command "claude" "
printf '%s\n' \"\$*\" >> \"${calls_file}\"
echo 'Claude mock: Success'
exit 0"
}

# Mock claude command with /usage output showing active block
mock_claude_with_active_block() {
    local percent="${1:-50}"
    mock_command "claude" "cat <<'USAGE_EOF'
Current session: ${percent}%
Tokens used: 50000
USAGE_EOF"
}

# Mock claude command with /usage output showing expired block
mock_claude_with_expired_block() {
    mock_command "claude" "cat <<'USAGE_EOF'
Current session: 100%
Session expired
USAGE_EOF"
}

# Mock ccusage command showing active block
mock_ccusage_active_block() {
    mock_command "ccusage" "cat <<'CCUSAGE_EOF'
Block 1 (Current)
Time remaining: 2h 30m
CCUSAGE_EOF"
}

# Mock ccusage command showing no active block
mock_ccusage_no_block() {
    mock_command "ccusage" "echo 'No active blocks'; exit 0"
}

# Mock ccusage not installed
mock_ccusage_not_installed() {
    # Don't create the mock - simulate command not found
    :
}

# Mock ccusage with alternative format (e.g., time format variations)
mock_ccusage_alternative_format() {
    mock_command "ccusage" "cat <<'CCUSAGE_EOF'
Active block
3h 15m remaining
CCUSAGE_EOF"
}

# Mock ccusage with empty output
mock_ccusage_empty_output() {
    mock_command "ccusage" "echo ''; exit 0"
}

# Create a fake activity file with specific timestamp
create_activity_file() {
    local age_seconds="$1"
    local activity_file="${TEST_TEMP_DIR}/.claude-last-activity"

    # Calculate timestamp
    local current_time
    current_time=$(date +%s)
    local activity_time=$((current_time - age_seconds))

    # Create file and set timestamp
    echo "$activity_time" > "$activity_file"

    # On macOS, use touch -t to set modification time
    # On Linux, use touch -d
    if [[ "$OSTYPE" == "darwin"* ]]; then
        touch -t "$(date -r "$activity_time" +%Y%m%d%H%M.%S)" "$activity_file" 2>/dev/null || true
    else
        touch -d "@${activity_time}" "$activity_file" 2>/dev/null || true
    fi

    echo "$activity_file"
}

# Mock crontab command
mock_crontab() {
    local crontab_content="$1"

    mock_command "crontab" "
if [ \"\$1\" = '-l' ]; then
    if [ -z '${crontab_content}' ]; then
        echo 'crontab: no crontab for \$(whoami)' >&2
        exit 1
    fi
    cat <<'CRONTAB_EOF'
${crontab_content}
CRONTAB_EOF
    exit 0
elif [ \"\$1\" = '-r' ]; then
    # Remove crontab
    exit 0
else
    # Accept new crontab from stdin
    cat > /dev/null
    exit 0
fi
"
}

# Assert that a file contains a specific pattern
assert_file_contains() {
    local file="$1"
    local pattern="$2"

    assert [ -f "$file" ]
    run grep -q "$pattern" "$file"
    assert_success
}

# Assert that a command is available in PATH
assert_command_exists() {
    local cmd="$1"
    run command -v "$cmd"
    assert_success
}

# Capture and return stderr
run_with_stderr() {
    local stderr_file="${TEST_TEMP_DIR}/stderr.txt"
    "$@" 2> "$stderr_file"
    local exit_code=$?
    STDERR_OUTPUT="$(cat "$stderr_file")"
    return $exit_code
}

# Platform-specific test skip helpers
skip_if_not_macos() {
    if [[ "$(uname)" != "Darwin" ]]; then
        skip "macOS only test"
    fi
}

skip_if_not_linux() {
    if [[ "$(uname)" != "Linux" ]]; then
        skip "Linux only test"
    fi
}

# Keep a test away from the real scheduler: a temporary HOME, and stateful
# systemctl and launchctl stubs first on PATH. Call after setup_test_dir.
#
# The systemctl stub models one user timer whose activity and enablement are
# separate states:
#   active   - the file $STUB_STATE_DIR/active exists
#   enabled  - the timers.target.wants link exists
#   static   - the timer file has no [Install] section (units from 1.1.5 and older)
#   disabled - the timer file has [Install] but no link
# Exit codes and output follow systemctl: is-active prints the state and gives
# 3 for inactive and 4 for a missing unit.
#   STUB_BUS_DOWN=1     every call fails, as without a reachable user manager
#   STUB_OFFLINE=1      manager verbs do nothing and exit 0 (SYSTEMD_OFFLINE)
#   STUB_FAIL_VERB=x    the verb x prints nothing and exits 1
#   STUB_ACTIVE_STATE=x a started timer reports x (for example deactivating)
#   STUB_UNLOADED_IS_UNKNOWN=1  until the first daemon-reload the unit is
#                       "unknown" and cannot be stopped (old systemd)
#
# The launchctl stub models one job in this user's GUI domain: loaded when
# $STUB_STATE_DIR/loaded exists. It answers only for gui/<uid> and
# gui/<uid>/ccblocks. `print` exits 113 for a job that is not loaded and 112
# for a missing domain, as launchctl does.
#   STUB_BOOTOUT_FAILS=1    bootout fails and the job stays loaded
#   STUB_BOOTOUT_LIES=1     bootout exits 0 and the job stays loaded
#   STUB_BOOTOUT_SLOW=n     bootout returns at once; the job is gone after n probes
#   STUB_BOOTSTRAP_FAILS=1  bootstrap fails and nothing is loaded
#   STUB_NO_GUI_DOMAIN=1    there is no GUI login session
#   STUB_PRINT_DENIED=1     print fails without saying whether the job exists
# CCBLOCKS_UNLOAD_WAIT=0 keeps a failed unload from waiting ten seconds.
install_scheduler_stubs() {
	export HOME="${TEST_TEMP_DIR}/home"
	export STUB_STATE_DIR="${TEST_TEMP_DIR}/scheduler-state"
	mkdir -p "$HOME" "$STUB_STATE_DIR" "${TEST_TEMP_DIR}/stubs"

	cat >"${TEST_TEMP_DIR}/stubs/systemctl" <<'STUB'
#!/bin/sh
timer_file="$HOME/.config/systemd/user/ccblocks@.timer"
link="$HOME/.config/systemd/user/timers.target.wants/ccblocks@default.timer"
echo "$*" >>"$STUB_STATE_DIR/log"
if [ -n "$STUB_BUS_DOWN" ]; then
	echo "Failed to connect to bus: No medium found" >&2
	exit 1
fi
[ "$1" = "--user" ] && shift
cmd="$1"
unit="$2"
# SYSTEMD_OFFLINE or a chroot: verbs that need the manager do nothing, exit 0.
if [ -n "$STUB_OFFLINE" ]; then
	case "$cmd" in
	is-active | start | stop | restart | daemon-reload) exit 0 ;;
	esac
fi
[ -n "$STUB_FAIL_VERB" ] && [ "$cmd" = "$STUB_FAIL_VERB" ] && exit 1
install_state() {
	if [ ! -f "$timer_file" ]; then
		echo not-found
	elif [ -L "$link" ]; then
		echo enabled
	elif grep -q '^\[Install\]' "$timer_file"; then
		echo disabled
	else
		echo static
	fi
}
case "$cmd" in
is-active)
	# Old systemd: a unit written since the last daemon-reload is "unknown".
	if [ -n "$STUB_UNLOADED_IS_UNKNOWN" ] && [ ! -f "$STUB_STATE_DIR/reloaded" ]; then
		echo unknown
		exit 3
	fi
	if [ -f "$STUB_STATE_DIR/active" ]; then
		echo "${STUB_ACTIVE_STATE:-active}"
		[ "${STUB_ACTIVE_STATE:-active}" = active ] && exit 0
		exit 3
	elif [ -f "$timer_file" ]; then
		echo inactive
		exit 3
	fi
	# A missing unit: "inactive" with 4 (253 and newer) or 3 (older), and
	# "unknown" with 3 on very old systemd.
	echo "${STUB_MISSING_UNIT_STATE:-inactive}"
	exit "${STUB_MISSING_UNIT_RC:-4}"
	;;
is-enabled)
	state=$(install_state)
	echo "$state"
	case "$state" in
	enabled | static) exit 0 ;;
	not-found) exit 4 ;;
	esac
	exit 1
	;;
enable)
	if grep -q '^\[Install\]' "$timer_file" 2>/dev/null; then
		mkdir -p "$(dirname "$link")"
		ln -sf "$timer_file" "$link"
	fi
	;;
disable) [ -f "$timer_file" ] && rm -f "$link" ;;
start | restart)
	if [ "$unit" = "ccblocks@default.timer" ]; then
		[ -f "$timer_file" ] || exit 5
		: >"$STUB_STATE_DIR/active"
	fi
	;;
stop)
	# systemd rejects a stop of a unit it has not loaded.
	[ -n "$STUB_UNLOADED_IS_UNKNOWN" ] && [ ! -f "$STUB_STATE_DIR/reloaded" ] && exit 5
	[ "$unit" = "ccblocks@default.timer" ] && rm -f "$STUB_STATE_DIR/active"
	;;
cat) cat "$timer_file" ;;
daemon-reload) : >"$STUB_STATE_DIR/reloaded" ;;
list-timers) echo "Mon 2026-01-05 06:00:00 UTC 3h left - - ccblocks@default.timer ccblocks@default.service" ;;
esac
exit 0
STUB

	cat >"${TEST_TEMP_DIR}/stubs/launchctl" <<'STUB'
#!/bin/sh
echo "$*" >>"$STUB_STATE_DIR/launchctl.log"
loaded="$STUB_STATE_DIR/loaded"
draining="$STUB_STATE_DIR/draining"
domain="gui/$(id -u)"
job="$domain/ccblocks"

# One probe of a draining job brings it closer to gone.
job_present() {
	[ -f "$loaded" ] || return 1
	[ -f "$draining" ] || return 0
	left=$(cat "$draining")
	if [ "$left" -le 0 ]; then
		rm -f "$loaded" "$draining"
		return 1
	fi
	echo $((left - 1)) >"$draining"
}

case "$1" in
print)
	[ -n "$STUB_PRINT_DENIED" ] && exit 1
	[ -n "$STUB_NO_GUI_DOMAIN" ] && exit 112
	case "$2" in
	"$domain") exit 0 ;;
	"$job")
		if job_present; then
			echo "$2 = {"
			exit 0
		fi
		;;
	esac
	echo "Could not find service in domain for user gui" >&2
	exit 113
	;;
bootout)
	[ "$2" = "$job" ] || exit 3
	if [ -n "$STUB_BOOTOUT_FAILS" ]; then
		echo "Boot-out failed: 5: Input/output error" >&2
		exit 5
	fi
	[ -f "$loaded" ] || exit 3
	# The exit code and the job's fate do not have to agree.
	[ -n "$STUB_BOOTOUT_LIES" ] && exit 0
	if [ -n "$STUB_BOOTOUT_SLOW" ]; then
		echo "$STUB_BOOTOUT_SLOW" >"$draining"
		exit 36
	fi
	rm -f "$loaded"
	;;
bootstrap)
	if [ "$2" != "$domain" ] || [ -n "$STUB_NO_GUI_DOMAIN" ] || [ -n "$STUB_BOOTSTRAP_FAILS" ] || [ -f "$loaded" ]; then
		echo "Bootstrap failed: 5: Input/output error" >&2
		exit 5
	fi
	: >"$loaded"
	;;
esac
exit 0
STUB

	chmod +x "${TEST_TEMP_DIR}/stubs/systemctl" "${TEST_TEMP_DIR}/stubs/launchctl"
	export PATH="${TEST_TEMP_DIR}/stubs:$PATH"
	export LAUNCHCTL_LOG="${STUB_STATE_DIR}/launchctl.log"
	export CCBLOCKS_UNLOAD_WAIT=0

	# Fail loudly if a real scheduler tool would still be reached.
	[ "$(command -v systemctl)" = "${TEST_TEMP_DIR}/stubs/systemctl" ] || return 1
	[ "$(command -v launchctl)" = "${TEST_TEMP_DIR}/stubs/launchctl" ] || return 1
}

# Make the scripts under test believe they run on <os>: Linux or Darwin.
stub_uname() {
	printf '#!/bin/sh\necho %s\n' "$1" >"${TEST_TEMP_DIR}/stubs/uname"
	chmod +x "${TEST_TEMP_DIR}/stubs/uname"
}

# Install the runtime payload under <root>/libexec and print the helper path.
install_payload() {
	local root="$1"
	mkdir -p "$root"
	cp -R "${PROJECT_ROOT}/libexec" "$root/libexec"
	printf '%s/systemd-helper.sh\n' "$(cd "$root/libexec/lib" && pwd -P)"
}
