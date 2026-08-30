#!/bin/bash
# Container entrypoint. Two modes, selected by whether CRON_SCHEDULE is set:
#
#   unset or empty — exec the migration script once and exit. Byte-for-byte
#                    the behaviour of the pre-scheduler image, so
#                    `docker compose run --rm migrate` and interactive
#                    prompting are untouched.
#   set            — validate, run one pass, then exec supercronic and stay up.
#
# Presence of the variable is the switch; there is no separate mode flag.
#
# MIGRATE_BIN, SUPERCRONIC_BIN, RUN_MIGRATION_BIN and CRONTAB_PATH exist so
# test/schedule.bats can point at stubs; in the image they resolve to the
# real paths.

# No `set -u`: every variable here is already read through a ${VAR:-default}
# guard, and `set -u` makes bash 3.2 error on "${#array[@]}" for an empty
# array — which would break these tests on a stock macOS /bin/bash.
set -o pipefail

MIGRATE_BIN="${MIGRATE_BIN:-/usr/local/bin/github-forgejo-migrate}"

# One-shot mode. Deliberately the first thing that happens: no validation, no
# logging, nothing that could make the default path behave differently.
if [ -z "${CRON_SCHEDULE:-}" ]; then
	exec "$MIGRATE_BIN" "$@"
fi
