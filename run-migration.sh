#!/bin/bash
# One migration pass, bracketed for log legibility. Both the startup pass and
# every scheduled tick call this, so their output is identical.
#
# MIGRATE_BIN exists so test/schedule.bats can point at a stub; in the image
# it resolves to the installed migration script.

# No `set -e`: this script's whole job is to run the migration, capture what it
# exits with, and still print the closing log line — an early abort would skip
# it. No `set -u` either; every variable below is read through a
# ${VAR:-default}. `pipefail` is inert today (this file has no pipelines) but
# stops a future edit that adds one from silently swallowing a failure.
set -o pipefail

MIGRATE_BIN="${MIGRATE_BIN:-/usr/local/bin/github-forgejo-migrate}"

# The migration script builds its colour codes with tput. Under cron there is
# no terminal, and TERM=xterm would still emit escape sequences into the log.
# TERM=dumb makes each tput call produce an empty string instead, so the
# colour variables degrade to "" and the output is plain text.
export TERM=dumb

start_epoch=$(date -u '+%s')
printf '===== migration run started %s =====\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

"$MIGRATE_BIN"
status=$?

printf '===== migration run finished %s (exit %d, %ds) =====\n' \
	"$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
	"$status" \
	"$(($(date -u '+%s') - start_epoch))"

# Said only on failure, and said explicitly, because the code is easy to
# over-read: the migration script has no `set -e` and its per-repo loop runs
# in a pipeline subshell, so this status reflects validation and the initial
# GitHub fetch — not individual repositories.
if [ "$status" -ne 0 ]; then
	printf 'note: this exit code covers validation and the initial GitHub fetch; per-repo failures appear above as text.\n'
fi

# Passed through on purpose: supercronic logs a non-zero job and carries on
# scheduling, which is exactly the behaviour wanted here.
exit "$status"
