# Cron scheduler for the migration container

Design, 2026-08-27.

Run `github-forgejo-migrate.sh` on a schedule inside the container, configured
by a cron expression in `.env`.

## Problem

The script is one-shot: enumerate GitHub repos, create or mirror them in
Forgejo, optionally prune with `FORCE_SYNC`. Once mirrors exist, Forgejo keeps
their *content* current on its own — pull mirrors on the instance interval, push
mirrors on `PUSH_MIRROR_INTERVAL`. What nothing keeps current is the *set* of
mirrored repos: a repository created on GitHub after the last run never appears
in Forgejo, and one deleted on GitHub lingers.

Closing that gap means re-running the script periodically. Today that is the
operator's problem, solved with host cron or a systemd timer.

## Scope

Each scheduled tick re-runs the full migration pass — nothing more. Forcing
`mirror-sync` on existing repos, `last_error` health checks (`TODO.md` item 5),
and retry or backoff beyond "the next tick tries again" are all out of scope.

Scheduling is a container feature. The bare script stays one-shot; running it
outside Docker still means host cron.

## Approach

`supercronic` — a static Go binary built for cron in containers — as a pinned,
checksum-verified download in the Dockerfile.

The alternative was busybox `crond`, already present in the Alpine base and so
free of any new dependency. It was rejected on one point: cron jobs under
`crond` do not inherit the container environment, and this tool's entire
configuration surface is environment variables fed by Compose's `env_file`.
Bridging that gap means the entrypoint writing `export -p` output — including
`GITHUB_TOKEN` and `FORGEJO_TOKEN` — to a file the job sources. That puts
secrets on the container filesystem and contradicts the property `DESIGN.md` and
the `Dockerfile` both state explicitly: the script holds no state and writes
nothing. Paying for a convenience feature with a security regression is the
wrong trade. `supercronic` inherits the parent environment, logs to
stdout/stderr, and runs unprivileged, so `USER 10001` survives.

A plain `while :; do run; sleep $INTERVAL; done` loop was also considered and
rejected: it cannot express "3am daily", and its interval drifts because it
measures from the end of the previous run.

The cost of `supercronic` is a downloaded binary — a new supply-chain surface,
mitigated by pinning the version and verifying a sha256, the same discipline
already applied to `alpine:3.22`.

## Architecture

### Entrypoint becomes a mode switch

`ENTRYPOINT` changes from the migration script to a new
`docker-entrypoint.sh`. The migration script stays at
`/usr/local/bin/github-forgejo-migrate`, unmodified in how it is installed.

The wrapper switches on whether `CRON_SCHEDULE` is set:

- **Empty or unset** — `exec` the migration script, passing arguments through.
  Behavior is identical to today, so `docker compose run --rm migrate` and
  interactive prompting are untouched.
- **Set** — scheduled mode.

Presence of the variable is the switch; there is no separate mode flag. One
variable to document, and existing users see no change.

### Scheduled-mode startup

1. **Validate the cron expression** with `supercronic`'s crontab-test mode.
   A parse failure exits non-zero with the error. A typo'd schedule must kill
   the container at `docker compose up`, not silently never fire.
2. **Validate required configuration.** `GITHUB_USER`, `FORGEJO_URL`,
   `FORGEJO_USER`, `FORGEJO_TOKEN` must be non-empty, plus `GITHUB_TOKEN` when
   `MIRROR_DIRECTION=push`. Any missing one exits non-zero naming it.

   This is load-bearing, not defensive padding. `or_default` prompts for
   anything unset; with no TTY that `read` hits EOF and returns empty, so the
   run proceeds with empty values rather than failing. Scheduled mode has nobody
   to answer a prompt, so incomplete configuration has to be a startup error.
3. **Warn on `FORCE_SYNC=Yes`.** Unattended deletion of Forgejo repos on a timer
   is a legitimate combination and is not blocked, but it is logged prominently
   at startup so it cannot be set once and forgotten.
4. **Run the migration pass once**, logged like any scheduled run. Startup
   feedback that credentials work beats discovering a bad token at 3am. The cost
   is one extra pass per container restart.
5. **`exec supercronic`** with the generated crontab, so it becomes PID 1 and
   receives signals directly — `docker compose stop` terminates cleanly instead
   of waiting out the kill timeout.

### Each scheduled run

The crontab entry wraps the script rather than invoking it bare:

- **Overlap guard.** `flock -n` on a lockfile — busybox provides `flock`, so no
  new dependency. If a run is still in progress when the next tick fires, the
  new tick logs `previous run still in progress, skipping` and exits. Plausible
  with a large account against Forgejo's 1800s migrate timeout; without the
  guard, two passes race on the same Forgejo repos.
- **Delimited output.** A start line with the UTC timestamp, the script's own
  output, then an end line carrying exit code and duration. Otherwise a week of
  `docker compose logs` is an undifferentiated wall.
- **Plain text.** `TERM=dumb` for the job, so `tput setaf` yields empty strings
  instead of escape sequences in the log. The script assigns colors through
  `$(...)` and does not use `set -e`, so they degrade to empty cleanly.
- **Failure is logged, never fatal.** The wrapper always exits 0 to
  `supercronic`; the real exit code goes in the end line. A transient GitHub
  outage must not take the scheduler down or start a restart loop that re-fires
  the startup pass.

  What that exit code means is worth stating plainly: the script has no
  `set -e`, and its per-repo loop runs in a pipeline subshell, so the status
  reflects validation and the initial GitHub fetch — not individual repo
  failures. Per-repo errors appear as text in the log. The end line is not a
  health signal for the whole run, and the docs say so.

## Configuration

New in `.env.example`, under a new `# --- Schedule ---` heading:

```
# Leave blank for a single run and exit (the default, and how
# `docker compose run --rm migrate` is meant to be used). Set a 5-field cron
# expression to keep the container running and re-scan on that schedule.
# Descriptors like @daily and @every 6h also work. Times are UTC unless TZ is set.
CRON_SCHEDULE=
# Optional: IANA zone for the schedule, e.g. America/Toronto
TZ=
```

`TZ` earns its place because `0 3 * * *` meaning 3am UTC when 3am local was
intended is the most common way a container schedule surprises its operator. It
costs a `tzdata` package in the image.

Compose gains a `schedule` service building the same image, with
`restart: unless-stopped` and without `stdin_open`/`tty` — nothing interactive
can happen there.

The `migrate` service keeps its `env_file` but adds an `environment:` entry
pinning `CRON_SCHEDULE=` to empty. Both services read the same `.env`, so
without this an operator who sets `CRON_SCHEDULE` for the `schedule` service
would also flip `docker compose run --rm migrate` into scheduled mode — turning
a one-shot run into a container that never exits. The override makes `migrate`
one-shot unconditionally, which is the whole point of keeping it.

## Push-mirror duplication

`TODO.md` bug 1: a re-run POSTs a second push mirror for a repo that already has
one, because the `already exists` path sets `success=true` and the push-mirror
block at `github-forgejo-migrate.sh:606` gates only on that. Forgejo does not
deduplicate; this was confirmed directly.

Scheduling is what makes the bug bite. Today it is a footgun hit on an
occasional manual re-run. With `CRON_SCHEDULE=@daily` and
`MIRROR_DIRECTION=push` it becomes one duplicate push mirror per repo per day,
accumulating silently — thirty configs pushing the same content to the same
place after a month. Shipping the scheduler without this fix would convert a
latent bug into an automated one, so the fix is part of this work.

The fix is the option `TODO.md` already identifies as more robust: `GET
/repos/{owner}/{repo}/push_mirrors` before creating, and skip when a mirror for
that remote address is already present. The rejected alternative — tracking
whether the run *created* the repo and only adding a push mirror in that case —
loses the ability to repair a half-configured repo.

`TODO.md` item 1 is deleted once this lands.

## Testing

**`test/schedule.bats`** — new, credential-free in the style of
`validation.bats`, covering the entrypoint:

- blank `CRON_SCHEDULE` execs the migration script unchanged
- an invalid cron expression exits non-zero with the parse error
- a missing required variable in scheduled mode exits non-zero rather than
  hanging on a prompt
- `FORCE_SYNC=Yes` produces the startup warning
- the flock guard skips a run while the lock is held

**`test/strategy.bats`** — gains the two-run assertion for the push-mirror fix:
the push-mirror count for a repo stays at 1 across two consecutive runs. E2E,
so it needs a live Forgejo.

**Build and CI.** The `test` stage's `CMD` becomes
`test/validation.bats test/schedule.bats`, so `docker compose run --rm --build
test` and CI both pick the new suite up. The existing `COPY . /work` and the
CRLF-normalizing `find` already cover `docker-entrypoint.sh` through the `*.sh`
pattern.

`.github/workflows/ci.yml` enumerates files explicitly in three places and each
needs updating: the `shellcheck` step and the `shfmt` step both gain
`docker-entrypoint.sh`, and the `validation` job's `bats` invocation gains
`test/schedule.bats`. `lint.sh` enumerates the same shell files and needs
`docker-entrypoint.sh` too.

## Documentation

- `.env.example` — the `# --- Schedule ---` block above.
- `README.md` — `CRON_SCHEDULE` and `TZ` in the environment-variable table, plus
  a short "Running on a schedule" section covering the `schedule` service, how
  to read the logs, and what the per-run exit code does and does not tell you.
- `DESIGN.md` — an entry recording why `supercronic` over busybox `crond` (the
  secrets-to-disk regression), why the entrypoint switches on variable presence
  rather than a mode flag, and the pinned-binary trade-off.
- `TODO.md` — delete item 1.
