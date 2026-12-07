#!/usr/bin/env bats

# Static checks for GitHub Actions workflow security invariants.

load test_helper

setup() {
	setup_test_dir
	TEST_WORKFLOW="${PROJECT_ROOT}/.github/workflows/test.yml"
	PUBLISH_WORKFLOW="${PROJECT_ROOT}/.github/workflows/publish.yml"
}

teardown() {
	teardown_test_dir
}

@test "test workflow uses least-privilege read permissions" {
	run grep -Eq '^permissions:[[:space:]]*\{\}[[:space:]]*$|^permissions:[[:space:]]*$' "$TEST_WORKFLOW"
	assert_success

	run grep -Eq '^[[:space:]]+contents:[[:space:]]+read[[:space:]]*$' "$TEST_WORKFLOW"
	assert_success
}

@test "workflows do not expose untrusted event text in run names" {
	run grep -R "github.event.*message\\|github.event.*title" "${PROJECT_ROOT}/.github/workflows"
	assert_failure
}

@test "workflow actions are pinned to commit SHAs" {
	run grep -RhoE 'uses:[[:space:]]+[^[:space:]]+@[A-Za-z0-9._/-]+' "${PROJECT_ROOT}/.github/workflows"
	assert_success

	while IFS= read -r uses_line; do
		ref="${uses_line##*@}"
		[[ "$ref" =~ ^[0-9a-f]{40}$ ]] || {
			echo "Mutable action ref: $uses_line"
			return 1
		}
	done <<<"$output"
}

# Workflow lines that are not comments.
workflow_code() {
	grep -vE '^[[:space:]]*#' "$1"
}

@test "test workflow uses the runner's Homebrew and downloads no installer" {
	run grep -F 'Homebrew/install' "$TEST_WORKFLOW"
	assert_failure

	run grep -E '^[[:space:]]+run: echo "/home/linuxbrew/\.linuxbrew/bin" >> "\$GITHUB_PATH"$' "$TEST_WORKFLOW"
	assert_success
}

@test "test workflow verifies the shfmt download" {
	download_line=$(grep -nE '^[[:space:]]+curl .*mvdan/sh/releases/download' "$TEST_WORKFLOW" | cut -d: -f1)
	verify_line=$(grep -nE '^[[:space:]]+echo "[0-9a-f]{64}  shfmt" \| sha256sum -c$' "$TEST_WORKFLOW" | cut -d: -f1)
	[ -n "$download_line" ] && [ -n "$verify_line" ]
	[ "$download_line" -lt "$verify_line" ]
}

@test "publish workflow only runs for successful push-triggered test runs" {
	run grep -F "github.event.workflow_run.conclusion == 'success'" "$PUBLISH_WORKFLOW"
	assert_success

	run grep -F "github.event.workflow_run.event == 'push'" "$PUBLISH_WORKFLOW"
	assert_success
}

@test "publish workflow checks out the tested commit in privileged jobs" {
	run grep -F 'ref: ${{ github.event.workflow_run.head_sha }}' "$PUBLISH_WORKFLOW"
	assert_success
	assert_line --index 0 --partial 'ref: ${{ github.event.workflow_run.head_sha }}'
	assert_line --index 1 --partial 'ref: ${{ github.event.workflow_run.head_sha }}'
}

@test "publish job self-heals: runs when the tag is missing or the tap is behind" {
	run grep -F "if: needs.validate.outputs.tag_exists == 'false' || needs.validate.outputs.tap_behind == 'true'" "$PUBLISH_WORKFLOW"
	assert_success
}

@test "publish workflow runs no brew command of its own" {
	# ubuntu-latest ships Homebrew outside PATH; a bare `brew` exits 127.
	run bash -c "$(declare -f workflow_code); workflow_code '$PUBLISH_WORKFLOW' | grep -nE '(^|[^[:alnum:]_/.-])brew[[:space:]]+[a-z-]'"
	assert_failure
}

@test "publish workflow pins a bump action that trusts the tap itself" {
	# Homebrew 6+ refuses untrusted taps; the action runs `brew trust` from v8.
	run grep -oE 'dawidd6/action-homebrew-bump-formula@[0-9a-f]{40} # v[0-9]+' "$PUBLISH_WORKFLOW"
	assert_success

	major="${output##*# v}"
	[ "$major" -ge 8 ]

	# The v7 commit has no trust step, whatever its comment says.
	run grep -F 'action-homebrew-bump-formula@1446dca236b0440c6f02723a3f14f13be2c04ab0' "$PUBLISH_WORKFLOW"
	assert_failure
}

@test "publish workflow only auto-merges the exact bump branch its own account opened" {
	run workflow_code "$PUBLISH_WORKFLOW"
	assert_output --partial 'BRANCH="bump-ccblocks-${VERSION}"'
	assert_output --partial 'ME=$(gh api user --jq .login)'
	assert_output --partial 'select(.headRefName == $branch and .author.login == $me)'
	assert_output --partial '--base master'
	assert_output --partial 'set -o pipefail'

	# --author would switch gh to search, which matches branch names loosely.
	run bash -c "$(declare -f workflow_code); workflow_code '$PUBLISH_WORKFLOW' | grep -F -- '--author'"
	assert_failure
}

@test "publish workflow merges the bump PR only after the tap's CI passes" {
	watch_line=$(workflow_code "$PUBLISH_WORKFLOW" | grep -nE '^[[:space:]]+gh pr checks "\$PR_NUMBER" .*--watch --fail-fast$' | cut -d: -f1)
	merge_line=$(workflow_code "$PUBLISH_WORKFLOW" | grep -nE '^[[:space:]]+gh pr merge "\$PR_NUMBER"' | cut -d: -f1)
	[ -n "$watch_line" ] && [ -n "$merge_line" ]
	[ "$watch_line" -lt "$merge_line" ]
}

@test "publish workflow does not use the deprecated tap-trust bypass" {
	run grep -F 'HOMEBREW_NO_REQUIRE_TAP_TRUST' "$PUBLISH_WORKFLOW"
	assert_failure
}

@test "publish workflow validates VERSION before publishing" {
	run grep -Eq '^[[:space:]]+VERSION_REGEX=' "$PUBLISH_WORKFLOW"
	assert_success

	run grep -Eq 'Version must match' "$PUBLISH_WORKFLOW"
	assert_success
}

@test "publish workflow does not inline version outputs inside shell scripts" {
	run grep -nE 'run:[[:space:]]*\||run:[[:space:]]*$' "$PUBLISH_WORKFLOW"
	assert_success

	run grep -nF '${{ needs.validate.outputs.version }}' "$PUBLISH_WORKFLOW"
	assert_success

	while IFS= read -r expression_line; do
		line_no="${expression_line%%:*}"
		[ "$line_no" -le 1 ] && continue
		start_line=$(((line_no > 5) ? line_no - 5 : 1))
		previous_five="$(sed -n "${start_line},$((line_no - 1))p" "$PUBLISH_WORKFLOW")"
		if echo "$previous_five" | grep -Eq 'run:[[:space:]]*\||run:[[:space:]]*$'; then
			echo "Version output is inlined in a shell run block at line $line_no"
			return 1
		fi
	done <<<"$output"
}
