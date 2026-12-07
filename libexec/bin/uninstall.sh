#!/usr/bin/env bash

# ccblocks Uninstaller
# Complete and safe removal of scheduler (LaunchAgent/systemd) and components

set -euo pipefail

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source common library
# shellcheck source=../lib/common.sh
source "$SCRIPT_DIR/../lib/common.sh"

# Detect OS and initialise OS-specific variables
detect_os || exit 1
init_os_vars "$SCRIPT_DIR/.." || exit 1

# Show what will be removed
show_removal_plan() {
	print_header "ccblocks Uninstallation Plan"
	echo ""

	echo "The following items will be removed:"
	echo ""

	# Check for scheduler
	if [ -f "$CONFIG_PATH" ]; then
		echo "✅ $SCHEDULER_NAME:"
		echo "   Location: $CONFIG_PATH"
		case "$(scheduler_state)" in
		running) echo "   Status: Currently active (will be stopped)" ;;
		stopped) echo "   Status: Not active" ;;
		*) echo "   Status: Unknown (the scheduler did not answer)" ;;
		esac
		echo ""
	else
		echo "❌ $SCHEDULER_NAME: Not found"
		echo ""
	fi

	# Check for project directory
	if [ -d "$SCRIPT_DIR" ]; then
		echo "📂 Project Directory:"
		echo "   Location: $SCRIPT_DIR"
		echo "   Action: Keep directory (you can manually delete if desired)"
		echo ""
	fi

	# Check for config directory
	if [ -d "$CCBLOCKS_CONFIG" ]; then
		echo "⚙️  Configuration:"
		echo "   Location: $CCBLOCKS_CONFIG"
		echo "   Action: You will be asked whether to remove or preserve"
		echo ""
	fi

	echo "🔒 What will NOT be removed:"
	echo "   • Claude CLI installation"
	echo "   • Log files (for reference)"
	echo "   • Project directory (manual deletion if desired)"
	echo ""
}

# Remove scheduler
remove_scheduler() {
	print_status "Removing $SCHEDULER_NAME..."

	if ! [ -f "$CONFIG_PATH" ]; then
		print_warning "No $SCHEDULER_NAME found"
		# A timer file or its enablement link can outlive the main file.
		fallback_cleanup
		return 0
	fi

	# Use helper to remove
	if ! "$HELPER" remove; then
		print_warning "Helper script failed, attempting direct cleanup..."
		fallback_cleanup
	fi

	# Verify removal and do final cleanup if needed. The helper does not
	# know every file an older version left.
	if [ -n "$(scheduler_files)" ]; then
		print_warning "Scheduler files still present, performing final cleanup..."
		fallback_cleanup
	fi

	print_status "$SCHEDULER_NAME files removed"
}

# Fallback cleanup - directly remove scheduler files if helper fails
fallback_cleanup() {
	if [[ "$OS_TYPE" == "Darwin" ]]; then
		# macOS: Unload and remove LaunchAgent
		local plist_path="$HOME/Library/LaunchAgents/ccblocks.plist"

		# Unload a loaded job even when its plist is already gone.
		local uid
		uid=$(id -u)
		if [ "$(launchagent_state "ccblocks")" != "stopped" ]; then
			launchctl bootout "gui/$uid/ccblocks" 2>/dev/null || true
			# bootout can return while the job still drains.
			wait_for_launchagent_gone "ccblocks" || true
		fi

		if [ -f "$plist_path" ]; then
			# Remove plist file (ignore permission errors on hardened systems)
			if rm -f "$plist_path" 2>/dev/null; then
				print_status "Removed LaunchAgent plist: $plist_path"
			fi
		fi

	elif [[ "$OS_TYPE" == "Linux" ]]; then
		# Linux: Disable/stop timer and remove systemd files
		local service_file="$HOME/.config/systemd/user/ccblocks@.service"
		local timer_file="$HOME/.config/systemd/user/ccblocks@.timer"

		# Try to stop and disable timer
		if systemctl --user is-active "ccblocks@default.timer" &>/dev/null; then
			systemctl --user stop "ccblocks@default.timer" 2>/dev/null || true
		fi

		if systemctl --user is-enabled "ccblocks@default.timer" &>/dev/null; then
			systemctl --user disable "ccblocks@default.timer" 2>/dev/null || true
		fi

		# Manually remove symlinks (they survive if systemctl can't reach D-Bus)
		# Common in headless setups, SSH sessions, or when user session isn't properly set up
		local timer_wants="$HOME/.config/systemd/user/timers.target.wants/ccblocks@default.timer"
		local service_wants="$HOME/.config/systemd/user/default.target.wants/ccblocks@default.service"

		if [ -L "$timer_wants" ] || [ -f "$timer_wants" ]; then
			if rm -f "$timer_wants"; then
				print_status "Removed timer symlink from timers.target.wants/"
			fi
		fi

		if [ -L "$service_wants" ] || [ -f "$service_wants" ]; then
			if rm -f "$service_wants"; then
				print_status "Removed service symlink from default.target.wants/"
			fi
		fi

		# Remove service and timer files
		if [ -f "$service_file" ] || [ -f "$timer_file" ]; then
			if rm -f "$service_file" "$timer_file"; then
				print_status "Removed systemd service and timer files"
			fi
		fi

		# The caller reports the final state: this can fail without a manager.
		systemctl --user daemon-reload 2>/dev/null || true
	fi
}

# Print every scheduler file that exists, one per line.
scheduler_files() {
	local file
	local files=("$HOME/Library/LaunchAgents/ccblocks.plist")

	if [[ "$OS_TYPE" == "Linux" ]]; then
		files=(
			"$HOME/.config/systemd/user/ccblocks@.service"
			"$HOME/.config/systemd/user/ccblocks@.timer"
			"$HOME/.config/systemd/user/timers.target.wants/ccblocks@default.timer"
			"$HOME/.config/systemd/user/default.target.wants/ccblocks@default.service"
		)
	fi

	for file in "${files[@]}"; do
		if [ -e "$file" ] || [ -L "$file" ]; then
			echo "$file"
		fi
	done
}

# An earlier uninstall that could not confirm the scheduler stopped leaves
# this marker. Its files are gone by then, so the next run needs another sign
# that a job may still be loaded.
pending_marker() {
	echo "$(dirname "$CCBLOCKS_CONFIG")/.ccblocks-uninstall-pending"
}

# Write the marker, best effort. Keep one that is already a plain file.
# Otherwise remove what sits at its path and create it with noclobber, so a
# symlink planted there is never written through.
write_pending_marker() {
	local marker
	marker=$(pending_marker)

	# Keep a marker that is already a plain file: removing it first would
	# lose it if the new one could not be created.
	if [ -f "$marker" ] && [ ! -L "$marker" ]; then
		return 0
	fi

	mkdir -p "$(dirname "$marker")" 2>/dev/null || true
	rm -f "$marker" 2>/dev/null || true
	(set -o noclobber && : >"$marker") 2>/dev/null || true
}

# Decide how the uninstall ended: stopped, leftover, running or unknown.
# Arguments: the scheduler's state after cleanup, the files still on disk, and
# whether there was anything to remove: a scheduler file before cleanup, or
# the marker of an unfinished uninstall.
uninstall_outcome() {
	local state="$1" leftover="$2" had_scheduler="$3"

	if [ -n "$leftover" ]; then
		echo leftover
	elif [ "$state" = "unknown" ] && [ "$had_scheduler" = false ]; then
		# Nothing was installed, so there was nothing to stop. Failing here
		# would block `brew uninstall` on a machine that never ran setup.
		echo stopped
	else
		echo "$state"
	fi
}

# Say in one line how the uninstall ended.
describe_outcome() {
	case "$1" in
	stopped) echo "$SCHEDULER_NAME stopped and removed" ;;
	leftover) echo "$SCHEDULER_NAME files could NOT be removed" ;;
	running) echo "$SCHEDULER_NAME files removed, but the job is STILL RUNNING" ;;
	*) echo "$SCHEDULER_NAME files removed, but its state is UNKNOWN: the scheduler did not answer" ;;
	esac
}

# Tell the user how to finish an uninstall that did not complete.
show_unfinished_steps() {
	local outcome="$1" leftover="$2"

	case "$outcome" in
	leftover)
		echo "   These files are still there and can start the job again:"
		local file
		while IFS= read -r file; do
			echo "     $file"
		done <<<"$leftover"
		echo "   Remove them, then run 'ccblocks uninstall' again."
		;;
	running)
		if [[ "$OS_TYPE" == "Darwin" ]]; then
			echo "   The job keeps firing until you unload it:"
			echo "     launchctl bootout gui/$(id -u)/ccblocks"
		else
			echo "   The timer keeps firing until you stop it:"
			echo "     systemctl --user stop ccblocks@default.timer"
		fi
		;;
	*)
		if [[ "$OS_TYPE" == "Darwin" ]]; then
			echo "   Check the job with:"
			echo "     launchctl print gui/$(id -u)/ccblocks"
		else
			echo "   A timer that was running keeps firing until the systemd user manager restarts."
			echo "   Run 'ccblocks uninstall' again from a login session of this user,"
			echo "   with SYSTEMD_OFFLINE unset."
		fi
		;;
	esac
}

# Show config directory contents
show_config_contents() {
	if [ ! -d "$CCBLOCKS_CONFIG" ]; then
		return 0
	fi

	echo "📁 Configuration Directory:"
	echo "   Location: $CCBLOCKS_CONFIG"
	echo ""

	# Count files
	local file_count
	file_count=$(find "$CCBLOCKS_CONFIG" -type f 2>/dev/null | wc -l | tr -d ' ')

	if [ "$file_count" -eq 0 ]; then
		echo "   Contents: Empty directory"
		return 0
	fi

	echo "   Contents ($file_count file$([ "$file_count" -ne 1 ] && echo "s")):"

	# Show files with relative paths
	find "$CCBLOCKS_CONFIG" -type f 2>/dev/null | while read -r file; do
		local rel_path="${file#"$CCBLOCKS_CONFIG"/}"
		local size
		if [[ "$OS_TYPE" == "Darwin" ]]; then
			size=$(stat -f "%z" "$file" 2>/dev/null || echo "0")
		else
			size=$(stat -c "%s" "$file" 2>/dev/null || echo "0")
		fi

		# Convert size to human readable
		local human_size
		if [ "$size" -lt 1024 ]; then
			human_size="${size}B"
		elif [ "$size" -lt 1048576 ]; then
			human_size="$((size / 1024))KB"
		else
			human_size="$((size / 1048576))MB"
		fi

		echo "   - $rel_path ($human_size)"
	done

	echo ""
}

# Prompt for config removal
prompt_config_removal() {
	if [ ! -d "$CCBLOCKS_CONFIG" ]; then
		return 0
	fi

	# Count files to decide if it's worth asking
	local file_count
	file_count=$(find "$CCBLOCKS_CONFIG" -type f 2>/dev/null | wc -l | tr -d ' ')

	if [ "$file_count" -eq 0 ]; then
		# Empty directory, just remove it
		print_status "Removing empty config directory..."
		rm -rf "$CCBLOCKS_CONFIG"
		return 0
	fi

	echo ""
	print_header "Configuration Directory"
	echo ""
	show_config_contents

	print_warning "This directory contains your ccblocks configuration"
	echo "If you plan to reinstall ccblocks later, you may want to keep these files."
	echo ""
	read -r -p "Remove configuration directory? [Y/n]: " confirm

	if [[ "$confirm" =~ ^[Nn]$ ]]; then
		print_status "Configuration preserved at: $CCBLOCKS_CONFIG"
		echo "You can manually remove it later with: rm -rf $CCBLOCKS_CONFIG"
		echo ""
		return 0
	else
		remove_config
		return 0
	fi
}

# Remove config directory
remove_config() {
	if [ ! -d "$CCBLOCKS_CONFIG" ]; then
		return 0
	fi

	print_status "Removing configuration directory..."

	if rm -rf "$CCBLOCKS_CONFIG"; then
		print_status "Configuration removed successfully"
	else
		print_error "Failed to remove configuration directory"
		echo "You can manually remove it with: rm -rf $CCBLOCKS_CONFIG"
		return 1
	fi
}

# Create uninstallation log
create_uninstall_log() {
	local outcome="$1"
	# Use temp directory for log to avoid polluting source tree during tests
	local log_file
	if [ -n "${CCBLOCKS_CONFIG:-}" ] && [ -d "$(dirname "$CCBLOCKS_CONFIG")" ] && [ -w "$(dirname "$CCBLOCKS_CONFIG")" ]; then
		log_file="$(dirname "$CCBLOCKS_CONFIG")/ccblocks-uninstall.log"
	else
		log_file="$(mktemp "${TMPDIR:-/tmp}/ccblocks-uninstall.log.XXXXXX")"
	fi

	local config_status="Preserved"

	if [ ! -d "$CCBLOCKS_CONFIG" ]; then
		config_status="Removed"
	fi

	cat >"$log_file" <<EOF
ccblocks Uninstallation Log
===============================

Date: $(date)
User: $(whoami)
System: $(uname -a)

Actions Performed:
- Scheduler: $(describe_outcome "$outcome")
- Configuration directory: $config_status
- Created this log file

Project Directory: $SCRIPT_DIR
(Preserved - delete manually if desired)

Configuration: $config_status
$([ "$config_status" = "Preserved" ] && echo "Location: $CCBLOCKS_CONFIG
To remove: rm -rf $CCBLOCKS_CONFIG" || echo "Configuration was removed from: $CCBLOCKS_CONFIG")

To completely remove ccblocks:
  rm -rf "$SCRIPT_DIR"

To reinstall ccblocks:
  cd "$SCRIPT_DIR"
  ./setup.sh

$([ "$outcome" = "stopped" ] && echo "Uninstallation completed successfully." || echo "Uninstallation did NOT complete: the scheduler was not confirmed removed.")
EOF

	print_status "Created uninstall log: $log_file"
}

# Show final status
show_completion() {
	local outcome="$1" leftover="$2"
	local config_status_icon="📂"
	local config_status_text="preserved"

	if [ ! -d "$CCBLOCKS_CONFIG" ]; then
		config_status_icon="✅"
		config_status_text="removed"
	fi

	echo ""
	if [ "$outcome" = "stopped" ]; then
		print_header "[UNINSTALL] Uninstallation Complete! ✅"
		echo ""
		print_status "ccblocks $SCHEDULER_NAME has been successfully removed"
	else
		print_header "[UNINSTALL] Uninstallation Incomplete ⚠️"
		echo ""
		print_error "$(describe_outcome "$outcome")"
		show_unfinished_steps "$outcome" "$leftover"
	fi
	echo ""

	echo "📋 Summary:"
	if [ "$outcome" = "stopped" ]; then
		echo "   ✅ $(describe_outcome "$outcome")"
	else
		echo "   ❌ $(describe_outcome "$outcome")"
	fi
	echo "   $config_status_icon Configuration $config_status_text"
	echo "   ✅ Created uninstall log"
	echo "   📂 Project directory preserved at: $SCRIPT_DIR"
	echo ""

	echo "🔄 To verify removal:"
	if [[ "$OS_TYPE" == "Darwin" ]]; then
		echo "   launchctl print gui/$(id -u)/ccblocks    # Should say it could not find the service"
		echo "   ls ~/Library/LaunchAgents/ccblocks.plist  # Should not exist"
	else
		echo "   systemctl --user list-timers | grep ccblocks  # Should return nothing"
		echo "   ls ~/.config/systemd/user/ccblocks*  # Should not exist"
	fi
	echo ""

	echo "🗑️  To completely remove ccblocks:"
	if [ -d "$CCBLOCKS_CONFIG" ]; then
		echo "   rm -rf $SCRIPT_DIR $CCBLOCKS_CONFIG"
	else
		echo "   rm -rf $SCRIPT_DIR"
	fi
	echo ""

	echo "🔧 To reinstall later:"
	echo "   cd $SCRIPT_DIR"
	echo "   ./setup.sh"
	echo ""

	print_status "Thank you for using ccblocks!"
}

# Show usage
show_usage() {
	echo "ccblocks Uninstaller"
	echo ""
	echo "Usage: ccblocks uninstall [options]"
	echo ""
	echo "Options:"
	echo "  --force    # Skip prompts, remove config automatically"
	echo "  -h, --help # Show this help message"
	echo ""
	echo "Examples:"
	echo "  ccblocks uninstall         # Interactive (asks about config)"
	echo "  ccblocks uninstall --force # Uninstall without prompts"
}

# Main uninstallation flow
main() {
	local force=false

	# Parse arguments
	while [[ $# -gt 0 ]]; do
		case $1 in
		--force)
			force=true
			shift
			;;
		-h | --help)
			show_usage
			exit 0
			;;
		*)
			print_error "Unknown option: $1"
			show_usage
			exit 1
			;;
		esac
	done

	# Show header
	print_header "[UNINSTALL] ccblocks Uninstaller"
	echo "Safe removal of $SCHEDULER_NAME scheduling system"
	echo ""

	# Show what will be removed
	show_removal_plan

	# Confirmation (unless forced)
	if [ "$force" = false ]; then
		echo ""
		print_warning "This will remove the ccblocks $SCHEDULER_NAME"
		read -r -p "Proceed with uninstallation? [Y/n]: " confirm

		if [[ "$confirm" =~ ^[Nn]$ ]]; then
			print_status "Uninstallation cancelled"
			# Non-zero: `ccblocks uninstall && brew uninstall ccblocks` must
			# not remove the package after a cancel.
			exit 1
		fi
	fi

	echo ""
	print_header "[UNINSTALL] Starting Uninstallation..."

	# Perform removal
	local had_scheduler=false
	if [ -n "$(scheduler_files)" ] || [ -f "$(pending_marker)" ]; then
		had_scheduler=true
		# Before the files go: an uninstall that stops halfway must not look
		# like a machine that never ran setup.
		write_pending_marker
	fi
	remove_scheduler

	# Handle config removal (with force flag support)
	if [ "$force" = true ]; then
		# Force mode: remove config without prompting
		if [ -d "$CCBLOCKS_CONFIG" ]; then
			remove_config
		fi
	else
		# Interactive mode: ask user
		prompt_config_removal
	fi

	# One check after all cleanup decides what the log, the summary and the
	# exit code say.
	local state leftover outcome
	state=$(scheduler_state)
	leftover=$(scheduler_files)
	outcome=$(uninstall_outcome "$state" "$leftover" "$had_scheduler")

	# A marker that cannot be removed must not fail a finished uninstall.
	# An unfinished one writes it here too: a job can be loaded with no file
	# left on disk, and then nothing wrote it before cleanup.
	if [ "$outcome" = "stopped" ]; then
		rm -f "$(pending_marker)" 2>/dev/null || true
	else
		write_pending_marker
	fi

	if [ "$state" = "unknown" ] && [ "$outcome" = "stopped" ]; then
		print_warning "The scheduler did not answer, and no ccblocks scheduler files were found: nothing to stop."
	fi

	create_uninstall_log "$outcome"
	show_completion "$outcome" "$leftover"

	[ "$outcome" = "stopped" ]
}

# Run main function
main "$@"
