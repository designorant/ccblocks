#!/usr/bin/env bash

# ccblocks Systemd Helper (Internal)
# Platform-specific Linux systemd service/timer management
# Note: This is an internal helper script called by main CLI commands

set -euo pipefail

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source common library
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

SERVICE_NAME="ccblocks"
SERVICE_FILE="$HOME/.config/systemd/user/${SERVICE_NAME}@.service"
TIMER_FILE="$HOME/.config/systemd/user/${SERVICE_NAME}@.timer"
TIMER_UNIT="${SERVICE_NAME}@default.timer"
TIMER_LINK="$HOME/.config/systemd/user/timers.target.wants/${TIMER_UNIT}"

# Check if service exists
service_exists() {
	[ -f "$SERVICE_FILE" ]
}

# Activity and enablement are separate states. A timer can run without
# being enabled, and stay enabled while stopped.

# Check if the timer is running now, or on its way in or out. Pause and
# remove must stop a timer in any of those states.
timer_active() {
	[ "$(systemd_unit_state "$TIMER_UNIT")" = "running" ]
}

# Check if the timer has fully started: systemd's own "active".
timer_started() {
	systemctl --user is-active --quiet "$TIMER_UNIT"
}

# Check if the timer starts with the systemd user manager.
# `is-enabled` also exits 0 for a "static" unit: one without an [Install]
# section, as ccblocks 1.1.5 and older wrote. Nothing starts a static timer
# at boot, so only the literal state "enabled" counts.
timer_enabled() {
	[ "$(systemctl --user is-enabled "$TIMER_UNIT" 2>/dev/null)" = "enabled" ]
}

# True when the timer file has no [Install] section, as ccblocks 1.1.5 and
# older wrote it. systemd cannot enable such a unit.
timer_unit_is_legacy() {
	[ -f "$TIMER_FILE" ] && ! grep -q '^\[Install\]' "$TIMER_FILE"
}

# Fail when the systemd user manager cannot be reached, for example over SSH
# without a login session. Every probe would then read as "stopped", and a
# command could report success while the timer keeps firing.
require_user_manager() {
	if systemd_manager_answers "$TIMER_UNIT"; then
		return 0
	fi

	print_error "The systemd user manager did not answer (no session bus, SYSTEMD_OFFLINE, or a chroot). Run this command from a login session of this user, with SYSTEMD_OFFLINE unset." >&2
	return 1
}

# Create systemd service and timer files
create_service() {
	local schedule="${1:-247}"

	# Only the commands that write a unit need the daemon path, so pause,
	# status and remove still work when the daemon script is gone.
	local trigger_script
	trigger_script="$(resolve_trigger_script "$SCRIPT_DIR")" || return 1
	# systemd expands % specifiers in unit values; %% is a literal percent.
	trigger_script="${trigger_script//%/%%}"
	local unit_path="${PATH//%/%%}"

	# Create systemd user directory if it doesn't exist
	mkdir -p "$HOME/.config/systemd/user"

	# Create service file (template)
	cat >"$SERVICE_FILE" <<EOF
[Unit]
Description=ccblocks Claude Code Block Trigger (%i)
After=network.target

[Service]
Type=oneshot
ExecStart="$trigger_script"
SyslogIdentifier=ccblocks
Environment="PATH=$unit_path"
EOF

	# Define timer schedules
	local oncalendar
	case "$schedule" in
	"247")
		oncalendar="*-*-* 00,06,12,18:00:00"
		;;
	"work")
		oncalendar="Mon-Fri *-*-* 09,14:00:00"
		;;
	"night")
		oncalendar="*-*-* 18,23:00:00"
		;;
	*)
		print_error "Unknown schedule: $schedule"
		return 1
		;;
	esac

	# Create timer file (template)
	cat >"$TIMER_FILE" <<EOF
[Unit]
Description=ccblocks Scheduling Timer (%i)

[Timer]
OnCalendar=$oncalendar
Persistent=false

[Install]
WantedBy=timers.target
EOF

	print_status "Created systemd service and timer files"
}

# Create systemd service and timer files with custom hours
create_service_custom() {
	local hours_str="$1"

	# Only the commands that write a unit need the daemon path, so pause,
	# status and remove still work when the daemon script is gone.
	local trigger_script
	trigger_script="$(resolve_trigger_script "$SCRIPT_DIR")" || return 1
	# systemd expands % specifiers in unit values; %% is a literal percent.
	trigger_script="${trigger_script//%/%%}"
	local unit_path="${PATH//%/%%}"

	# Create systemd user directory if it doesn't exist
	mkdir -p "$HOME/.config/systemd/user"

	# Create service file (template)
	cat >"$SERVICE_FILE" <<EOF
[Unit]
Description=ccblocks Claude Code Block Trigger (%i)
After=network.target

[Service]
Type=oneshot
ExecStart="$trigger_script"
SyslogIdentifier=ccblocks
Environment="PATH=$unit_path"
EOF

	# Convert comma-separated hours to systemd OnCalendar format
	# E.g., "0,6,12,18" becomes "*-*-* 00,06,12,18:00:00"
	local formatted_hours
	formatted_hours=$(echo "$hours_str" | tr ',' ' ' | awk '{for(i=1;i<=NF;i++) printf "%02d,", $i}' | sed 's/,$//')
	local oncalendar="*-*-* ${formatted_hours}:00:00"

	# Create timer file (template)
	cat >"$TIMER_FILE" <<EOF
[Unit]
Description=ccblocks Scheduling Timer (%i)

[Timer]
OnCalendar=$oncalendar
Persistent=false

[Install]
WantedBy=timers.target
EOF

	print_status "Created custom systemd service and timer files"
	print_status "Triggers at: ${hours_str}"
}

# Enable and start timer
enable_timer() {
	if ! service_exists; then
		print_error "Service files not found. Run 'create' first."
		return 1
	fi

	# Reload systemd to pick up new files
	systemctl --user daemon-reload

	# Enable and start timer
	systemctl --user enable "$TIMER_UNIT"
	systemctl --user start "$TIMER_UNIT"

	if timer_enabled; then
		print_status "Timer enabled and started"
	else
		# `enable` exits 0 on a unit it cannot enable.
		print_warning "Timer started, but it will not start again after a reboot."
		echo "This unit was written by an older ccblocks. Rewrite it with: ccblocks schedule apply <schedule>"
	fi
}

# Disable and stop timer
disable_timer() {
	local changed=false

	if timer_active; then
		systemctl --user stop "$TIMER_UNIT"
		changed=true
	fi
	if timer_enabled; then
		systemctl --user disable "$TIMER_UNIT"
		changed=true
	fi

	if [ "$changed" = true ]; then
		print_status "Timer disabled and stopped"
	else
		print_warning "Timer not running and not enabled"
	fi
}

# Report a failed apply with the state it left, read from systemd.
apply_failed() {
	# systemd's own word for the enablement, or "unknown" when it gives none.
	local autostart
	autostart=$(systemctl --user is-enabled "$TIMER_UNIT" 2>/dev/null || true)

	print_error "$1 The new schedule is written. Timer state now: $(systemd_unit_state "$TIMER_UNIT"). Autostart: ${autostart:-unknown}. Run the same command again."
}

# Apply rewritten unit files: the timer ends up enabled and running on the new
# schedule, as `schedule apply` leaves it on macOS.
reload_timer() {
	# Stop first. A running timer re-armed by daemon-reload can fire a slot of
	# the new schedule that has already passed today.
	case "$(systemd_unit_state "$TIMER_UNIT")" in
	running)
		if ! systemctl --user stop "$TIMER_UNIT"; then
			apply_failed "Could not stop the timer."
			return 1
		fi
		;;
	unknown)
		# Old systemd answers "unknown" for a unit it has not loaded yet,
		# and rejects a stop of it. Try, but do not fail a first apply.
		# The cost: a bus that drops for exactly this probe and this stop
		# lets the reload re-arm a live timer, which can fire one slot early.
		systemctl --user stop "$TIMER_UNIT" 2>/dev/null || true
		;;
	esac

	if ! systemctl --user daemon-reload; then
		apply_failed "systemd did not reload the unit files."
		return 1
	fi
	print_status "Systemd user daemon reloaded"

	# Enable as well as start: a unit from ccblocks 1.1.5 or older could not be
	# enabled, so an upgraded timer would otherwise stop at the next reboot.
	# A failed enable must not keep the timer from starting.
	systemctl --user enable "$TIMER_UNIT" || true

	if ! systemctl --user start "$TIMER_UNIT"; then
		apply_failed "systemctl could not start the timer."
		return 1
	fi
	if ! timer_started; then
		apply_failed "The timer is not active after the start."
		return 1
	fi

	# `enable` exits 0 on a unit it cannot enable, so ask for the state.
	case "$(systemctl --user is-enabled "$TIMER_UNIT" 2>/dev/null || true)" in
	enabled) ;;
	"")
		apply_failed "The timer runs, but systemd did not say whether it starts at boot."
		return 1
		;;
	*)
		apply_failed "The timer runs, but it will not start again after a reboot."
		return 1
		;;
	esac

	print_status "Timer enabled and started with the new schedule"
}

# Start service immediately
start_service() {
	if ! service_exists; then
		print_error "Service files not found. Run 'create' first."
		return 1
	fi

	systemctl --user start "${SERVICE_NAME}@manual.service"
	print_status "Service started (triggered manually)"
}

# Check service/timer status
status_service() {
	echo "ccblocks Systemd Status"
	echo "======================="
	echo ""

	if service_exists; then
		echo "Service: ✅ Found at $SERVICE_FILE"
		echo "Timer:   ✅ Found at $TIMER_FILE"
	else
		echo "Service: ❌ Not found"
		return 1
	fi

	echo ""
	if timer_enabled; then
		echo "Autostart: ✅ Starts with your systemd user session"
	else
		if timer_unit_is_legacy; then
			echo "Autostart: ❌ Not enabled. This unit was written by an older ccblocks."
			echo "           Rewrite it with: ccblocks schedule apply <schedule>"
		else
			echo "Autostart: ❌ Not enabled. Run 'ccblocks resume' to enable it."
		fi
	fi

	echo ""
	if timer_active; then
		echo "Status: ✅ Timer active"
		echo ""

		# Show timer schedule
		echo "Schedule:"
		systemctl --user cat "${SERVICE_NAME}@default.timer" | grep "OnCalendar" | sed 's/^/  /'
		echo ""

		# Show next trigger
		echo "Next Trigger:"
		systemctl --user list-timers "${SERVICE_NAME}@default.timer" --no-pager | grep -v "^NEXT" | grep "${SERVICE_NAME}" | sed 's/^/  /' || echo "  (calculating...)"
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
		echo "Status: ❌ Timer not active"
	fi

	echo ""
	echo "View Logs:"
	echo "  journalctl --user -t ccblocks -n 50"
}

# Remove service/timer completely
remove_service() {
	if timer_active; then
		systemctl --user stop "$TIMER_UNIT"
	fi
	if timer_enabled; then
		systemctl --user disable "$TIMER_UNIT"
	fi

	# `disable` leaves the link behind when the timer file is already gone.
	if [ -L "$TIMER_LINK" ] || [ -f "$SERVICE_FILE" ] || [ -f "$TIMER_FILE" ]; then
		rm -f "$TIMER_LINK" "$SERVICE_FILE" "$TIMER_FILE"
		systemctl --user daemon-reload
		print_status "Removed systemd service and timer files"
	fi
}

# Show usage
show_usage() {
	echo "ccblocks Systemd Helper (internal)"
	echo ""
	echo "Usage: $0 <command> [options]"
	echo "Note: This is an internal helper. Use 'ccblocks' command instead."
	echo ""
	echo "Commands:"
	echo "  create [schedule]  - Create systemd service/timer (schedules: 247, work, night)"
	echo "  enable             - Enable and start timer"
	echo "  disable            - Disable and stop timer"
	echo "  reload             - Reload systemd (after manual edits)"
	echo "  start              - Trigger service manually"
	echo "  status             - Show service/timer status"
	echo "  remove             - Remove service/timer completely"
	echo "  logs               - Show recent logs"
	echo ""
	echo "Examples:"
	echo "  $0 create 247     # Create with 24/7 schedule"
	echo "  $0 enable          # Enable the timer"
	echo "  $0 status          # Check status"
	echo "  $0 start           # Trigger immediately"
}

# Main command handler
main() {
	local command="${1:-}"

	case "$command" in
	create)
		# Refuse before writing: a unit nobody can load is a half-applied schedule.
		require_user_manager || return 1
		local schedule="${2:-247}"
		create_service "$schedule"
		;;
	create_custom)
		local hours="${2:-}"
		if [ -z "$hours" ]; then
			print_error "Custom hours required"
			return 1
		fi
		require_user_manager || return 1
		create_service_custom "$hours"
		;;
	enable)
		require_user_manager || return 1
		enable_timer
		;;
	disable)
		require_user_manager || return 1
		disable_timer
		;;
	load)
		require_user_manager || return 1
		enable_timer
		;;
	unload)
		require_user_manager || return 1
		disable_timer
		;;
	reload)
		require_user_manager || return 1
		reload_timer
		;;
	start)
		start_service
		;;
	status)
		require_user_manager || return 1
		status_service
		;;
	remove)
		require_user_manager || return 1
		remove_service
		;;
	logs)
		echo "Showing ccblocks logs from journald (last 50 entries):"
		journalctl --user -t ccblocks -n 50 --no-pager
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
