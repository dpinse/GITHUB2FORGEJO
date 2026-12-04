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

# The compose schedule service sets REQUIRE_CRON_SCHEDULE. Without a schedule it
# would run one pass, exit, and be restarted by its restart policy -- a pass in
# a tight loop. Refuse before any API call instead.
if [ -z "${CRON_SCHEDULE:-}" ] && [ -n "${REQUIRE_CRON_SCHEDULE:-}" ]; then
	printf '[entrypoint] ERROR: this service needs CRON_SCHEDULE (e.g. @daily) in .env. For a single run use: docker compose run --rm migrate\n' >&2
	exit 1
fi

# One-shot mode. Deliberately the first thing that happens: no validation, no
# logging, nothing that could make the default path behave differently.
if [ -z "${CRON_SCHEDULE:-}" ]; then
	exec "$MIGRATE_BIN" "$@"
fi

# ---------------------------------------------------------------------------
# Scheduled mode
# ---------------------------------------------------------------------------
SUPERCRONIC_BIN="${SUPERCRONIC_BIN:-/usr/local/bin/supercronic}"
RUN_MIGRATION_BIN="${RUN_MIGRATION_BIN:-/usr/local/bin/run-migration}"
CRONTAB_PATH="${CRONTAB_PATH:-/tmp/crontab}"

log() {
	printf '%s [scheduler] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1"
}

die() {
	log "ERROR: $1"
	exit 1
}

# 1. The schedule must parse. A typo has to kill the container at
#    `docker compose up`, not leave a healthy-looking container that silently
#    never fires.
printf '%s %s\n' "$CRON_SCHEDULE" "$RUN_MIGRATION_BIN" >"$CRONTAB_PATH" ||
	die "could not write the crontab to $CRONTAB_PATH"

cron_error=$("$SUPERCRONIC_BIN" -test "$CRONTAB_PATH" 2>&1)
cron_status=$?
if [ "$cron_status" -ne 0 ]; then
	# 126/127 mean the shell could not run the binary at all. Reporting that as
	# a syntax error sends you to check a schedule that is probably fine, when
	# the real fault is the image.
	if [ "$cron_status" -eq 126 ] || [ "$cron_status" -eq 127 ]; then
		die "supercronic is missing or not executable at $SUPERCRONIC_BIN - the image is built wrong, not your CRON_SCHEDULE"
	fi
	log "ERROR: CRON_SCHEDULE is not a valid cron expression: $CRON_SCHEDULE"
	log "$cron_error"
	log "Expected 5 fields (minute hour day-of-month month day-of-week), or one"
	log "of @yearly @annually @monthly @weekly @daily @hourly."
	die "refusing to start with an unparseable schedule"
fi

# 2. Nothing can answer a prompt here. or_default() falls back to `read`,
#    which returns empty on EOF rather than failing, so a missing value would
#    quietly run the migration with a blank instead of stopping. Demand the
#    whole required set up front.
missing=()
for required_var in GITHUB_USER FORGEJO_URL FORGEJO_USER FORGEJO_TOKEN; do
	if [ -z "${!required_var:-}" ]; then
		missing+=("$required_var")
	fi
done
if [ "${MIRROR_DIRECTION:-pull}" = "push" ] && [ -z "${GITHUB_TOKEN:-}" ]; then
	missing+=("GITHUB_TOKEN (required when MIRROR_DIRECTION=push)")
fi
if [ "${#missing[@]}" -gt 0 ]; then
	log "ERROR: scheduled mode cannot prompt, so every value must be set in advance."
	for missing_var in "${missing[@]}"; do
		log "ERROR:   missing $missing_var"
	done
	die "refusing to start with incomplete configuration"
fi

# 3. FORCE_SYNC on a timer means unattended deletion. A legitimate choice, and
#    not blocked — but not one to make by forgetting about it either.
force_sync_normalised="$(echo "${FORCE_SYNC:-No}" | tr -d '
' | tr '[:upper:]' '[:lower:]')"
if [[ "$force_sync_normalised" =~ ^y(es)?$ ]]; then
	log "WARNING: FORCE_SYNC is enabled. Every scheduled run will DELETE Forgejo"
	log "WARNING: repositories whose GitHub source no longer exists."
fi

log "schedule: $CRON_SCHEDULE (timezone: ${TZ:-UTC})"

# 4. Run once now. A bad token should surface at `docker compose up`, not at
#    3am. Failure is logged and does not stop the handoff — a GitHub outage
#    during startup must not cost you the scheduler.
log "running an initial pass before starting the scheduler"
"$RUN_MIGRATION_BIN"
initial_status=$?
if [ "$initial_status" -eq 126 ] || [ "$initial_status" -eq 127 ]; then
	# Tolerating this would be actively harmful: the crontab points cron at the
	# same path, so every tick from here on would fail the same way, silently,
	# looking exactly like a run of bad luck with GitHub.
	die "run-migration is missing or not executable at $RUN_MIGRATION_BIN - the image is built wrong; every scheduled run would fail"
elif [ "$initial_status" -ne 0 ]; then
	log "initial pass exited non-zero; starting the scheduler anyway"
fi

# 5. exec so supercronic becomes PID 1 and receives signals directly, which is
#    what makes `docker compose stop` exit promptly instead of waiting out the
#    kill timeout.
log "starting supercronic"
exec "$SUPERCRONIC_BIN" -split-logs "$CRONTAB_PATH"
