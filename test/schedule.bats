#!/usr/bin/env bats
# schedule.bats — the container entrypoint's mode switch and the per-run
# wrapper. No Docker, no Forgejo, no credentials: every external binary is
# replaced by a stub through the MIGRATE_BIN / SUPERCRONIC_BIN /
# RUN_MIGRATION_BIN seams those scripts read.

# `run -127` below is a bats 1.5 feature; declare the floor so an older bats
# fails loudly here instead of silently mis-running the suite.
bats_require_minimum_version 1.5.0

ENTRYPOINT="$BATS_TEST_DIRNAME/../docker-entrypoint.sh"
RUNNER="$BATS_TEST_DIRNAME/../run-migration.sh"

setup() {
	STUBS="$BATS_TEST_TMPDIR/stubs"
	mkdir -p "$STUBS"

	# Stands in for the migration script.
	cat >"$STUBS/migrate" <<-'STUB'
		#!/bin/bash
		echo "MIGRATE_RAN args=$*"
		exit 0
	STUB

	# Stands in for the migration script, failing.
	cat >"$STUBS/migrate-fail" <<-'STUB'
		#!/bin/bash
		echo "MIGRATE_RAN args=$*"
		exit 3
	STUB

	# Stands in for supercronic: accepts -test, and on a real invocation
	# reports the crontab it was handed instead of blocking forever.
	cat >"$STUBS/supercronic" <<-'STUB'
		#!/bin/bash
		if [ "$1" = "-test" ]; then
			echo "crontab is valid"
			exit 0
		fi
		echo "SUPERCRONIC_RAN crontab=$(cat "${@: -1}")"
		exit 0
	STUB

	# Stands in for supercronic rejecting a crontab.
	cat >"$STUBS/supercronic-bad" <<-'STUB'
		#!/bin/bash
		echo "cron: syntax error near 'nonsense'" >&2
		exit 1
	STUB

	chmod +x "$STUBS"/*

	export MIGRATE_BIN="$STUBS/migrate"
	export SUPERCRONIC_BIN="$STUBS/supercronic"
	export RUN_MIGRATION_BIN="$RUNNER"
	export CRONTAB_PATH="$BATS_TEST_TMPDIR/crontab"

	export GITHUB_USER=testuser
	export FORGEJO_URL=http://localhost:3000
	export FORGEJO_USER=testuser
	export FORGEJO_TOKEN=faketoken
	unset CRON_SCHEDULE FORCE_SYNC MIRROR_DIRECTION GITHUB_TOKEN TZ
}

@test "runner: brackets the run with start and finish delimiters" {
	run bash "$RUNNER"
	[ "$status" -eq 0 ]
	[[ "$output" == *"migration run started"* ]]
	[[ "$output" == *"MIGRATE_RAN"* ]]
	[[ "$output" == *"migration run finished"* ]]
	[[ "$output" == *"exit 0"* ]]
}

@test "runner: passes the migration script's exit code through" {
	export MIGRATE_BIN="$STUBS/migrate-fail"
	run bash "$RUNNER"
	[ "$status" -eq 3 ]
	[[ "$output" == *"exit 3"* ]]
}

@test "runner: explains what the exit code covers only when it failed" {
	export MIGRATE_BIN="$STUBS/migrate-fail"
	run bash "$RUNNER"
	[[ "$output" == *"per-repo failures appear above"* ]]

	export MIGRATE_BIN="$STUBS/migrate"
	run bash "$RUNNER"
	[[ "$output" != *"per-repo failures appear above"* ]]
}

@test "runner: forces TERM=dumb so logs carry no escape sequences" {
	cat >"$STUBS/migrate-term" <<-'STUB'
		#!/bin/bash
		echo "TERM_SEEN=$TERM"
	STUB
	chmod +x "$STUBS/migrate-term"
	export MIGRATE_BIN="$STUBS/migrate-term"
	export TERM=xterm

	run bash "$RUNNER"
	[[ "$output" == *"TERM_SEEN=dumb"* ]]
}

@test "runner: a missing migration binary still brackets the run" {
	# 127 from a bad MIGRATE_BIN means the migration never started, so the
	# closing note about validation and the GitHub fetch does not apply to it.
	# Pinned so the brackets keep framing the failure rather than vanishing.
	export MIGRATE_BIN="$STUBS/does-not-exist"
	# `run -127` rather than a bare `run`: it asserts the code and keeps bats
	# from warning that an unexpected 127 escaped.
	run -127 bash "$RUNNER"
	[[ "$output" == *"migration run started"* ]]
	[[ "$output" == *"migration run finished"* ]]
	[[ "$output" == *"exit 127"* ]]
}

@test "entrypoint: unset CRON_SCHEDULE runs the migration script once" {
	run bash "$ENTRYPOINT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"MIGRATE_RAN"* ]]
	[[ "$output" != *"SUPERCRONIC_RAN"* ]]
	[[ "$output" != *"migration run started"* ]]
}

@test "entrypoint: empty CRON_SCHEDULE runs the migration script once" {
	export CRON_SCHEDULE=""
	run bash "$ENTRYPOINT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"MIGRATE_RAN"* ]]
	[[ "$output" != *"SUPERCRONIC_RAN"* ]]
}

@test "entrypoint: one-shot mode forwards its arguments" {
	run bash "$ENTRYPOINT" --some-flag value
	[ "$status" -eq 0 ]
	[[ "$output" == *"MIGRATE_RAN args=--some-flag value"* ]]
}

@test "entrypoint: one-shot mode does not pre-flight the config" {
	# No prompting is possible under a scheduler, so scheduled mode demands
	# complete config. One-shot mode must NOT, or it would break the
	# interactive path the script has always had.
	unset FORGEJO_TOKEN
	run bash "$ENTRYPOINT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"MIGRATE_RAN"* ]]
}

@test "entrypoint: valid schedule runs one pass then hands off to supercronic" {
	export CRON_SCHEDULE="0 3 * * *"
	run bash "$ENTRYPOINT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"migration run started"* ]]
	[[ "$output" == *"MIGRATE_RAN"* ]]
	[[ "$output" == *"SUPERCRONIC_RAN"* ]]
}

@test "entrypoint: the generated crontab pairs the schedule with the runner" {
	export CRON_SCHEDULE="0 3 * * *"
	run bash "$ENTRYPOINT"
	[ "$status" -eq 0 ]
	[ -f "$CRONTAB_PATH" ]
	[[ "$(cat "$CRONTAB_PATH")" == "0 3 * * * $RUNNER" ]]
}

@test "entrypoint: an unparseable schedule kills the container at startup" {
	export CRON_SCHEDULE="nonsense"
	export SUPERCRONIC_BIN="$STUBS/supercronic-bad"
	run bash "$ENTRYPOINT"
	[ "$status" -ne 0 ]
	[[ "$output" == *"CRON_SCHEDULE"* ]]
	[[ "$output" == *"syntax error"* ]]
	[[ "$output" != *"MIGRATE_RAN"* ]]
}

@test "entrypoint: scheduled mode rejects incomplete config instead of prompting" {
	export CRON_SCHEDULE="@daily"
	unset FORGEJO_TOKEN
	run bash "$ENTRYPOINT"
	[ "$status" -ne 0 ]
	[[ "$output" == *"FORGEJO_TOKEN"* ]]
	[[ "$output" != *"MIGRATE_RAN"* ]]
	[[ "$output" != *"SUPERCRONIC_RAN"* ]]
}

@test "entrypoint: scheduled mode names every missing variable at once" {
	export CRON_SCHEDULE="@daily"
	unset FORGEJO_TOKEN FORGEJO_USER GITHUB_USER
	run bash "$ENTRYPOINT"
	[ "$status" -ne 0 ]
	[[ "$output" == *"GITHUB_USER"* ]]
	[[ "$output" == *"FORGEJO_USER"* ]]
	[[ "$output" == *"FORGEJO_TOKEN"* ]]
}

@test "entrypoint: push direction additionally requires GITHUB_TOKEN" {
	export CRON_SCHEDULE="@daily"
	export MIRROR_DIRECTION=push
	run bash "$ENTRYPOINT"
	[ "$status" -ne 0 ]
	[[ "$output" == *"GITHUB_TOKEN"* ]]

	export GITHUB_TOKEN=faketoken
	run bash "$ENTRYPOINT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"SUPERCRONIC_RAN"* ]]
}

@test "entrypoint: warns loudly when FORCE_SYNC deletes on a timer" {
	export CRON_SCHEDULE="@daily"
	export FORCE_SYNC=Yes
	run bash "$ENTRYPOINT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"WARNING"* ]]
	[[ "$output" == *"FORCE_SYNC"* ]]
	[[ "$output" == *"DELETE"* ]]
}

@test "entrypoint: no FORCE_SYNC warning when it is off" {
	export CRON_SCHEDULE="@daily"
	export FORCE_SYNC=No
	run bash "$ENTRYPOINT"
	[ "$status" -eq 0 ]
	[[ "$output" != *"FORCE_SYNC"* ]]
}

@test "entrypoint: a failing startup pass still hands off to supercronic" {
	export CRON_SCHEDULE="@daily"
	export MIGRATE_BIN="$STUBS/migrate-fail"
	run bash "$ENTRYPOINT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"exited non-zero"* ]]
	[[ "$output" == *"SUPERCRONIC_RAN"* ]]
}

@test "entrypoint: a missing supercronic is not blamed on the cron expression" {
	export CRON_SCHEDULE="@daily"
	export SUPERCRONIC_BIN="$STUBS/not-installed"
	run bash "$ENTRYPOINT"
	[ "$status" -ne 0 ]
	[[ "$output" == *"supercronic is missing"* ]]
	[[ "$output" != *"not a valid cron expression"* ]]
}

@test "entrypoint: a missing run-migration fails fast rather than looking transient" {
	# The crontab points cron at this same path, so tolerating it would mean
	# every future tick failing silently and indistinguishably from an outage.
	export CRON_SCHEDULE="@daily"
	export RUN_MIGRATION_BIN="$STUBS/not-installed"
	run bash "$ENTRYPOINT"
	[ "$status" -ne 0 ]
	[[ "$output" == *"run-migration is missing"* ]]
	[[ "$output" != *"starting the scheduler anyway"* ]]
	[[ "$output" != *"SUPERCRONIC_RAN"* ]]
}

@test "entrypoint: FORCE_SYNC only warns for values the migration script reads as yes" {
	# github-forgejo-migrate.sh lowercases then matches ^y(es)?$, so "Yolo" is
	# No to it. The banner must not claim deletions that will not happen.
	export CRON_SCHEDULE="@daily"
	export FORCE_SYNC=Yolo
	run bash "$ENTRYPOINT"
	[ "$status" -eq 0 ]
	[[ "$output" != *"WARNING"* ]]
}

@test "entrypoint: reports the schedule it is running on" {
	export CRON_SCHEDULE="0 3 * * *"
	run bash "$ENTRYPOINT"
	[[ "$output" == *"0 3 * * *"* ]]
	[[ "$output" == *"UTC"* ]]
}
