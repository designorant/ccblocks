#!/usr/bin/env bash

# ccblocks Common Library
# Shared utilities used across all ccblocks scripts

# Colour definitions
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m' # No Colour

# Project paths
: "${CCBLOCKS_INSTALL:=${SCRIPT_DIR:-$(pwd)}}"
: "${CCBLOCKS_CONFIG:=${HOME}/.config/ccblocks}"

# No PATH bootstrap: we rely on the launcher to pass PATH through.

# Utility helpers
command_exists() {
	command -v "$1" >/dev/null 2>&1
}

# Timeout handling (timeout or gtimeout required)
run_with_timeout() {
	local duration="$1"
	shift

	if command_exists timeout; then
		timeout "$duration" "$@"
	elif command_exists gtimeout; then
		gtimeout "$duration" "$@"
	else
		# No timeout available - run without timeout control
		# This is acceptable for most use cases
		"$@"
	fi
}

# Print functions
print_status() {
	echo -e "${GREEN}[INFO]${NC} $1"
}

print_error() {
	echo -e "${RED}[ERROR]${NC} $1"
}

print_warning() {
	echo -e "${YELLOW}[WARNING]${NC} $1"
}

print_header() {
	echo -e "${BLUE}${BOLD}$1${NC}"
}

show_logo() {
	echo "░░      ░░░      ░░       ░░  ░░░░░░░      ░░░      ░░  ░░░░  ░░      ░░"
	echo "▒  ▒▒▒▒  ▒  ▒▒▒▒  ▒  ▒▒▒▒  ▒  ▒▒▒▒▒▒  ▒▒▒▒  ▒  ▒▒▒▒  ▒  ▒▒▒  ▒▒  ▒▒▒▒▒▒▒"
	echo "▓  ▓▓▓▓▓▓▓  ▓▓▓▓▓▓▓       ▓▓  ▓▓▓▓▓▓  ▓▓▓▓  ▓  ▓▓▓▓▓▓▓     ▓▓▓▓▓      ▓▓"
	echo "█  ████  █  ████  █  ████  █  ██████  ████  █  ████  █  ███  ████████  █"
	echo "██      ███      ██       ██       ██      ███      ██  ████  ██      ██"
	echo "                                                         by @designorant"
	echo ""
	echo "Time-shift Claude sessions to match your working hours"
}

# Get script directory (must be set by calling script before sourcing this)
# Usage: SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#        source "$SCRIPT_DIR/lib/common.sh"

# Detect OS and set appropriate helper script
detect_os() {
	OS_TYPE="$(uname)"

	if [[ "$OS_TYPE" == "Darwin" ]]; then
		SCHEDULER_NAME="LaunchAgent"
		export OS_TYPE SCHEDULER_NAME
		return 0
	elif [[ "$OS_TYPE" == "Linux" ]]; then
		SCHEDULER_NAME="systemd user service"
		export OS_TYPE SCHEDULER_NAME
		return 0
	else
		print_error "Unsupported OS: $OS_TYPE"
		echo "ccblocks supports macOS (Darwin) and Linux only"
		return 1
	fi
}

# Constants
export BLOCK_DURATION_SECONDS=18000 # 5 hours in seconds

# Logging helpers
log_to_system() {
	local message="$1"
	logger -t ccblocks "$message" 2>/dev/null || true
}

json_string_value() {
	local json="$1"
	local key="$2"

	printf '%s' "$json" | tr -d '\n\r' | sed -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p"
}

json_bool_value() {
	local json="$1"
	local key="$2"

	printf '%s' "$json" | tr -d '\n\r' | sed -n \
		-e "s/.*\"$key\"[[:space:]]*:[[:space:]]*\(true\).*/\1/p" \
		-e "s/.*\"$key\"[[:space:]]*:[[:space:]]*\(false\).*/\1/p"
}

require_subscription_auth() {
	local claude_bin="${1:-claude}"
	local forbidden_var

	for forbidden_var in \
		ANTHROPIC_API_KEY \
		ANTHROPIC_AUTH_TOKEN \
		ANTHROPIC_BASE_URL \
		CLAUDE_CODE_USE_BEDROCK \
		CLAUDE_CODE_USE_VERTEX \
		CLAUDE_CODE_USE_FOUNDRY; do
		if [ -n "${!forbidden_var:-}" ]; then
			print_error "Refusing to trigger: $forbidden_var is set"
			print_error "ccblocks only triggers Claude subscription auth users."
			echo "Unset API/provider credentials before running ccblocks."
			log_to_system "Refused trigger because $forbidden_var is set"
			return 1
		fi
	done

	local auth_status=""
	local auth_rc=0
	auth_status=$(run_with_timeout 15 "$claude_bin" auth status --json 2>/dev/null) || auth_rc=$?
	if [ "$auth_rc" -ne 0 ]; then
		print_error "Claude subscription auth not available"
		echo "Run: claude auth login"
		log_to_system "Refused trigger because Claude auth status failed"
		return 1
	fi

	local logged_in auth_method api_provider
	logged_in=$(json_bool_value "$auth_status" "loggedIn")
	auth_method=$(json_string_value "$auth_status" "authMethod")
	api_provider=$(json_string_value "$auth_status" "apiProvider")

	if [ "$logged_in" != "true" ]; then
		print_error "Claude subscription auth not available"
		echo "Run: claude auth login"
		log_to_system "Refused trigger because Claude is not logged in"
		return 1
	fi

	case "$api_provider" in
	"firstParty") ;;
	*)
		print_error "Refusing to trigger: Claude API provider is '$api_provider'"
		print_error "ccblocks only triggers Claude subscription auth users."
		log_to_system "Refused trigger because apiProvider=$api_provider"
		return 1
		;;
	esac

	case "$auth_method" in
	"subscription" | "claudeai" | "claudeAi" | "claude.ai" | "oauth_subscription")
		return 0
		;;
	*)
		print_error "Refusing to trigger: Claude auth method is '$auth_method'"
		print_error "ccblocks only triggers Claude subscription auth users."
		log_to_system "Refused trigger because authMethod=$auth_method"
		return 1
		;;
	esac
}

run_claude_subscription_trigger() {
	local claude_bin="${1:-claude}"

	run_with_timeout 15 "$claude_bin" \
		-p \
		--safe-mode \
		--model haiku \
		--max-turns 1 \
		--tools "" \
		--output-format text \
		"Reply exactly: OK"
}

# Print the daemon script path a scheduler unit should run.
# Takes the directory that holds this library.
# A Homebrew install path holds /Cellar/ccblocks/<version>/, which an upgrade
# removes. The opt symlink always points at the current version, so use that
# when it resolves.
resolve_trigger_script() {
	local lib_dir="$1"
	local base_dir
	base_dir="$(cd -P "$lib_dir/.." 2>/dev/null && pwd -P)" || {
		print_error "ccblocks library directory not found: $lib_dir" >&2
		return 1
	}

	local trigger_script="$base_dir/ccblocks-daemon.sh"
	if [ ! -f "$trigger_script" ]; then
		trigger_script="$base_dir/libexec/ccblocks-daemon.sh"
	fi
	if [ ! -f "$trigger_script" ]; then
		print_error "ccblocks-daemon.sh not found under $base_dir" >&2
		return 1
	fi

	if [[ "$trigger_script" == */Cellar/ccblocks/* ]]; then
		local brew_prefix="${trigger_script%%/Cellar/ccblocks/*}"
		local relative_path="${trigger_script#"${brew_prefix}"/Cellar/ccblocks/}"
		relative_path="${relative_path#*/}" # drop the version component
		local opt_script="$brew_prefix/opt/ccblocks/${relative_path}"
		if [ -f "$opt_script" ]; then
			trigger_script="$opt_script"
		fi
	fi

	printf '%s\n' "$trigger_script"
}

# Get helper script path based on OS
get_helper_script() {
	local script_dir="${1:-}"

	if [[ -z "$script_dir" ]]; then
		print_error "get_helper_script: script_dir parameter required"
		return 1
	fi

	if [[ "$OS_TYPE" == "Darwin" ]]; then
		echo "$script_dir/lib/launchagent-helper.sh"
	elif [[ "$OS_TYPE" == "Linux" ]]; then
		echo "$script_dir/lib/systemd-helper.sh"
	else
		return 1
	fi
}

# Print the state of a launchd job in this user's GUI domain: running, stopped
# or unknown. `launchctl list` reads the caller's own domain, so it misses the
# job from another login context; `print` names the GUI domain.
launchagent_state() {
	local rc=0
	launchctl print "gui/$(id -u)/$1" &>/dev/null || rc=$?

	# 0: found. 113: no such job. 112: no GUI domain, so no job in it.
	# Any other code is a failed probe, not an absent job.
	case "$rc" in
	0) echo running ;;
	112 | 113) echo stopped ;;
	*) echo unknown ;;
	esac
}

# Wait until launchd has let go of the job. `bootout` can return while the
# job still drains, and a bootstrap of the same label fails until it is gone.
# CCBLOCKS_UNLOAD_WAIT: the longest wait in seconds (default 10).
wait_for_launchagent_gone() {
	local seconds="${CCBLOCKS_UNLOAD_WAIT:-10}"
	case "$seconds" in
	"" | *[!0-9]*) seconds=10 ;;
	esac
	local tries=$((10#$seconds * 5))
	local state

	while true; do
		state=$(launchagent_state "$1")
		case "$state" in
		stopped) return 0 ;;
		# A probe that fails tells nothing, however long the wait.
		unknown) return 1 ;;
		esac

		[ "$tries" -gt 0 ] || return 1
		tries=$((tries - 1))
		sleep 0.2
	done
}

# True when the systemd user manager answers. Without a bus, and under
# SYSTEMD_OFFLINE or in a chroot (where systemctl exits 0 without asking),
# `is-active` prints nothing.
systemd_manager_answers() {
	[ -n "$(systemctl --user is-active "$1" 2>/dev/null || true)" ]
}

# Print the state of a systemd user unit: running, stopped or unknown.
# The printed state decides, not the exit code: old systemd prints "unknown"
# with the same code as "inactive" when a query fails.
systemd_unit_state() {
	local out
	out=$(systemctl --user is-active "$1" 2>/dev/null || true)

	case "$out" in
	active | activating | reloading | refreshing | deactivating) echo running ;;
	inactive | failed) echo stopped ;;
	*) echo unknown ;;
	esac
}

# Print the state of the ccblocks scheduler: running, stopped or unknown.
scheduler_state() {
	if [[ "$OS_TYPE" == "Darwin" ]]; then
		launchagent_state "ccblocks"
	else
		systemd_unit_state "ccblocks@default.timer"
	fi
}

# Initialize OS-specific variables (sets HELPER, CONFIG_PATH, etc.)
# Usage: init_os_vars "$SCRIPT_DIR"
init_os_vars() {
	local script_dir="${1:-}"

	if [[ -z "$script_dir" ]]; then
		print_error "init_os_vars: script_dir parameter required"
		return 1
	fi

	# Ensure OS is detected
	if [[ -z "$OS_TYPE" ]]; then
		print_error "init_os_vars: OS_TYPE not set. Call detect_os first."
		return 1
	fi

	# Ensure config directory exists
	mkdir -p "$CCBLOCKS_CONFIG" 2>/dev/null || true

	# Set common variables based on OS
	if [[ "$OS_TYPE" == "Darwin" ]]; then
		export HELPER="$script_dir/lib/launchagent-helper.sh"
		export CONFIG_PATH="$HOME/Library/LaunchAgents/ccblocks.plist"
		export LOAD_CMD="load"
		export UNLOAD_CMD="unload"
	elif [[ "$OS_TYPE" == "Linux" ]]; then
		export HELPER="$script_dir/lib/systemd-helper.sh"
		export CONFIG_PATH="$HOME/.config/systemd/user/ccblocks@.service"
		export LOAD_CMD="enable"
		export UNLOAD_CMD="disable"
	else
		return 1
	fi

	return 0
}

# Config file paths
CONFIG_FILE="$CCBLOCKS_CONFIG/config.json"

# Config schema management
read_schedule_config() {
	if [[ ! -f "$CONFIG_FILE" ]]; then
		return 1
	fi

	# Read config using python3 for JSON parsing
	if command_exists python3; then
		python3 - "$CONFIG_FILE" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], 'r') as f:
        config = json.load(f)
        if 'schedule' in config:
            sched = config['schedule']
            print(f"type={sched.get('type', 'preset')}")
            print(f"preset={sched.get('preset', '247')}")
            if 'custom_hours' in sched:
                print(f"custom_hours={','.join(map(str, sched['custom_hours']))}")
            if 'coverage_hours' in sched:
                print(f"coverage_hours={sched['coverage_hours']}")
except Exception as e:
    sys.exit(1)
PY
	else
		print_error "python3 required for config management"
		return 1
	fi
}

write_schedule_config() {
	local schedule_type="$1"
	local preset="${2:-}"
	local custom_hours="${3:-}"

	mkdir -p "$CCBLOCKS_CONFIG" 2>/dev/null || true

	if command_exists python3; then
		python3 - "$CONFIG_FILE" "$schedule_type" "$preset" "$custom_hours" <<'PY'
import json
import sys
from pathlib import Path

config_file = sys.argv[1]
schedule_type = sys.argv[2]
preset = sys.argv[3] if len(sys.argv) > 3 else ""
custom_hours = sys.argv[4] if len(sys.argv) > 4 else ""

config = {}
if Path(config_file).exists():
    try:
        with open(config_file, 'r') as f:
            config = json.load(f)
    except:
        config = {}

config['schedule'] = {'type': schedule_type}

if schedule_type == 'preset' and preset:
    config['schedule']['preset'] = preset
elif schedule_type == 'custom' and custom_hours:
    hours = [int(h.strip()) for h in custom_hours.split(',') if h.strip()]
    config['schedule']['custom_hours'] = sorted(hours)
    # Calculate coverage
    coverage = len(hours) * 5
    config['schedule']['coverage_hours'] = coverage

with open(config_file, 'w') as f:
    json.dump(config, f, indent=2)
PY
	else
		print_error "python3 required for config management"
		return 1
	fi
}

# Validate custom schedule hours
# Returns 0 if valid, 1 if invalid
validate_custom_hours() {
	local hours_str="$1"
	local hours

	# Convert comma-separated string to array
	IFS=',' read -ra hours <<<"$hours_str"

	# Remove whitespace and validate each hour
	local cleaned_hours=()
	for h in "${hours[@]}"; do
		h=$(echo "$h" | tr -d ' ')
		if ! [[ "$h" =~ ^[0-9]+$ ]]; then
			print_error "Invalid hour: '$h' (must be a number)"
			return 1
		fi
		if [[ "$h" -lt 0 || "$h" -gt 23 ]]; then
			print_error "Invalid hour: $h (must be 0-23)"
			return 1
		fi
		cleaned_hours+=("$h")
	done

	# Check minimum triggers
	if [[ ${#cleaned_hours[@]} -lt 2 ]]; then
		print_error "At least 2 triggers required"
		return 1
	fi

	# Check maximum triggers (4 per day for 5-hour blocks)
	if [[ ${#cleaned_hours[@]} -gt 4 ]]; then
		print_error "Maximum 4 triggers allowed (24h ÷ 5h = 4.8)"
		echo "  More triggers don't increase coverage - they overlap existing 5-hour windows"
		return 1
	fi

	# Sort hours (bash 3.2 compatible)
	sorted_hours=()
	while IFS= read -r hour; do
		sorted_hours+=("$hour")
	done < <(printf '%s\n' "${cleaned_hours[@]}" | sort -n)

	# Check for duplicates
	for ((i = 0; i < ${#sorted_hours[@]} - 1; i++)); do
		if [[ "${sorted_hours[$i]}" -eq "${sorted_hours[$((i + 1))]}" ]]; then
			print_error "Duplicate hour: ${sorted_hours[$i]}"
			return 1
		fi
	done

	# Check minimum 5-hour spacing
	for ((i = 0; i < ${#sorted_hours[@]} - 1; i++)); do
		local current="${sorted_hours[$i]}"
		local next="${sorted_hours[$((i + 1))]}"
		local spacing=$((next - current))

		if [[ $spacing -lt 5 ]]; then
			print_error "Insufficient spacing: ${current}:00 to ${next}:00 is only ${spacing}h (minimum 5h required)"
			echo "  Claude blocks are 5 hours long - triggers must be ≥5h apart"
			return 1
		fi
	done

	# Check wraparound (last to first)
	local first="${sorted_hours[0]}"
	local last="${sorted_hours[$((${#sorted_hours[@]} - 1))]}"
	local wraparound_spacing=$((24 - last + first))

	if [[ $wraparound_spacing -lt 5 ]]; then
		print_error "Insufficient spacing: ${last}:00 to ${first}:00 (next day) is only ${wraparound_spacing}h (minimum 5h required)"
		echo "  Claude blocks are 5 hours long - triggers must be ≥5h apart"
		return 1
	fi

	return 0
}

# Calculate coverage hours and gaps
calculate_coverage() {
	local hours_str="$1"

	IFS=',' read -ra hours <<<"$hours_str"
	local coverage=$((${#hours[@]} * 5))
	local gaps=$((24 - coverage))

	echo "coverage=$coverage"
	echo "gaps=$gaps"
}

# Export functions so they can be used in subshells if needed
export -f print_status print_error print_warning print_header show_logo run_with_timeout log_to_system command_exists
export -f json_string_value json_bool_value require_subscription_auth run_claude_subscription_trigger
export -f read_schedule_config write_schedule_config validate_custom_hours calculate_coverage
export -f launchagent_state wait_for_launchagent_gone systemd_manager_answers systemd_unit_state scheduler_state
