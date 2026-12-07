#!/usr/bin/env bash

# ccblocks LaunchAgent Helper (Internal)
# Platform-specific macOS LaunchAgent management
# Note: This is an internal helper script called by main CLI commands

set -euo pipefail

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source common library
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

LABEL="ccblocks"
PLIST_PATH="$HOME/Library/LaunchAgents/ccblocks.plist"

# Check if LaunchAgent exists
agent_exists() {
	[ -f "$PLIST_PATH" ]
}

# Check if LaunchAgent is loaded
agent_loaded() {
	[ "$(launchagent_state "$LABEL")" = "running" ]
}

# Create LaunchAgent plist
create_plist() {
	local schedule="${1:-247}"

	# Only the commands that write a unit need the daemon path, so pause,
	# status and remove still work when the daemon script is gone.
	local trigger_script
	trigger_script="$(resolve_trigger_script "$SCRIPT_DIR")" || return 1

	# Define schedule intervals
	local intervals
	case "$schedule" in
	"247")
		intervals='
        <dict>
            <key>Hour</key>
            <integer>0</integer>
            <key>Minute</key>
            <integer>0</integer>
        </dict>
        <dict>
            <key>Hour</key>
            <integer>6</integer>
            <key>Minute</key>
            <integer>0</integer>
        </dict>
        <dict>
            <key>Hour</key>
            <integer>12</integer>
            <key>Minute</key>
            <integer>0</integer>
        </dict>
        <dict>
            <key>Hour</key>
            <integer>18</integer>
            <key>Minute</key>
            <integer>0</integer>
        </dict>'
		;;
	"work")
		# Generate weekday entries (Mon=2 through Fri=6) at 9 AM and 2 PM
		intervals=""
		for weekday in 2 3 4 5 6; do
			for hour in 9 14; do
				intervals+="
        <dict>
            <key>Hour</key>
            <integer>$hour</integer>
            <key>Minute</key>
            <integer>0</integer>
            <key>Weekday</key>
            <integer>$weekday</integer>
        </dict>"
			done
		done
		;;
	"night")
		intervals='
        <dict>
            <key>Hour</key>
            <integer>18</integer>
            <key>Minute</key>
            <integer>0</integer>
        </dict>
        <dict>
            <key>Hour</key>
            <integer>23</integer>
            <key>Minute</key>
            <integer>0</integer>
        </dict>'
		;;
	*)
		print_error "Unknown schedule: $schedule"
		return 1
		;;
	esac

	# A new macOS account has no LaunchAgents directory.
	mkdir -p "$(dirname "$PLIST_PATH")"

	cat >"$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>

    <key>ProgramArguments</key>
    <array>
        <string>$trigger_script</string>
    </array>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>$PATH</string>
    </dict>

    <key>StandardOutPath</key>
    <string>$HOME/Library/Logs/ccblocks.log</string>
    <key>StandardErrorPath</key>
    <string>$HOME/Library/Logs/ccblocks.log</string>

    <key>StartCalendarInterval</key>
    <array>$intervals
    </array>

    <key>RunAtLoad</key>
    <false/>
</dict>
</plist>
EOF

	print_status "Created LaunchAgent plist at: $PLIST_PATH"
}

# Create LaunchAgent plist with custom hours
create_plist_custom() {
	local hours_str="$1"

	# Only the commands that write a unit need the daemon path, so pause,
	# status and remove still work when the daemon script is gone.
	local trigger_script
	trigger_script="$(resolve_trigger_script "$SCRIPT_DIR")" || return 1

	# Convert comma-separated hours to array
	IFS=',' read -ra hours_array <<<"$hours_str"

	# Build intervals XML
	local intervals=""
	for hour in "${hours_array[@]}"; do
		hour=$(echo "$hour" | tr -d ' ')
		intervals+="
        <dict>
            <key>Hour</key>
            <integer>$hour</integer>
            <key>Minute</key>
            <integer>0</integer>
        </dict>"
	done

	# A new macOS account has no LaunchAgents directory.
	mkdir -p "$(dirname "$PLIST_PATH")"

	cat >"$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>

    <key>ProgramArguments</key>
    <array>
        <string>$trigger_script</string>
    </array>

    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>$PATH</string>
    </dict>

    <key>StandardOutPath</key>
    <string>$HOME/Library/Logs/ccblocks.log</string>
    <key>StandardErrorPath</key>
    <string>$HOME/Library/Logs/ccblocks.log</string>

    <key>StartCalendarInterval</key>
    <array>$intervals
    </array>

    <key>RunAtLoad</key>
    <false/>
</dict>
</plist>
EOF

	print_status "Created custom LaunchAgent plist at: $PLIST_PATH"
	print_status "Triggers at: ${hours_str}"
}

# Load LaunchAgent
load_agent() {
	if ! agent_exists; then
		print_error "LaunchAgent plist not found. Run 'setup' first."
		return 1
	fi

	if agent_loaded; then
		print_warning "LaunchAgent already loaded"
		return 0
	fi

	# Use bootstrap for modern macOS (bootout/bootstrap is more reliable than load/unload)
	local uid
	uid=$(id -u)
	if launchctl bootstrap "gui/$uid" "$PLIST_PATH" 2>&1; then
		print_status "LaunchAgent loaded"
		return 0
	fi

	# 112: no GUI domain. Over SSH without a desktop login there is nothing
	# to load into. Any other answer says nothing about the cause.
	local rc=0
	launchctl print "gui/$uid" &>/dev/null || rc=$?
	if [ "$rc" -eq 112 ]; then
		print_error "No GUI login session for this user. Log in at the Mac's screen, then run the same command again."
	else
		print_error "Failed to load LaunchAgent: see the launchctl error above."
	fi
	return 1
}

# Unload LaunchAgent
unload_agent() {
	if [ "$(launchagent_state "$LABEL")" = "stopped" ]; then
		print_warning "LaunchAgent not loaded"
		return 0
	fi

	# Use bootout for modern macOS (bootout/bootstrap is more reliable than load/unload)
	local uid
	uid=$(id -u)
	launchctl bootout "gui/$uid/$LABEL" 2>&1 || true

	# Judge by the job's state, not by bootout's exit code, and give a
	# draining job time to leave.
	if ! wait_for_launchagent_gone "$LABEL"; then
		# The probe says whether launchd holds the job, not whether it runs.
		local held="unknown"
		if agent_loaded; then
			held="loaded"
		fi
		print_error "Failed to unload LaunchAgent. Job state now: $held."
		return 1
	fi
	print_status "LaunchAgent unloaded"
}

# Apply a rewritten plist: the job ends up loaded with the new schedule.
# Every failure names the state it leaves behind. The same command run again
# recovers from each of them.
reload_agent() {
	if ! unload_agent; then
		print_error "The new schedule is written, but the old one was not confirmed unloaded. Run the same command again."
		return 1
	fi

	# load_agent says why it failed and how to recover.
	if ! load_agent; then
		print_error "The new schedule is written, but no schedule is loaded."
		return 1
	fi
}

# Start LaunchAgent immediately
start_agent() {
	if ! agent_loaded; then
		print_error "LaunchAgent not loaded. Run 'load' first."
		return 1
	fi

	launchctl start "$LABEL"
	print_status "LaunchAgent started (triggered manually)"
}

# Check LaunchAgent status
status_agent() {
	echo "ccblocks LaunchAgent Status"
	echo "============================"
	echo ""

	if agent_exists; then
		echo "Plist: ✅ Found at $PLIST_PATH"
	else
		echo "Plist: ❌ Not found"
		return 1
	fi

	if [ "$(launchagent_state "$LABEL")" = "unknown" ]; then
		echo "Status: ❓ Unknown (launchctl did not answer)"
	elif agent_loaded; then
		echo "Status: ✅ Loaded and active"
		echo ""

		# Show schedule
		echo "Schedule:"
		if [ -f "$PLIST_PATH" ]; then
			plutil -p "$PLIST_PATH" | awk '
                /"Hour" =>/ { h = $NF }
                /"Minute" =>/ { m = $NF }
                /"Weekday" =>/ { w = $NF }
                /}/ && h != "" && m != "" {
                    wd = ""
                    if (w == "1") wd = " (Sun)"
                    else if (w == "2") wd = " (Mon)"
                    else if (w == "3") wd = " (Tue)"
                    else if (w == "4") wd = " (Wed)"
                    else if (w == "5") wd = " (Thu)"
                    else if (w == "6") wd = " (Fri)"
                    else if (w == "7") wd = " (Sat)"
                    printf "  %02d:%02d%s\n", h, m, wd
                    h = m = w = ""
                }
            '
		fi
		echo ""

		# Show recent activity from state file
		local last_activity="$CCBLOCKS_CONFIG/.last-activity"
		if [ -f "$last_activity" ]; then
			echo "Recent Activity:"
			echo "  Last trigger: $(cat "$last_activity" 2>/dev/null || echo "unknown")"
		else
			echo "Recent Activity: None yet"
		fi
	else
		echo "Status: ❌ Not loaded"
	fi

	echo ""
	echo "View Logs:"
	echo "  log show --last 1d --info --predicate 'eventMessage CONTAINS[c] \"ccblocks\"'"
}

# Remove LaunchAgent completely
remove_agent() {
	# Also unload when the probe failed: only "stopped" means there is no job.
	if [ "$(launchagent_state "$LABEL")" != "stopped" ]; then
		unload_agent
	fi

	if agent_exists; then
		rm "$PLIST_PATH"
		print_status "Removed LaunchAgent plist"
	fi
}

# Show usage
show_usage() {
	echo "ccblocks LaunchAgent Helper (internal)"
	echo ""
	echo "Usage: $0 <command> [options]"
	echo "Note: This is an internal helper. Use 'ccblocks' command instead."
	echo ""
	echo "Commands:"
	echo "  create [schedule]  - Create LaunchAgent plist (schedules: 247, work, night)"
	echo "  load              - Load LaunchAgent"
	echo "  unload            - Unload LaunchAgent"
	echo "  reload            - Reload LaunchAgent (unload + load)"
	echo "  start             - Trigger LaunchAgent manually"
	echo "  status            - Show LaunchAgent status"
	echo "  remove            - Remove LaunchAgent completely"
	echo "  logs              - Show recent logs"
	echo ""
	echo "Examples:"
	echo "  $0 create 247    # Create with 24/7 schedule"
	echo "  $0 load           # Load the LaunchAgent"
	echo "  $0 status         # Check status"
	echo "  $0 start          # Trigger immediately"
}

# Main command handler
main() {
	local command="${1:-}"

	case "$command" in
	create)
		local schedule="${2:-247}"
		create_plist "$schedule"
		;;
	create_custom)
		local hours="${2:-}"
		if [ -z "$hours" ]; then
			print_error "Custom hours required"
			return 1
		fi
		create_plist_custom "$hours"
		;;
	load)
		load_agent
		;;
	unload)
		unload_agent
		;;
	reload)
		reload_agent
		;;
	start)
		start_agent
		;;
	status)
		status_agent
		;;
	remove)
		remove_agent
		;;
	logs)
		echo "Showing ccblocks logs from system log (last 24 hours):"
		log show --last 1d --info --predicate 'eventMessage CONTAINS[c] "ccblocks"' --style compact
		;;
	-h | --help | help | "")
		show_usage
		;;
	*)
		print_error "Unknown command: $command"
		show_usage
		exit 1
		;;
	esac
}

main "$@"
