#!/usr/bin/env bats

# Tests for the scheduler's real end state: what uninstall and the LaunchAgent
# helper report when the job cannot be stopped or its state cannot be read.
# Both platforms run on any host: `uname` and both scheduler tools are stubs.

load test_helper

setup() {
	setup_test_dir
	install_scheduler_stubs

	ROOT="$(cd "$TEST_TEMP_DIR" && pwd -P)/plain"
	install_payload "$ROOT" >/dev/null
	UNINSTALL="$ROOT/libexec/bin/uninstall.sh"
	AGENT_HELPER="$ROOT/libexec/lib/launchagent-helper.sh"

	export CCBLOCKS_CONFIG="${TEST_TEMP_DIR}/.config/ccblocks"
	mkdir -p "$CCBLOCKS_CONFIG"
	UNINSTALL_LOG="${TEST_TEMP_DIR}/.config/ccblocks-uninstall.log"

	PLIST="$HOME/Library/LaunchAgents/ccblocks.plist"
	UNIT_DIR="$HOME/.config/systemd/user"
}

teardown() {
	# Some tests make a directory read-only.
	chmod -R u+w "$TEST_TEMP_DIR" 2>/dev/null || true
	teardown_test_dir
}

load_agent_job() {
	: >"$STUB_STATE_DIR/loaded"
}

write_plist() {
	mkdir -p "$(dirname "$PLIST")"
	echo "<plist/>" >"$PLIST"
}

write_units() {
	mkdir -p "$UNIT_DIR"
	printf '[Service]\n' >"$UNIT_DIR/ccblocks@.service"
	printf '[Timer]\n\n[Install]\nWantedBy=timers.target\n' >"$UNIT_DIR/ccblocks@.timer"
}

# --- common.sh probes ---

@test "scheduler_state: a launchd job is running only while launchctl print finds it" {
	stub_uname Darwin

	run bash -c "source '$ROOT/libexec/lib/common.sh'; detect_os; scheduler_state"
	assert_output "stopped"

	load_agent_job
	run bash -c "source '$ROOT/libexec/lib/common.sh'; detect_os; scheduler_state"
	assert_output "running"

	# A failed probe is not an absent job.
	STUB_PRINT_DENIED=1 run bash -c "source '$ROOT/libexec/lib/common.sh'; detect_os; scheduler_state"
	assert_output "unknown"

	# Without a GUI domain there is no job in it.
	STUB_NO_GUI_DOMAIN=1 run bash -c "source '$ROOT/libexec/lib/common.sh'; detect_os; scheduler_state"
	assert_output "stopped"
}

@test "scheduler_state: the launchd probe names this user's GUI domain and the ccblocks label" {
	stub_uname Darwin
	load_agent_job

	run bash -c "source '$ROOT/libexec/lib/common.sh'; detect_os; scheduler_state"
	assert_output "running"
	run grep -Fx "print gui/$(id -u)/ccblocks" "$LAUNCHCTL_LOG"
	assert_success
}

@test "scheduler_state: a systemd timer is running, stopped or unknown" {
	stub_uname Linux
	local probe="source '$ROOT/libexec/lib/common.sh'; detect_os; scheduler_state"

	run bash -c "$probe"
	assert_output "stopped"

	write_units
	run bash -c "$probe"
	assert_output "stopped"

	: >"$STUB_STATE_DIR/active"
	run bash -c "$probe"
	assert_output "running"

	STUB_BUS_DOWN=1 run bash -c "$probe"
	assert_output "unknown"

	# Offline mode exits 0 without asking the manager: not "running".
	STUB_OFFLINE=1 run bash -c "$probe"
	assert_output "unknown"
}

@test "scheduler_state: a missing systemd unit is stopped on old and new systemd, a failed query is unknown" {
	stub_uname Linux
	local probe="source '$ROOT/libexec/lib/common.sh'; detect_os; scheduler_state"

	STUB_MISSING_UNIT_RC=3 run bash -c "$probe"
	assert_output "stopped"

	STUB_MISSING_UNIT_RC=4 run bash -c "$probe"
	assert_output "stopped"

	# Very old systemd prints "unknown" with the code it uses for "inactive".
	STUB_MISSING_UNIT_STATE=unknown STUB_MISSING_UNIT_RC=3 run bash -c "$probe"
	assert_output "unknown"
}

# --- uninstall on macOS ---

@test "uninstall (macOS): unloads a loaded job whose plist is already gone" {
	stub_uname Darwin
	load_agent_job

	run bash "$UNINSTALL" --force
	assert_success
	assert_output --partial "Uninstallation Complete"

	assert [ ! -f "$STUB_STATE_DIR/loaded" ]
	run grep -E "^bootout gui/[0-9]+/ccblocks$" "$LAUNCHCTL_LOG"
	assert_success
}

@test "uninstall (macOS): finds the job with print, not with list" {
	stub_uname Darwin
	load_agent_job
	write_plist

	run bash "$UNINSTALL" --force
	assert_success

	run grep -c "^list" "$LAUNCHCTL_LOG"
	assert_output "0"
}

@test "uninstall (macOS): fails and says the job still runs when it cannot be unloaded" {
	stub_uname Darwin
	load_agent_job
	write_plist

	STUB_BOOTOUT_FAILS=1 run bash "$UNINSTALL" --force
	assert_failure
	assert_output --partial "Uninstallation Incomplete"
	assert_output --partial "STILL RUNNING"
	assert_output --partial "launchctl bootout gui/"
	refute_output --partial "Uninstallation Complete"
	refute_output --partial "successfully removed"

	assert [ ! -f "$PLIST" ]
	run grep -F "STILL RUNNING" "$UNINSTALL_LOG"
	assert_success
	run grep -F "Uninstallation completed successfully." "$UNINSTALL_LOG"
	assert_failure
}

@test "uninstall (macOS): a failed probe is not read as an unloaded job" {
	stub_uname Darwin
	load_agent_job
	write_plist

	STUB_PRINT_DENIED=1 STUB_BOOTOUT_FAILS=1 run bash "$UNINSTALL" --force
	assert_failure
	assert_output --partial "UNKNOWN"
	run grep -Fx "bootout gui/$(id -u)/ccblocks" "$LAUNCHCTL_LOG"
	assert_success
}

@test "uninstall (macOS): fails when the plist cannot be removed" {
	stub_uname Darwin
	load_agent_job
	write_plist
	chmod a-w "$(dirname "$PLIST")"
	[ ! -w "$(dirname "$PLIST")" ] || skip "cannot make a directory read-only here (root?)"

	run bash "$UNINSTALL" --force
	assert_failure
	assert_output --partial "files could NOT be removed"
	assert_output --partial "$PLIST"
	refute_output --partial "Uninstallation Complete"
}

@test "uninstall (macOS): waits for a job that drains after bootout" {
	stub_uname Darwin
	load_agent_job
	write_plist

	CCBLOCKS_UNLOAD_WAIT=2 STUB_BOOTOUT_SLOW=3 run bash "$UNINSTALL" --force
	assert_success
	assert [ ! -f "$STUB_STATE_DIR/loaded" ]
}

@test "uninstall: succeeds on a machine that never ran setup" {
	for os in Darwin Linux; do
		stub_uname "$os"
		run bash "$UNINSTALL" --force
		assert_success
		assert_output --partial "Uninstallation Complete"
	done
}

@test "uninstall (Linux): succeeds without a user manager when nothing was ever installed" {
	stub_uname Linux

	STUB_BUS_DOWN=1 run bash "$UNINSTALL" --force
	assert_success
	assert_output --partial "nothing to stop"
}

# --- uninstall on Linux ---

@test "uninstall (Linux): stops a running timer and reports success" {
	stub_uname Linux
	write_units
	: >"$STUB_STATE_DIR/active"

	run bash "$UNINSTALL" --force
	assert_success
	assert_output --partial "Uninstallation Complete"

	assert [ ! -f "$STUB_STATE_DIR/active" ]
	assert [ ! -f "$UNIT_DIR/ccblocks@.service" ]
	run grep -F "Uninstallation completed successfully." "$UNINSTALL_LOG"
	assert_success
}

@test "uninstall (Linux): fails with an unknown state when the user manager is unreachable" {
	stub_uname Linux
	write_units
	: >"$STUB_STATE_DIR/active"

	STUB_BUS_DOWN=1 run bash "$UNINSTALL" --force
	assert_failure
	assert_output --partial "Uninstallation Incomplete"
	assert_output --partial "UNKNOWN"
	assert_output --partial "Run 'ccblocks uninstall' again from a login session"
	refute_output --partial "Uninstallation Complete"

	# The files are gone; the timer was never stopped.
	assert [ ! -f "$UNIT_DIR/ccblocks@.service" ]
	assert [ ! -f "$UNIT_DIR/ccblocks@.timer" ]
	assert [ -f "$STUB_STATE_DIR/active" ]
	run grep -F "UNKNOWN" "$UNINSTALL_LOG"
	assert_success
}

@test "uninstall (Linux): a second run from a reachable session finishes the job" {
	stub_uname Linux
	write_units
	: >"$STUB_STATE_DIR/active"
	STUB_BUS_DOWN=1 run bash "$UNINSTALL" --force
	assert_failure

	run bash "$UNINSTALL" --force
	assert_success
	assert [ ! -f "$STUB_STATE_DIR/active" ]
}

@test "uninstall (Linux): a second run that still cannot reach the manager does not turn into success" {
	stub_uname Linux
	write_units
	: >"$STUB_STATE_DIR/active"
	STUB_BUS_DOWN=1 run bash "$UNINSTALL" --force
	assert_failure

	# The files are gone now; only the marker says a timer may still run.
	STUB_BUS_DOWN=1 run bash "$UNINSTALL" --force
	assert_failure
	assert_output --partial "UNKNOWN"

	run bash "$UNINSTALL" --force
	assert_success
	assert [ ! -f "$STUB_STATE_DIR/active" ]

	# Finished: the next manager-less run has nothing left to doubt.
	STUB_BUS_DOWN=1 run bash "$UNINSTALL" --force
	assert_success
}

@test "uninstall: the pending marker is written before cleanup and never through a symlink" {
	stub_uname Linux
	write_units
	: >"$STUB_STATE_DIR/active"
	local marker="${TEST_TEMP_DIR}/.config/.ccblocks-uninstall-pending"
	local victim="${TEST_TEMP_DIR}/victim"
	echo "keep me" >"$victim"
	ln -s "$victim" "$marker"

	STUB_BUS_DOWN=1 run bash "$UNINSTALL" --force
	assert_failure

	assert [ -f "$marker" ]
	assert [ ! -L "$marker" ]
	assert_equal "$(cat "$victim")" "keep me"
}

@test "uninstall: an uninstall that dies halfway has already left the marker" {
	stub_uname Linux
	write_units
	echo "data" >"$CCBLOCKS_CONFIG/keep.txt"

	# Confirm the uninstall, then end the input at the config prompt.
	run bash -c "printf 'y\n' | bash '$UNINSTALL'"
	assert_failure
	refute_output --partial "Uninstallation Complete"
	assert [ -f "${TEST_TEMP_DIR}/.config/.ccblocks-uninstall-pending" ]
}

@test "uninstall (macOS): a loaded job with no plist that resists unload leaves the marker" {
	stub_uname Darwin
	load_agent_job

	STUB_BOOTOUT_FAILS=1 run bash "$UNINSTALL" --force
	assert_failure
	assert [ -f "${TEST_TEMP_DIR}/.config/.ccblocks-uninstall-pending" ]
}

@test "uninstall: the fallback log gets a fresh name on every run" {
	stub_uname Linux
	export TMPDIR="${TEST_TEMP_DIR}/tmp"
	mkdir -p "$TMPDIR"
	rm -rf "$CCBLOCKS_CONFIG"
	chmod a-w "${TEST_TEMP_DIR}/.config"
	[ ! -w "${TEST_TEMP_DIR}/.config" ] || skip "cannot make a directory read-only here (root?)"

	run bash "$UNINSTALL" --force
	assert_success
	run bash "$UNINSTALL" --force
	assert_success
	assert_equal "$(find "$TMPDIR" -name 'ccblocks-uninstall.log.*' | wc -l | tr -d ' ')" "2"
}

@test "uninstall: a marker that cannot be removed does not fail a finished uninstall" {
	stub_uname Linux
	local marker="${TEST_TEMP_DIR}/.config/.ccblocks-uninstall-pending"
	: >"$marker"
	export CCBLOCKS_CONFIG="${TEST_TEMP_DIR}/.config/ccblocks"
	rm -rf "$CCBLOCKS_CONFIG"
	export TMPDIR="${TEST_TEMP_DIR}/tmp"
	mkdir -p "$TMPDIR"
	chmod a-w "${TEST_TEMP_DIR}/.config"
	[ ! -w "${TEST_TEMP_DIR}/.config" ] || skip "cannot make a directory read-only here (root?)"

	run bash "$UNINSTALL" --force
	assert_success
	assert_output --partial "Uninstallation Complete"
}

@test "uninstall (Linux): does not say Removed for a link it could not remove" {
	stub_uname Linux
	write_units
	local wants="$UNIT_DIR/default.target.wants"
	mkdir -p "$wants"
	ln -s "$UNIT_DIR/ccblocks@.service" "$wants/ccblocks@default.service"
	chmod a-w "$wants"
	[ ! -w "$wants" ] || skip "cannot make a directory read-only here (root?)"

	run bash "$UNINSTALL" --force
	assert_failure
	refute_output --partial "Removed service symlink"
	assert_output --partial "files could NOT be removed"
	assert_output --partial "$wants/ccblocks@default.service"
}

@test "uninstall (Linux): removes the service link an older version left" {
	stub_uname Linux
	write_units
	local legacy_link="$UNIT_DIR/default.target.wants/ccblocks@default.service"
	mkdir -p "$(dirname "$legacy_link")"
	ln -s "$UNIT_DIR/ccblocks@.service" "$legacy_link"

	run bash "$UNINSTALL" --force
	assert_success
	assert [ ! -L "$legacy_link" ]
}

@test "uninstall: a cancelled uninstall exits non-zero and removes nothing" {
	stub_uname Linux
	write_units

	run bash -c "echo n | bash '$UNINSTALL'"
	assert_failure
	assert_output --partial "cancelled"
	assert [ -f "$UNIT_DIR/ccblocks@.service" ]
}

@test "uninstall (Linux): offline mode is not read as a stopped timer" {
	stub_uname Linux
	write_units
	: >"$STUB_STATE_DIR/active"

	STUB_OFFLINE=1 run bash "$UNINSTALL" --force
	assert_failure
	assert_output --partial "UNKNOWN"
}

@test "uninstall (Linux): fails and says the timer still runs when stop fails" {
	stub_uname Linux
	write_units
	: >"$STUB_STATE_DIR/active"

	STUB_FAIL_VERB=stop run bash "$UNINSTALL" --force
	assert_failure
	assert_output --partial "STILL RUNNING"
	assert_output --partial "systemctl --user stop ccblocks@default.timer"
}

# --- LaunchAgent helper ---

@test "launchagent-helper: unload reports success only when the job is gone" {
	stub_uname Darwin
	load_agent_job

	run bash "$AGENT_HELPER" unload
	assert_success
	assert_output --partial "LaunchAgent unloaded"
	assert [ ! -f "$STUB_STATE_DIR/loaded" ]
}

@test "launchagent-helper: unload fails when the job stays loaded" {
	stub_uname Darwin
	load_agent_job

	STUB_BOOTOUT_FAILS=1 run bash "$AGENT_HELPER" unload
	assert_failure
	assert_output --partial "Failed to unload LaunchAgent"
	refute_output --partial "LaunchAgent unloaded"
}

@test "launchagent-helper: unload does not trust a bootout that exits 0" {
	stub_uname Darwin
	load_agent_job

	STUB_BOOTOUT_LIES=1 run bash "$AGENT_HELPER" unload
	assert_failure
	assert_output --partial "Failed to unload LaunchAgent"
}

@test "launchagent-helper: unload waits for a job that drains after bootout" {
	stub_uname Darwin
	load_agent_job

	CCBLOCKS_UNLOAD_WAIT=2 STUB_BOOTOUT_SLOW=3 run bash "$AGENT_HELPER" unload
	assert_success
	assert_output --partial "LaunchAgent unloaded"
}

@test "launchagent-helper: a malformed wait setting falls back to the default instead of crashing" {
	stub_uname Darwin
	load_agent_job

	for value in bad 0.2 08 ""; do
		load_agent_job
		CCBLOCKS_UNLOAD_WAIT="$value" run bash "$AGENT_HELPER" unload
		assert_success
		assert_output --partial "LaunchAgent unloaded"
	done
}

@test "launchagent-helper: status says unknown when the probe fails" {
	stub_uname Darwin
	load_agent_job
	write_plist

	STUB_PRINT_DENIED=1 run bash "$AGENT_HELPER" status
	assert_output --partial "Unknown (launchctl did not answer)"
	refute_output --partial "Not loaded"
}

@test "launchagent-helper: unload does not report success when the probe fails" {
	stub_uname Darwin
	load_agent_job

	STUB_PRINT_DENIED=1 run bash "$AGENT_HELPER" unload
	assert_failure
	refute_output --partial "not loaded"
}

@test "launchagent-helper: remove keeps the plist when the job cannot be unloaded" {
	stub_uname Darwin
	load_agent_job
	write_plist

	STUB_BOOTOUT_FAILS=1 run bash "$AGENT_HELPER" remove
	assert_failure
	assert [ -f "$PLIST" ]
}

# --- schedule apply: a failed activation ---

saved_preset() {
	bash -c "source '$ROOT/libexec/lib/common.sh'; read_schedule_config" | sed -n 's/^preset=//p'
}

apply() {
	bash "$ROOT/libexec/bin/schedule.sh" apply "$@"
}

@test "schedule apply (Linux): success saves the schedule and leaves the timer enabled and running" {
	stub_uname Linux

	run apply work
	assert_success
	assert_output --partial "Applied 'work' schedule"

	assert [ -f "$STUB_STATE_DIR/active" ]
	assert [ -L "$UNIT_DIR/timers.target.wants/ccblocks@default.timer" ]
	assert_equal "$(saved_preset)" "work"
}

@test "schedule apply (Linux): a failed start is an error, names the state and saves the written schedule" {
	stub_uname Linux
	run apply 247
	assert_success

	STUB_FAIL_VERB=start run apply work
	assert_failure
	assert_output --partial "systemctl could not start the timer."
	assert_output --partial "Timer state now: stopped. Autostart: enabled."
	refute_output --partial "Applied 'work' schedule"

	# The unit files hold `work`, so the saved schedule says `work` too.
	run grep -F "OnCalendar=Mon-Fri" "$UNIT_DIR/ccblocks@.timer"
	assert_success
	assert_equal "$(saved_preset)" "work"
	assert [ ! -f "$STUB_STATE_DIR/active" ]
}

@test "schedule apply (Linux): the same command again recovers from a failed start" {
	stub_uname Linux
	STUB_FAIL_VERB=start run apply work
	assert_failure

	run apply work
	assert_success
	assert [ -f "$STUB_STATE_DIR/active" ]
	assert [ -L "$UNIT_DIR/timers.target.wants/ccblocks@default.timer" ]
}

@test "schedule apply (Linux): a failed stop keeps the old timer running and says so" {
	stub_uname Linux
	run apply 247
	assert_success

	STUB_FAIL_VERB=stop run apply work
	assert_failure
	assert_output --partial "Could not stop the timer."
	assert_output --partial "Timer state now: running."
	assert [ -f "$STUB_STATE_DIR/active" ]

	# One reload from the first apply; the failed one never reached it.
	assert_equal "$(grep -cFx -- "--user daemon-reload" "$STUB_STATE_DIR/log")" "1"
}

@test "schedule apply (Linux): a failed enable still starts the timer, then fails" {
	stub_uname Linux

	STUB_FAIL_VERB=enable run apply work
	assert_failure
	assert_output --partial "will not start again after a reboot"
	assert_output --partial "Timer state now: running. Autostart: disabled."
	assert [ -f "$STUB_STATE_DIR/active" ]
}

@test "schedule apply (Linux): a failed reload reports the state systemd gives, not a guess" {
	stub_uname Linux
	run apply 247
	assert_success

	STUB_FAIL_VERB=daemon-reload run apply work
	assert_failure
	assert_output --partial "systemd did not reload the unit files."
	assert_output --partial "Timer state now: stopped."
}

@test "schedule apply (Linux): a timer that is not fully active after the start is an error" {
	stub_uname Linux

	STUB_ACTIVE_STATE=deactivating run apply work
	assert_failure
	assert_output --partial "The timer is not active after the start."
	refute_output --partial "Applied 'work' schedule"
}

@test "schedule apply (Linux): a first apply works when old systemd calls the new unit unknown" {
	stub_uname Linux

	STUB_UNLOADED_IS_UNKNOWN=1 run apply work
	assert_success
	assert [ -f "$STUB_STATE_DIR/active" ]
}

@test "schedule apply (Linux): a bus that drops during the error report gives unknown, not a guess" {
	stub_uname Linux
	local helper="$ROOT/libexec/lib/systemd-helper.sh"
	run apply 247
	assert_success

	# The helper's own report function, with the manager gone.
	STUB_BUS_DOWN=1 run bash -c "source '$ROOT/libexec/lib/common.sh'; eval \"\$(sed -n '/^apply_failed() {/,/^}/p' '$helper')\"; TIMER_UNIT=ccblocks@default.timer; apply_failed 'Probe.'"
	assert_output --partial "Timer state now: unknown. Autostart: unknown."
}

@test "schedule apply (Linux): an unreadable enablement is reported as unread, not as disabled" {
	stub_uname Linux

	STUB_FAIL_VERB=is-enabled run apply work
	assert_failure
	assert_output --partial "systemd did not say whether it starts at boot"
	refute_output --partial "will not start again after a reboot"
}

@test "schedule apply (Linux): refuses in offline mode instead of reporting success" {
	stub_uname Linux

	STUB_OFFLINE=1 run apply work
	assert_failure
	assert_output --partial "The systemd user manager did not answer"
	assert_output --partial "with SYSTEMD_OFFLINE unset"
	refute_output --partial "Applied 'work' schedule"

	# Refused before anything was written.
	assert [ ! -f "$UNIT_DIR/ccblocks@.timer" ]
}

@test "schedule apply: an unwritable config is an error that says the schedule is active" {
	stub_uname Linux
	run apply 247
	assert_success
	chmod a-w "$CCBLOCKS_CONFIG" "$CCBLOCKS_CONFIG/config.json"
	[ ! -w "$CCBLOCKS_CONFIG/config.json" ] || skip "cannot make a file read-only here (root?)"

	run apply work
	assert_failure
	assert_output --partial "The new schedule is active, but it could not be saved"
	assert [ -f "$STUB_STATE_DIR/active" ]
}

@test "schedule apply (macOS): success saves the schedule and loads the job" {
	stub_uname Darwin

	run apply night
	assert_success
	assert [ -f "$STUB_STATE_DIR/loaded" ]
	assert_equal "$(saved_preset)" "night"
}

@test "schedule apply (macOS): a job that will not unload is an error and names the state" {
	stub_uname Darwin
	run apply 247
	assert_success

	STUB_BOOTOUT_FAILS=1 run apply night
	assert_failure
	assert_output --partial "the old one was not confirmed unloaded"
	assert_output --partial "Job state now: loaded."
	refute_output --partial "Applied 'night' schedule"
	assert_equal "$(saved_preset)" "night"
}

@test "schedule apply (macOS): a job that will not load is an error, and the same command recovers" {
	stub_uname Darwin

	STUB_BOOTSTRAP_FAILS=1 run apply night
	assert_failure
	assert_output --partial "no schedule is loaded"
	assert [ ! -f "$STUB_STATE_DIR/loaded" ]

	run apply night
	assert_success
	assert [ -f "$STUB_STATE_DIR/loaded" ]
}

@test "schedule apply (macOS): waits for the old job to drain before loading the new one" {
	stub_uname Darwin
	run apply 247
	assert_success

	CCBLOCKS_UNLOAD_WAIT=2 STUB_BOOTOUT_SLOW=3 run apply night
	assert_success
	assert [ -f "$STUB_STATE_DIR/loaded" ]
	assert [ ! -f "$STUB_STATE_DIR/draining" ]
}

@test "schedule apply (macOS): without a GUI login it says to log in, not to retry blindly" {
	stub_uname Darwin

	STUB_NO_GUI_DOMAIN=1 run apply night
	assert_failure
	assert_output --partial "No GUI login session for this user"
	assert_output --partial "no schedule is loaded"
}

@test "launchagent-helper: create makes the LaunchAgents directory when it is missing" {
	stub_uname Darwin
	assert [ ! -d "$HOME/Library/LaunchAgents" ]

	for args in "create 247" "create_custom 0,8,16"; do
		rm -rf "$HOME/Library"
		# shellcheck disable=SC2086
		run bash "$AGENT_HELPER" $args
		assert_success
		assert [ -f "$PLIST" ]
	done
}
