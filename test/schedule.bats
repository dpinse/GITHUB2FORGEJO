#!/usr/bin/env bats
# schedule.bats — the container entrypoint's mode switch and the per-run
# wrapper. No Docker, no Forgejo, no credentials: every external binary is
# replaced by a stub through the MIGRATE_BIN / SUPERCRONIC_BIN /
# RUN_MIGRATION_BIN seams those scripts read.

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
