#!/usr/bin/env bats

# Tests for lib/systemd-helper.sh - the unit files it writes.

load test_helper

setup() {
	setup_test_dir
	export HOME="${TEST_TEMP_DIR}/home"
	mkdir -p "$HOME"

	# systemctl must never reach a real systemd from a test.
	mkdir -p "${TEST_TEMP_DIR}/stubs"
	SYSTEMCTL_LOG="${TEST_TEMP_DIR}/systemctl.log"
	printf '#!/bin/sh\necho "$*" >>"%s"\nexit 0\n' "$SYSTEMCTL_LOG" >"${TEST_TEMP_DIR}/stubs/systemctl"
	chmod +x "${TEST_TEMP_DIR}/stubs/systemctl"
	export PATH="${TEST_TEMP_DIR}/stubs:$PATH"

	SERVICE_FILE="$HOME/.config/systemd/user/ccblocks@.service"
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
