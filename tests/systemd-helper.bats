#!/usr/bin/env bats

# Tests for lib/systemd-helper.sh - the unit files it writes.

load test_helper

setup() {
	setup_test_dir
	export HOME="${TEST_TEMP_DIR}/home"
	mkdir -p "$HOME"

	# systemctl must never reach a real systemd from a test. The stub models
	# one user timer whose activity and enablement are separate states:
	#   active   - the file $STUB_STATE_DIR/active exists
	#   enabled  - the timers.target.wants link exists
	#   static   - the timer file has no [Install] section (units from 1.1.5 and older)
	#   disabled - the timer file has [Install] but no link
	# Exit codes follow systemctl: is-active gives 3 for inactive and 4 for a
	# missing unit. STUB_BUS_DOWN=1 makes every call fail as it does without a
	# reachable user manager.
	export STUB_STATE_DIR="${TEST_TEMP_DIR}/systemd-state"
	mkdir -p "$STUB_STATE_DIR" "${TEST_TEMP_DIR}/stubs"
	SYSTEMCTL_LOG="${STUB_STATE_DIR}/log"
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
	if [ -f "$STUB_STATE_DIR/active" ]; then
		exit 0
	elif [ -f "$timer_file" ]; then
		exit 3
	fi
	exit 4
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
stop) [ "$unit" = "ccblocks@default.timer" ] && rm -f "$STUB_STATE_DIR/active" ;;
cat) cat "$timer_file" ;;
daemon-reload) ;;
list-timers) echo "Mon 2026-01-05 06:00:00 UTC 3h left - - ccblocks@default.timer ccblocks@default.service" ;;
esac
exit 0
STUB
	chmod +x "${TEST_TEMP_DIR}/stubs/systemctl"
	export PATH="${TEST_TEMP_DIR}/stubs:$PATH"

	UNIT_DIR="$HOME/.config/systemd/user"
	SERVICE_FILE="$UNIT_DIR/ccblocks@.service"
	TIMER_FILE="$UNIT_DIR/ccblocks@.timer"
	TIMER_LINK="$UNIT_DIR/timers.target.wants/ccblocks@default.timer"
}

teardown() {
	teardown_test_dir
}

# Install the runtime payload under <root>/libexec and print the helper path.
install_payload() {
	local root="$1"
	mkdir -p "$root"
	cp -R "${PROJECT_ROOT}/libexec" "$root/libexec"
	printf '%s/systemd-helper.sh\n' "$(cd "$root/libexec/lib" && pwd -P)"
}

@test "systemd-helper: a Homebrew install records the opt path in ExecStart" {
	local prefix helper
	prefix="$(cd "$TEST_TEMP_DIR" && pwd -P)/home/linuxbrew/.linuxbrew"
	helper=$(install_payload "$prefix/Cellar/ccblocks/1.1.5")
	mkdir -p "$prefix/opt" && ln -s "../Cellar/ccblocks/1.1.5" "$prefix/opt/ccblocks"

	run bash "$helper" create 247
	assert_success

	run grep -Fx "ExecStart=\"$prefix/opt/ccblocks/libexec/ccblocks-daemon.sh\"" "$SERVICE_FILE"
	assert_success
}

@test "systemd-helper: a custom schedule records the opt path in ExecStart" {
	local prefix helper
	prefix="$(cd "$TEST_TEMP_DIR" && pwd -P)/home/linuxbrew/.linuxbrew"
	helper=$(install_payload "$prefix/Cellar/ccblocks/1.1.5")
	mkdir -p "$prefix/opt" && ln -s "../Cellar/ccblocks/1.1.5" "$prefix/opt/ccblocks"

	run bash "$helper" create_custom "0,8,16"
	assert_success

	run grep -Fx "ExecStart=\"$prefix/opt/ccblocks/libexec/ccblocks-daemon.sh\"" "$SERVICE_FILE"
	assert_success
}

@test "systemd-helper: ExecStart is quoted so a path with spaces stays one argument" {
	local root helper
	root="$(cd "$TEST_TEMP_DIR" && pwd -P)/my tools/ccblocks"
	helper=$(install_payload "$root")

	run bash "$helper" create 247
	assert_success

	run grep -Fx "ExecStart=\"$root/libexec/ccblocks-daemon.sh\"" "$SERVICE_FILE"
	assert_success
}

@test "systemd-helper: a percent sign in the path is escaped for systemd" {
	local root helper
	root="$(cd "$TEST_TEMP_DIR" && pwd -P)/tools%i/ccblocks"
	helper=$(install_payload "$root")

	run bash "$helper" create 247
	assert_success

	run grep -Fx "ExecStart=\"${root//%/%%}/libexec/ccblocks-daemon.sh\"" "$SERVICE_FILE"
	assert_success
}

@test "systemd-helper: a percent sign in PATH is escaped for systemd" {
	local root helper
	root="$(cd "$TEST_TEMP_DIR" && pwd -P)/plain"
	helper=$(install_payload "$root")

	PATH="/srv/tools%i/bin:$PATH" run bash "$helper" create 247
	assert_success

	run grep -E '^Environment="PATH=/srv/tools%%i/bin:' "$SERVICE_FILE"
	assert_success
}

@test "systemd-helper: disable and remove still work when the daemon script is missing" {
	local root helper
	root="$(cd "$TEST_TEMP_DIR" && pwd -P)/broken"
	helper=$(install_payload "$root")
	run bash "$helper" create 247
	assert_success
	run bash "$helper" load
	assert_success
	rm "$root/libexec/ccblocks-daemon.sh"

	run bash "$helper" disable
	assert_success
	run grep -Fx -- "--user stop ccblocks@default.timer" "$SYSTEMCTL_LOG"
	assert_success
	run grep -Fx -- "--user disable ccblocks@default.timer" "$SYSTEMCTL_LOG"
	assert_success

	run bash "$helper" remove
	assert_success
	assert [ ! -f "$SERVICE_FILE" ]
	assert [ ! -f "$HOME/.config/systemd/user/ccblocks@.timer" ]
}

@test "systemd-helper: refuses to write a unit when the daemon script is missing" {
	local root helper
	root="$(cd "$TEST_TEMP_DIR" && pwd -P)/broken"
	helper=$(install_payload "$root")
	rm "$root/libexec/ccblocks-daemon.sh"

	run bash "$helper" create 247
	assert_failure
	assert_output --partial "ccblocks-daemon.sh not found"
	assert [ ! -f "$SERVICE_FILE" ]
	assert [ ! -f "$HOME/.config/systemd/user/ccblocks@.timer" ]
}

# --- Enablement and activity ---

# Write the unit files ccblocks 1.1.5 and older produced: no [Install] section.
write_legacy_units() {
	mkdir -p "$UNIT_DIR"
	printf '[Service]\nType=oneshot\nExecStart=/old/Cellar/ccblocks/1.1.3/libexec/ccblocks-daemon.sh\n' >"$SERVICE_FILE"
	printf '[Unit]\nDescription=ccblocks Scheduling Timer (%%i)\n\n[Timer]\nOnCalendar=*-*-* 00,06,12,18:00:00\nPersistent=true\n' >"$TIMER_FILE"
}

timer_is_active() { [ -f "$STUB_STATE_DIR/active" ]; }
set_timer_active() { : >"$STUB_STATE_DIR/active"; }

plain_helper() {
	install_payload "$(cd "$TEST_TEMP_DIR" && pwd -P)/plain"
}

@test "systemd-helper: both timer templates install into timers.target and skip catch-up runs" {
	local helper
	helper=$(plain_helper)

	for args in "create 247" "create_custom 0,8,16"; do
		rm -f "$TIMER_FILE"
		# shellcheck disable=SC2086
		run bash "$helper" $args
		assert_success

		run grep -A1 -Fx '[Install]' "$TIMER_FILE"
		assert_output --partial 'WantedBy=timers.target'
		run grep -Fx 'Persistent=false' "$TIMER_FILE"
		assert_success
	done
}

@test "systemd-helper: a fresh create and load enables and starts the timer" {
	local helper
	helper=$(plain_helper)

	run bash "$helper" create 247
	assert_success
	run bash "$helper" load
	assert_success

	assert [ -L "$TIMER_LINK" ]
	timer_is_active
}

@test "systemd-helper: applying a schedule over a running legacy unit enables it and keeps it running" {
	local helper
	helper=$(plain_helper)
	write_legacy_units
	set_timer_active

	run bash "$helper" create work
	assert_success
	run bash "$helper" reload
	assert_success

	assert [ -L "$TIMER_LINK" ]
	timer_is_active
	run grep -Fx -- "--user enable ccblocks@default.timer" "$SYSTEMCTL_LOG"
	assert_success
}

@test "systemd-helper: applying a schedule to a stopped legacy unit enables and starts it" {
	local helper
	helper=$(plain_helper)
	write_legacy_units

	run bash "$helper" create work
	assert_success
	run bash "$helper" reload
	assert_success

	assert [ -L "$TIMER_LINK" ]
	timer_is_active
}

@test "systemd-helper: reload stops a running timer before daemon-reload re-arms it" {
	local helper stop_line reload_line
	helper=$(plain_helper)
	run bash "$helper" create night
	run bash "$helper" load
	assert_success
	: >"$SYSTEMCTL_LOG"

	run bash "$helper" create work
	assert_success
	run bash "$helper" reload
	assert_success

	stop_line=$(grep -nFx -- "--user stop ccblocks@default.timer" "$SYSTEMCTL_LOG" | head -1 | cut -d: -f1)
	reload_line=$(grep -nFx -- "--user daemon-reload" "$SYSTEMCTL_LOG" | head -1 | cut -d: -f1)
	[ -n "$stop_line" ] && [ -n "$reload_line" ]
	[ "$stop_line" -lt "$reload_line" ]
	timer_is_active
}

@test "systemd-helper: load on an untouched legacy unit says it cannot start at boot" {
	local helper
	helper=$(plain_helper)
	write_legacy_units

	run bash "$helper" load
	assert_success
	assert_output --partial "will not start again after a reboot"
	assert_output --partial "ccblocks schedule apply"
	assert [ ! -e "$TIMER_LINK" ]
}

@test "systemd-helper: status on a running legacy unit points at schedule apply, not resume" {
	local helper
	helper=$(plain_helper)
	write_legacy_units
	set_timer_active

	run bash "$helper" status
	assert_success
	assert_output --partial "Autostart: ❌"
	assert_output --partial "ccblocks schedule apply"
	refute_output --partial "ccblocks resume"
}

@test "systemd-helper: commands fail when the user manager is unreachable" {
	local helper
	helper=$(plain_helper)
	run bash "$helper" create 247
	run bash "$helper" load
	assert_success

	for command in unload disable load enable reload status remove; do
		STUB_BUS_DOWN=1 run bash "$helper" "$command"
		assert_failure
		assert_output --partial "Cannot reach the systemd user manager"
	done

	# Nothing was removed or reported as done.
	assert [ -f "$TIMER_FILE" ]
	assert [ -L "$TIMER_LINK" ]
}

@test "systemd-helper: unload stops a running timer that is not enabled" {
	local helper
	helper=$(plain_helper)
	run bash "$helper" create 247
	assert_success
	set_timer_active

	run bash "$helper" unload
	assert_success

	run timer_is_active
	assert_failure
}

@test "systemd-helper: unload stops and disables an enabled, running timer" {
	local helper
	helper=$(plain_helper)
	run bash "$helper" create 247
	run bash "$helper" load
	assert_success

	run bash "$helper" unload
	assert_success

	assert [ ! -e "$TIMER_LINK" ]
	run timer_is_active
	assert_failure
}

@test "systemd-helper: unload on a stopped, disabled timer warns and succeeds" {
	local helper
	helper=$(plain_helper)
	run bash "$helper" create 247
	assert_success

	run bash "$helper" unload
	assert_success
	assert_output --partial "not running and not enabled"
}

@test "systemd-helper: remove clears the link of an enabled but stopped timer" {
	local helper
	helper=$(plain_helper)
	run bash "$helper" create 247
	run bash "$helper" load
	assert_success
	rm "$STUB_STATE_DIR/active"

	run bash "$helper" remove
	assert_success

	assert [ ! -L "$TIMER_LINK" ]
	assert [ ! -f "$SERVICE_FILE" ]
	assert [ ! -f "$TIMER_FILE" ]
}

@test "systemd-helper: remove stops a running timer that is not enabled" {
	local helper
	helper=$(plain_helper)
	run bash "$helper" create 247
	assert_success
	set_timer_active

	run bash "$helper" remove
	assert_success

	run timer_is_active
	assert_failure
	assert [ ! -f "$TIMER_FILE" ]
}

@test "systemd-helper: remove clears a dangling link when the unit files are already gone" {
	local helper
	helper=$(plain_helper)
	mkdir -p "$(dirname "$TIMER_LINK")"
	ln -s "$TIMER_FILE" "$TIMER_LINK"

	run bash "$helper" remove
	assert_success

	assert [ ! -L "$TIMER_LINK" ]
	run grep -Fx -- "--user daemon-reload" "$SYSTEMCTL_LOG"
	assert_success
}

@test "systemd-helper: status reports a running timer that will not start at boot" {
	local helper
	helper=$(plain_helper)
	run bash "$helper" create 247
	assert_success
	set_timer_active

	run bash "$helper" status
	assert_success
	assert_output --partial "Timer active"
	assert_output --partial "Autostart: ❌"
	assert_output --partial "ccblocks resume"
}

@test "systemd-helper: status reports autostart for an enabled timer" {
	local helper
	helper=$(plain_helper)
	run bash "$helper" create 247
	run bash "$helper" load
	assert_success

	run bash "$helper" status
	assert_success
	assert_output --partial "Autostart: ✅"
}

@test "uninstall: removes a dangling timer link when the service file is already gone" {
	local root
	root="$(cd "$TEST_TEMP_DIR" && pwd -P)/plain"
	install_payload "$root" >/dev/null
	printf '#!/bin/sh\necho Linux\n' >"${TEST_TEMP_DIR}/stubs/uname"
	chmod +x "${TEST_TEMP_DIR}/stubs/uname"
	mkdir -p "$(dirname "$TIMER_LINK")"
	ln -s "$TIMER_FILE" "$TIMER_LINK"

	run bash "$root/libexec/bin/uninstall.sh" --force
	assert_success

	assert [ ! -L "$TIMER_LINK" ]
	run grep -Fx -- "--user daemon-reload" "$SYSTEMCTL_LOG"
	assert_success
}
