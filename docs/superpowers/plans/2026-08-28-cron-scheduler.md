# Cron Scheduler Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let the migration container re-run `github-forgejo-migrate.sh` on a cron schedule set by `CRON_SCHEDULE` in `.env`, and fix the push-mirror duplication bug that scheduling would otherwise automate.

**Architecture:** A new `docker-entrypoint.sh` switches on `CRON_SCHEDULE`: empty means `exec` the migration script once (identical to today), set means validate the config, run one pass, then `exec supercronic`. Both the startup pass and every scheduled tick go through one shared wrapper, `run-migration.sh`, so their log output is identical.

**Tech Stack:** bash, Alpine 3.22, supercronic v0.2.49, bats, Docker Compose.

---

## Corrections to the spec

The spec at `docs/superpowers/specs/2026-08-27-cron-scheduler-design.md` was written before upstream docs were checked. Four things in it are wrong; this plan is the authority where they disagree.

1. **No `flock` guard.** Supercronic already serializes a job with itself — *"Supercronic will wait for a given job to finish before that job is scheduled again"*; overlap is opt-in via `-overlapping`. The spec's lockfile and its test are dropped as redundant.
2. **No `@every 6h`.** Supercronic parses with `gorhill/cronexpr`, not `robfig/cron`. Supported descriptors are `@yearly`, `@annually`, `@monthly`, `@weekly`, `@daily`, `@hourly` only. The spec's `.env.example` text would have documented an example that fails to parse.
3. **The wrapper does not swallow the exit code.** Supercronic keeps scheduling after a failed job on its own, so passing the real code through satisfies "log it, keep scheduling" *and* gets supercronic's own failure logging. The spec's "always exit 0" is dropped.
4. **`lint.sh` needs no file-list change.** It takes the script as `$1` (`SCRIPT="${1:-./github-forgejo-migrate.sh}"`), so there is no list to extend. The spec claimed otherwise. CI's explicit lists *do* need updating.

The checksum is SHA-1, because that is what upstream publishes in its release stanza. That is weaker than sha256, but the threat here needs a second preimage for a pinned URL, not a collision, so it holds. Noted rather than silently accepted.

## Execution environment (2026-08-29)

This host has **Docker only** — no `bats`, `jq`, `shellcheck` or `shfmt`, and no
`GITHUB_TOKEN`. Verified working before execution started. Use these commands in
place of the host-tool ones written in each task.

**Bats suites** — run through the existing `test` service. The image COPYs and
CRLF-normalises the files at build time, so this works regardless of the
working tree's line endings:

```bash
docker compose run --rm --build test test/schedule.bats
docker compose run --rm --build test test/validation.bats test/schedule.bats
```

**Lint** — no `lint.sh`, which needs host `shfmt`/`shellcheck`. Use the same
images CI uses. These bind-mount the working tree, so run them from
**PowerShell**: under Git Bash, `$PWD` gets path-mangled on Windows.

```powershell
docker run --rm -v "${PWD}:/mnt" -w /mnt koalaman/shellcheck:stable docker-entrypoint.sh run-migration.sh
docker run --rm -v "${PWD}:/mnt" -w /mnt mvdan/shfmt:latest -d docker-entrypoint.sh run-migration.sh
```

**Lint only the files this branch creates.** Every pre-existing shell file fails
`shellcheck` with SC1017 (literal carriage return) and produces a whole-file
`shfmt` diff — that is `TODO.md` item 7, not anything this branch did. Do **not**
run `git add --renormalize .` to fix it: that stages every file in a tree with a
lot of uncommitted work and a planned commit split (`TODO.md` item 6). New files
are LF and lint clean.

Consequence for Task 7: the CI lint lists can be edited but **cannot be verified
locally at full repo scope**. Verify the new files lint clean, confirm the YAML
parses, and say plainly that full-repo parity is blocked on item 7.

**Task 1 is deferred.** It needs `GITHUB_TOKEN` and host `bats`/`jq` for its E2E
test. Tasks 2-8 are all credential-free. **Nothing here should be merged until
Task 1 is done** — the scheduler automates the push-mirror duplication bug.

## File structure

**Create:**

- `docker-entrypoint.sh` — mode switch and scheduled-mode pre-flight. Decides *whether* to schedule; runs nothing itself.
- `run-migration.sh` — one migration pass with log delimiters. Decides *how a run looks*; knows nothing about scheduling.
- `test/schedule.bats` — credential-free tests for both scripts.
- `docs/superpowers/plans/2026-08-28-cron-scheduler.md` — this file.

Splitting the two scripts is what lets the startup pass and the cron tick share one code path. Folding the wrapper into the entrypoint would mean two places that format run output.

**Modify:**

- `github-forgejo-migrate.sh:605-630` — push-mirror duplication fix.
- `test/strategy.bats` — two-run push-mirror assertion.
- `Dockerfile` — `tzdata`, supercronic install, new entrypoint, test-stage `CMD`.
- `docker-compose.yml` — `schedule` service; `CRON_SCHEDULE=` override on `migrate`.
- `.dockerignore` — allowlist the two new scripts. **Already applied** during
  Task 2 execution: the file admits only `github-forgejo-migrate.sh` and
  `test/**`, so without `!docker-entrypoint.sh` and `!run-migration.sh` the new
  scripts never reach the image and every containerised test that shells out to
  them exits 127. It is untracked and belongs to the pending Docker-setup
  commit (`TODO.md` item 6), so it is left uncommitted — **it must be included
  when that commit is made.**
- `.github/workflows/ci.yml` — three explicit lists.
- `.env.example`, `README.md`, `DESIGN.md`, `TODO.md` — docs.

**Test seams.** `docker-entrypoint.sh` and `run-migration.sh` read `MIGRATE_BIN`, `SUPERCRONIC_BIN`, `RUN_MIGRATION_BIN` and `CRONTAB_PATH`, each defaulting to its real in-image path. `test/schedule.bats` points them at stubs. Without these the entrypoint could only be tested by running a real migration against a real Forgejo.

---

## Task 1: Fix push-mirror duplication

**Prerequisite — read before starting.** This task's test is E2E: it needs Docker, `bats`, `jq`, `GITHUB_USER`, `GITHUB_TOKEN`, and a GitHub account with at least one public repo. `TODO.md` item 3 records that the E2E suites have never actually been run, so expect to shake out unrelated breakage on first execution. If you cannot get that environment working, **stop and report it** — do not skip the test and write the fix blind, and do not proceed to Task 2. The fix is the reason scheduling is safe to ship.

**Files:**
- Modify: `github-forgejo-migrate.sh:605-630`
- Test: `test/strategy.bats`

- [ ] **Step 1: Write the failing test**

Append to `test/strategy.bats`:

```bash
@test "mirror push: re-running does not add a second push mirror" {
	forgejo_cleanup_repos
	migrate_env
	export STRATEGY=mirror MIRROR_DIRECTION=push

	# First run creates the repo and its push mirror.
	run bash "$BATS_TEST_DIRNAME/../github-forgejo-migrate.sh"
	[ "$status" -eq 0 ]

	repo_name=$(forgejo_first_repo_name)
	[ -n "$repo_name" ] && [ "$repo_name" != "null" ]

	first_count=$(forgejo_push_mirrors "$repo_name" | jq 'length')
	[ "$first_count" -eq 1 ]

	# Second run takes the "Already exists!" path. Forgejo does not
	# deduplicate push mirrors, so without the guard this becomes 2.
	run bash "$BATS_TEST_DIRNAME/../github-forgejo-migrate.sh"
	[ "$status" -eq 0 ]

	second_count=$(forgejo_push_mirrors "$repo_name" | jq 'length')
	[ "$second_count" -eq 1 ]
}
```

- [ ] **Step 2: Run the test to verify it fails**

```bash
export GITHUB_USER=<your-github-user>
export GITHUB_TOKEN=<a-token-with-repo-scope>
bats test/strategy.bats -f "does not add a second push mirror"
```

Expected: FAIL on the `second_count` assertion, reporting `2` where `1` was expected. If it fails earlier than that, fix the environment before continuing — a failure at `first_count` means the suite is broken, not the bug.

- [ ] **Step 3a: Add the address-normalising helper**

Define it once near the top of `github-forgejo-migrate.sh`, immediately after the `safe_curl()` function — not inside the per-repo loop, which would redefine it on every iteration:

```bash
# Function: normalise a git remote address for comparison. Strips any embedded
# credentials and an optional trailing .git, since Forgejo may hand either form
# back from the push_mirrors API.
# Parameters:
#   $1 - the remote address
# Output: the normalised address on stdout
normalise_remote() {
	echo "$1" | sed -e 's#^\(https\?://\)[^/@]*@#\1#' -e 's#\.git$##'
}
```

- [ ] **Step 3b: Write the fix**

In `github-forgejo-migrate.sh`, replace the block that begins `echo -ne "  ${yellow}Setting up push mirror to GitHub...${reset}"` (inside the `if ! $DRY_RUN; then` branch at roughly line 607) so it queries first. The new code, from the `echo -ne` line down to but not including the closing `else` of `if ! $DRY_RUN`:

```bash
			echo -ne "  ${yellow}Setting up push mirror to GitHub...${reset}"

			# Forgejo does not deduplicate push mirrors: POSTing the same
			# remote twice yields two entries, both pushing the same content
			# to the same place. The "already exists" path above sets
			# success=true, so without this check every re-run adds another
			# one — once per tick under CRON_SCHEDULE.
			existing_mirrors=$(safe_curl -H "Authorization: token $FORGEJO_TOKEN" \
				"$FORGEJO_URL/api/v1/repos/$FORGEJO_USER/$repo_name/push_mirrors") || {
				echo -e " ${red}Could not list existing push mirrors; skipping to avoid a duplicate.${reset}"
				continue
			}

			want_remote=$(normalise_remote "$github_repo_url")
			already_mirrored=false
			# Process substitution, not a pipe: a piped `while` runs in a
			# subshell, so already_mirrored would be lost when the loop ends.
			# `break` exits this inner loop only; the `continue`s below belong
			# to the outer per-repo loop.
			while read -r have_remote; do
				[ -n "$have_remote" ] || continue
				if [ "$(normalise_remote "$have_remote")" = "$want_remote" ]; then
					already_mirrored=true
					break
				fi
			done < <(echo "$existing_mirrors" | jq -r '.[]?.remote_address // empty')

			if [ "$already_mirrored" = true ]; then
				echo -e " ${green}Already configured.${reset}"
				continue
			fi

			push_mirror_payload=$(jq -n \
				--arg remote_address "$github_repo_url" \
				--arg remote_username "$GITHUB_USER" \
				--arg remote_password "$GITHUB_TOKEN" \
				--arg interval "$PUSH_MIRROR_INTERVAL" \
				--argjson sync_on_commit "$PUSH_MIRROR_SYNC_ON_COMMIT" \
				'{remote_address: $remote_address, remote_username: $remote_username, remote_password: $remote_password, interval: $interval, sync_on_commit: $sync_on_commit}')

			push_mirror_response=$(safe_curl -H "Content-Type: application/json" -H "Authorization: token $FORGEJO_TOKEN" -d "$push_mirror_payload" "$FORGEJO_URL/api/v1/repos/$FORGEJO_USER/$repo_name/push_mirrors") || {
				echo -e " ${red}Push mirror request failed.${reset}"
				continue
			}
			push_mirror_error=$(echo "$push_mirror_response" | jq -r '.message // empty')
			if [ -n "$push_mirror_error" ]; then
				echo -e " ${red}Error: $push_mirror_error${reset}"
			else
				echo -e " ${green}Done!${reset}"
			fi
```

Note the failure mode chosen: if listing fails, `continue` rather than POSTing anyway. A missed push mirror is repaired by the next run; a duplicate is not.

- [ ] **Step 4: Run the test to verify it passes**

```bash
bats test/strategy.bats -f "does not add a second push mirror"
```

Expected: PASS.

- [ ] **Step 5: Run the whole strategy suite for regressions**

```bash
bats test/strategy.bats
```

Expected: all tests PASS, including the existing `mirror push: clones repo and sets up push mirror to GitHub`.

- [ ] **Step 6: Lint**

```bash
./lint.sh ./github-forgejo-migrate.sh
```

Expected: `✓ All checks passed!`

- [ ] **Step 7: Commit**

```bash
git add github-forgejo-migrate.sh test/strategy.bats
git commit -m "fix: do not add a duplicate push mirror on re-run

Forgejo does not deduplicate push mirrors, and the 'already exists'
path sets success=true, so every re-run added another config pushing
the same content to the same place. List them first and skip when the
remote is already present.

Closes TODO item 1."
```

---

## Task 2: `run-migration.sh` — the per-run wrapper

**Files:**
- Create: `run-migration.sh`
- Create: `test/schedule.bats`

- [ ] **Step 1: Write the failing test**

Create `test/schedule.bats`:

```bash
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
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats test/schedule.bats
```

Expected: all four FAIL, reporting that `run-migration.sh` does not exist.

- [ ] **Step 3: Write the implementation**

Create `run-migration.sh`:

```bash
#!/bin/bash
# One migration pass, bracketed for log legibility. Both the startup pass and
# every scheduled tick call this, so their output is identical.
#
# MIGRATE_BIN exists so test/schedule.bats can point at a stub; in the image
# it resolves to the installed migration script.

# No `set -u`: every variable here is already read through a ${VAR:-default}
# guard, and `set -u` makes bash 3.2 error on "${#array[@]}" for an empty
# array — which would break these tests on a stock macOS /bin/bash.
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
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
bats test/schedule.bats
```

Expected: 4 tests, all PASS.

- [ ] **Step 5: Lint**

```bash
./lint.sh ./run-migration.sh
```

Expected: `✓ All checks passed!`

- [ ] **Step 6: Commit**

```bash
git add run-migration.sh test/schedule.bats
git commit -m "feature: add run-migration.sh, a logged single migration pass

Shared by the startup pass and every scheduled tick so their output is
identical. Forces TERM=dumb to keep escape sequences out of container
logs, and passes the exit code through for supercronic to report."
```

---

## Task 3: `docker-entrypoint.sh` — one-shot mode

Scheduled mode is Task 4. This task only proves the entrypoint is transparent when `CRON_SCHEDULE` is unset, which is what protects every existing user.

**Files:**
- Create: `docker-entrypoint.sh`
- Modify: `test/schedule.bats`

- [ ] **Step 1: Write the failing test**

Append to `test/schedule.bats`:

```bash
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
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats test/schedule.bats
```

Expected: the four new tests FAIL with `docker-entrypoint.sh` not found; the four from Task 2 still PASS.

- [ ] **Step 3: Write the implementation**

Create `docker-entrypoint.sh`:

```bash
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
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
bats test/schedule.bats
```

Expected: 8 tests, all PASS.

- [ ] **Step 5: Lint**

```bash
./lint.sh ./docker-entrypoint.sh
```

Expected: `✓ All checks passed!`

- [ ] **Step 6: Commit**

```bash
git add docker-entrypoint.sh test/schedule.bats
git commit -m "feature: add container entrypoint with a one-shot passthrough

Switches on CRON_SCHEDULE. Unset means exec the migration script
unchanged, so the existing one-shot path is unaffected. Scheduled mode
follows."
```

---

## Task 4: `docker-entrypoint.sh` — scheduled mode

**Files:**
- Modify: `docker-entrypoint.sh`
- Modify: `test/schedule.bats`

- [ ] **Step 1: Write the failing test**

Append to `test/schedule.bats`:

```bash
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

@test "entrypoint: reports the schedule it is running on" {
	export CRON_SCHEDULE="0 3 * * *"
	run bash "$ENTRYPOINT"
	[[ "$output" == *"0 3 * * *"* ]]
	[[ "$output" == *"UTC"* ]]
}
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats test/schedule.bats
```

Expected: the ten new tests FAIL — the entrypoint currently falls off its end and exits 0 with no output when `CRON_SCHEDULE` is set. The eight from Tasks 2 and 3 still PASS.

- [ ] **Step 3: Write the implementation**

Append to `docker-entrypoint.sh`, below the one-shot block:

```bash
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

if ! cron_error=$("$SUPERCRONIC_BIN" -test "$CRONTAB_PATH" 2>&1); then
	log "ERROR: CRON_SCHEDULE is not a valid cron expression: $CRON_SCHEDULE"
	log "$cron_error"
	log "Expected 5 fields (minute hour day-of-month month day-of-week), or one"
	log "of @yearly @annually @monthly @weekly @daily @hourly."
	exit 1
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
	exit 1
fi

# 3. FORCE_SYNC on a timer means unattended deletion. A legitimate choice, and
#    not blocked — but not one to make by forgetting about it either.
if [[ "${FORCE_SYNC:-No}" =~ ^[Yy] ]]; then
	log "WARNING: FORCE_SYNC is enabled. Every scheduled run will DELETE Forgejo"
	log "WARNING: repositories whose GitHub source no longer exists."
fi

log "schedule: $CRON_SCHEDULE (timezone: ${TZ:-UTC})"

# 4. Run once now. A bad token should surface at `docker compose up`, not at
#    3am. Failure is logged and does not stop the handoff — a GitHub outage
#    during startup must not cost you the scheduler.
log "running an initial pass before starting the scheduler"
if ! "$RUN_MIGRATION_BIN"; then
	log "initial pass exited non-zero; starting the scheduler anyway"
fi

# 5. exec so supercronic becomes PID 1 and receives signals directly, which is
#    what makes `docker compose stop` exit promptly instead of waiting out the
#    kill timeout.
log "starting supercronic"
exec "$SUPERCRONIC_BIN" -split-logs "$CRONTAB_PATH"
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
bats test/schedule.bats
```

Expected: 18 tests, all PASS.

- [ ] **Step 5: Lint**

```bash
./lint.sh ./docker-entrypoint.sh
```

Expected: `✓ All checks passed!`

- [ ] **Step 6: Commit**

```bash
git add docker-entrypoint.sh test/schedule.bats
git commit -m "feature: schedule migration runs with CRON_SCHEDULE

Setting CRON_SCHEDULE turns the container into a scheduler: validate the
expression and the config, run one pass, then exec supercronic. Config is
checked up front because scheduled mode has nobody to answer or_default's
prompts, and an EOF read would otherwise run with blank values."
```

---

## Task 5: Dockerfile

**Files:**
- Modify: `Dockerfile`

- [ ] **Step 1: Add `tzdata` to the base stage**

In the `FROM alpine:3.22 AS base` stage, add `tzdata` to the `apk add` list and document it alongside the existing per-package comments:

```dockerfile
# bash            — the script uses bash-isms ([[ ]], read -s, <<<)
# curl, jq        — hard prerequisites the script checks for on startup
# git             — optional, for the MAX_REMOTE_REFS pre-flight ref count
# ncurses         — provides tput plus the terminfo database used for coloured output
# tzdata          — lets TZ name an IANA zone, so CRON_SCHEDULE can mean local time
# ca-certificates — HTTPS against api.github.com and your Forgejo instance
RUN apk add --no-cache \
	bash \
	ca-certificates \
	curl \
	git \
	jq \
	ncurses \
	tzdata
```

- [ ] **Step 2: Update the test stage's CMD**

Change the `CMD` line in the `test` stage so the new suite runs under `docker compose run --rm --build test`:

```dockerfile
ENTRYPOINT ["bats"]
CMD ["test/validation.bats", "test/schedule.bats"]
```

- [ ] **Step 3: Install supercronic in the runtime stage**

Insert this into the `runtime` stage, after the `LABEL` block and before the `COPY github-forgejo-migrate.sh` line:

```dockerfile
# supercronic — cron built for containers. Chosen over busybox crond, which is
# already present, because crond does not pass the container environment to its
# jobs: bridging that would mean writing GITHUB_TOKEN and FORGEJO_TOKEN to a
# file for the job to source, and this image otherwise writes nothing.
# See DESIGN.md.
#
# Pinned by version and checksum. Upstream publishes sha1, not sha256; that is
# weaker, but subverting a pinned URL + pinned digest needs a second preimage
# rather than a collision.
ARG TARGETARCH=amd64
ARG SUPERCRONIC_VERSION=v0.2.49
RUN set -eux; \
	case "$TARGETARCH" in \
	amd64) SUPERCRONIC_FILE=supercronic-linux-amd64; SUPERCRONIC_SHA1=e63c11a9726b775a6a11801e81af4f3fb926aa68 ;; \
	arm64) SUPERCRONIC_FILE=supercronic-linux-arm64; SUPERCRONIC_SHA1=0b6c5bb743e0b0dafed1132198c81807927ac413 ;; \
	arm) SUPERCRONIC_FILE=supercronic-linux-arm; SUPERCRONIC_SHA1=c98e10fc30de1147bfef8d7f2722f43c0db04fe5 ;; \
	386) SUPERCRONIC_FILE=supercronic-linux-386; SUPERCRONIC_SHA1=e8e25a4672a3caf3cebee10ef418cad085926595 ;; \
	*) echo "no pinned supercronic checksum for TARGETARCH=$TARGETARCH" >&2; exit 1 ;; \
	esac; \
	curl -fsSLO "https://github.com/aptible/supercronic/releases/download/${SUPERCRONIC_VERSION}/${SUPERCRONIC_FILE}"; \
	echo "${SUPERCRONIC_SHA1}  ${SUPERCRONIC_FILE}" | sha1sum -c -; \
	chmod 0755 "$SUPERCRONIC_FILE"; \
	mv "$SUPERCRONIC_FILE" /usr/local/bin/supercronic
```

- [ ] **Step 4: Install the two new scripts and change the entrypoint**

Replace the existing `COPY github-forgejo-migrate.sh ...` / `RUN sed ...` block and the final `ENTRYPOINT` line with:

```dockerfile
# Copied via a normalisation step on purpose: a Windows checkout with
# core.autocrlf=true produces CRLF endings, and a CRLF shebang makes exec fail
# with a bare "no such file or directory". .gitattributes prevents that for
# fresh clones; this keeps `docker build` working on an existing checkout too.
COPY github-forgejo-migrate.sh /tmp/github-forgejo-migrate.sh
COPY docker-entrypoint.sh /tmp/docker-entrypoint.sh
COPY run-migration.sh /tmp/run-migration.sh
RUN sed 's/\r$//' /tmp/github-forgejo-migrate.sh >/usr/local/bin/github-forgejo-migrate \
	&& sed 's/\r$//' /tmp/docker-entrypoint.sh >/usr/local/bin/docker-entrypoint \
	&& sed 's/\r$//' /tmp/run-migration.sh >/usr/local/bin/run-migration \
	&& chmod 0755 /usr/local/bin/github-forgejo-migrate \
		/usr/local/bin/docker-entrypoint \
		/usr/local/bin/run-migration \
	&& rm /tmp/github-forgejo-migrate.sh /tmp/docker-entrypoint.sh /tmp/run-migration.sh

# The script itself still writes nothing. Scheduled mode writes one crontab to
# /tmp, which UID 10001 can do without any extra grant.
RUN adduser -D -H -u 10001 migrate
# Numeric so the identity resolves even where /etc/passwd isn't consulted.
USER 10001

ENTRYPOINT ["/usr/local/bin/docker-entrypoint"]
```

- [ ] **Step 5: Build and verify one-shot mode is unchanged**

```bash
docker build -t github2forgejo:sched .
docker run --rm -e STRATEGY=bogus -e GITHUB_USER=x -e FORGEJO_URL=http://x \
	-e FORGEJO_USER=x -e FORGEJO_TOKEN=x github2forgejo:sched; echo "exit=$?"
```

Expected: the script's own invalid-`STRATEGY` rejection, `exit=1`. This is the existing CI smoke test — it proves the new entrypoint is transparent and that no shebang got mangled.

- [ ] **Step 6: Verify supercronic installed and validates a schedule**

```bash
docker run --rm --entrypoint /usr/local/bin/supercronic github2forgejo:sched -version
```

Expected: reports `v0.2.49`.

- [ ] **Step 7: Verify scheduled mode rejects a bad expression**

```bash
docker run --rm -e CRON_SCHEDULE=nonsense -e GITHUB_USER=x \
	-e FORGEJO_URL=http://x -e FORGEJO_USER=x -e FORGEJO_TOKEN=x \
	github2forgejo:sched; echo "exit=$?"
```

Expected: `ERROR: CRON_SCHEDULE is not a valid cron expression: nonsense`, `exit=1`.

- [ ] **Step 8: Verify the containerised test suite runs both files**

```bash
docker compose run --rm --build test
```

Expected: `validation.bats` and `schedule.bats` both run; all tests PASS.

- [ ] **Step 9: Commit**

```bash
git add Dockerfile
git commit -m "feature: install supercronic and the scheduler entrypoint

Adds tzdata so TZ can name an IANA zone, pins supercronic v0.2.49 by
checksum per architecture, and swaps ENTRYPOINT to docker-entrypoint,
which stays transparent when CRON_SCHEDULE is unset."
```

---

## Task 6: Compose

**Files:**
- Modify: `docker-compose.yml`

- [ ] **Step 1: Pin `CRON_SCHEDULE` empty on the `migrate` service**

Add to the existing `migrate` service, after its `env_file` block:

```yaml
    # Both services read the same .env, so without this an operator who sets
    # CRON_SCHEDULE for `schedule` would also turn `docker compose run --rm
    # migrate` into a container that never exits. One-shot stays one-shot.
    environment:
      - CRON_SCHEDULE=
```

- [ ] **Step 2: Add the `schedule` service**

Insert after the `migrate` service and before `test`:

```yaml
  # Long-running scheduler: re-runs the migration on CRON_SCHEDULE from .env,
  # picking up repos created or deleted on GitHub since the last pass.
  #
  #   docker compose up -d schedule
  #   docker compose logs -f schedule
  #
  # Does nothing but exit if CRON_SCHEDULE is blank — that is one-shot mode,
  # which is what the `migrate` service is for.
  schedule:
    build: .
    image: github2forgejo:local
    restart: unless-stopped
    # No stdin_open/tty: nothing can answer a prompt here, which is why the
    # entrypoint refuses to start on incomplete configuration.
    env_file:
      - path: .env
        required: false
```

- [ ] **Step 3: Verify compose parses and the override applies**

```bash
docker compose config --services
CRON_SCHEDULE="@daily" docker compose config migrate | grep -A2 environment
```

Expected: services list includes `schedule`; the `migrate` service shows `CRON_SCHEDULE: ""` despite the value in the environment.

- [ ] **Step 4: Verify a real scheduled container starts and stops cleanly**

```bash
docker compose up -d forgejo
# Wait for the healthcheck to report healthy before continuing.
docker compose ps forgejo
```

Then, with valid credentials in `.env` plus `CRON_SCHEDULE="* * * * *"`:

```bash
docker compose up -d schedule
sleep 90
docker compose logs schedule | tail -40
time docker compose stop schedule
docker compose down -v
```

Expected: an initial pass at startup, a second pass at the next minute boundary, both bracketed by `===== migration run started/finished =====`. `docker compose stop` returns in about a second — if it takes ~10s, `exec` is not reaching supercronic and PID 1 is swallowing the signal.

- [ ] **Step 5: Commit**

```bash
git add docker-compose.yml
git commit -m "feature: add a schedule service for cron-driven runs

Pins CRON_SCHEDULE empty on migrate so the shared .env cannot turn the
one-shot service into a long-running one."
```

---

## Task 7: CI

**Files:**
- Modify: `.github/workflows/ci.yml`

- [ ] **Step 1: Add the new scripts to the shellcheck step**

```yaml
      - name: shellcheck
        run: |
          shellcheck \
            github-forgejo-migrate.sh \
            docker-entrypoint.sh \
            run-migration.sh \
            lint.sh \
            setup_and_test.sh \
            test/helpers/forgejo.bash
```

- [ ] **Step 2: Add them to the shfmt step**

```yaml
      - name: shfmt
        run: |
          docker run --rm -v "$PWD:/mnt" -w /mnt mvdan/shfmt:latest \
            -d github-forgejo-migrate.sh docker-entrypoint.sh run-migration.sh \
            lint.sh setup_and_test.sh test/helpers/forgejo.bash
```

- [ ] **Step 3: Add the new suite to the validation job**

```yaml
      # No credentials and no Docker needed: these cover input validation,
      # defaults, the settings summary, and the scheduler entrypoint.
      - name: bats validation + schedule suites
        run: bats test/validation.bats test/schedule.bats
```

- [ ] **Step 4: Verify the workflow still parses**

```bash
docker run --rm -v "$PWD:/mnt" -w /mnt mikefarah/yq:latest '.jobs | keys' .github/workflows/ci.yml
```

Expected: `- lint`, `- validation`, `- docker`.

- [ ] **Step 5: Reproduce the CI steps locally**

```bash
shellcheck github-forgejo-migrate.sh docker-entrypoint.sh run-migration.sh \
	lint.sh setup_and_test.sh test/helpers/forgejo.bash
docker run --rm -v "$PWD:/mnt" -w /mnt mvdan/shfmt:latest \
	-d github-forgejo-migrate.sh docker-entrypoint.sh run-migration.sh \
	lint.sh setup_and_test.sh test/helpers/forgejo.bash
bats test/validation.bats test/schedule.bats
```

Expected: shellcheck silent, shfmt produces no diff, all bats tests PASS.

Note: `lint.sh` needs no change — it takes the script as `$1` (`SCRIPT="${1:-./github-forgejo-migrate.sh}"`) rather than holding a list.

- [ ] **Step 6: Commit**

```bash
git add .github/workflows/ci.yml
git commit -m "chore: lint and test the scheduler scripts in CI"
```

---

## Task 8: Documentation

**Files:**
- Modify: `.env.example`, `README.md`, `DESIGN.md`, `TODO.md`

- [ ] **Step 1: Add the schedule block to `.env.example`**

Insert after the `# --- Strategy ---` section:

```
# --- Schedule ---
# Blank means a single run, then exit — the default, and what
# `docker compose run --rm migrate` is for.
#
# Set a 5-field cron expression to run `docker compose up -d schedule` as a
# long-running container that re-scans GitHub on that schedule, picking up
# repos created or deleted since the last pass. Existing mirrors keep syncing
# their contents on Forgejo's own interval either way.
#
# Five fields: minute hour day-of-month month day-of-week. The shorthands
# @yearly @annually @monthly @weekly @daily @hourly also work. Note there is
# no "@every 6h" — use "0 */6 * * *".
#
#   0 3 * * *     every day at 03:00
#   0 */6 * * *   every six hours
#   @daily        midnight
CRON_SCHEDULE=
# Timezone for CRON_SCHEDULE, as an IANA name. Defaults to UTC, which is the
# usual reason a container schedule fires at an unexpected hour.
#   TZ=America/Toronto
TZ=
```

- [ ] **Step 2: Add the variables to the README table**

Add two rows to the environment-variable table, matching the existing column layout:

```
| `CRON_SCHEDULE` | Cron expression for scheduled runs. Blank = run once and exit. | *(blank)* |
| `TZ` | IANA timezone for `CRON_SCHEDULE`, e.g. `America/Toronto`. | `UTC` |
```

- [ ] **Step 3: Add a README section**

Add after the Docker usage section:

````markdown
### Running on a schedule

The `migrate` service runs once and exits. To keep Forgejo in step with GitHub
as repositories are created and deleted, set a cron expression and run the
`schedule` service instead:

```bash
# in .env
CRON_SCHEDULE=0 3 * * *
TZ=America/Toronto
```

```bash
docker compose up -d schedule
docker compose logs -f schedule
```

The container runs one pass immediately — so a bad token surfaces now rather
than at 03:00 — then follows the schedule. Each run is bracketed in the log:

```
===== migration run started 2026-08-28T07:00:00Z =====
...
===== migration run finished 2026-08-28T07:01:34Z (exit 0, 94s) =====
```

A failed run is logged and the schedule continues; a transient GitHub outage
does not take the scheduler down. Read that exit code narrowly: the migration
script has no `set -e` and its per-repo loop runs in a subshell, so the code
covers validation and the initial GitHub fetch, **not** individual repositories.
Per-repo failures appear as text in the run's output above the closing line.

Two things the scheduler will not do for you:

- **Sync contents.** Forgejo already does that on its own mirror interval. The
  schedule exists to discover *new and deleted* repositories.
- **Notice a stale token.** A rotated GitHub PAT leaves existing mirrors holding
  the old one, and they fail quietly. See the key-rotation notes in `TODO.md`.

Scheduled mode cannot prompt, so it refuses to start unless `GITHUB_USER`,
`FORGEJO_URL`, `FORGEJO_USER` and `FORGEJO_TOKEN` are all set (plus
`GITHUB_TOKEN` when `MIRROR_DIRECTION=push`). Combining it with
`FORCE_SYNC=Yes` means unattended deletion of Forgejo repositories on a timer;
that is allowed, and logged as a warning at every startup.
````

- [ ] **Step 4: Add the design rationale to `DESIGN.md`**

Append a section, matching the file's existing "decision, then the rejected alternative" style:

````markdown
## The scheduler

### supercronic, not busybox `crond`

`crond` is already in the Alpine base and would have cost no new dependency. It
was rejected on one point: cron jobs under `crond` do not inherit the container
environment, and this tool's entire configuration surface is environment
variables fed by Compose's `env_file`. Bridging that means the entrypoint
writing `export -p` output — `GITHUB_TOKEN` and `FORGEJO_TOKEN` included — to a
file the job sources. That puts secrets on the container filesystem and
contradicts the property stated at the bottom of the `Dockerfile`: the script
holds no state and writes nothing. Paying for a convenience feature with a
security regression is the wrong trade.

supercronic inherits the parent environment, logs to stdout/stderr rather than
syslog, and runs unprivileged, so `USER 10001` survives. Its cost is a
downloaded binary; that is pinned by version and per-architecture checksum, the
same discipline `alpine:3.22` gets.

Note that supercronic parses with `gorhill/cronexpr`, **not** `robfig/cron`.
`@every 6h` does not exist here — the descriptors are `@yearly`, `@annually`,
`@monthly`, `@weekly`, `@daily`, `@hourly`, plus standard 5-field expressions.

### No lockfile

An earlier draft guarded overlapping runs with `flock`. It was dropped once
upstream confirmed supercronic already waits for a job to finish before
scheduling it again — overlap is opt-in via `-overlapping`, which is not passed.

### The entrypoint switches on a variable, not a flag

`CRON_SCHEDULE` being non-empty *is* the mode switch, and the one-shot `exec` is
the first thing `docker-entrypoint.sh` does — before any logging or validation,
so nothing can make the default path behave differently from the old image.

The catch this creates is on the Compose side: both `migrate` and `schedule`
read the same `.env`, so `migrate` pins `CRON_SCHEDULE=` empty in an
`environment:` block. Without it, setting a schedule would turn
`docker compose run --rm migrate` into a container that never exits.

### Config is validated up front in scheduled mode only

`or_default()` prompts for anything unset. Under a scheduler there is no TTY, so
that `read` hits EOF and returns *empty* rather than failing — the migration
would run with blank values instead of stopping. Hence the pre-flight check.

It is deliberately scoped to scheduled mode. Applying it to one-shot runs would
break the interactive prompting the script has always had.
````

- [ ] **Step 5: Remove the fixed bug from `TODO.md`**

Delete the whole `### 1. Push mirrors duplicate on every re-run` section. Renumber the remaining items (`2`–`9` become `1`–`8`) and update the two cross-references that name item numbers:

- In the key-rotation section: "Note the interaction with bug 1" — that interaction is gone now that duplicates are prevented, so replace that sentence with: *"Re-running the script no longer adds a duplicate push mirror, but it also will not replace a stale one: delete it first, then re-run."*
- In the Housekeeping "Commit the work" item, add `docker-entrypoint.sh`, `run-migration.sh` and `test/schedule.bats` to the suggested commit split.

- [ ] **Step 6: Verify no stale references remain**

```bash
grep -rn "@every\|flock\|bug 1\|item 1" README.md DESIGN.md TODO.md .env.example docs/
```

Expected: no hits in `README.md` or `.env.example`; `DESIGN.md` mentions `@every` and `flock` only in the "does not exist / was dropped" sentences; `docs/superpowers/` hits are the spec and this plan, which are historical records and stay as they are.

- [ ] **Step 7: Commit**

```bash
git add .env.example README.md DESIGN.md TODO.md
git commit -m "docs: document CRON_SCHEDULE and the scheduler design

Records why supercronic over busybox crond, why the entrypoint switches
on a variable, and why scheduled mode validates config up front. Drops
TODO item 1, fixed in this branch."
```

---

## Task 9: Final verification

**Files:** none — this task only runs things.

- [ ] **Step 1: Full credential-free suite on the host**

```bash
bats test/validation.bats test/schedule.bats
```

Expected: all PASS.

- [ ] **Step 2: Full containerised suite**

```bash
docker compose run --rm --build test
```

Expected: all PASS.

- [ ] **Step 3: Lint everything CI lints**

```bash
shellcheck github-forgejo-migrate.sh docker-entrypoint.sh run-migration.sh \
	lint.sh setup_and_test.sh test/helpers/forgejo.bash
docker run --rm -v "$PWD:/mnt" -w /mnt mvdan/shfmt:latest \
	-d github-forgejo-migrate.sh docker-entrypoint.sh run-migration.sh \
	lint.sh setup_and_test.sh test/helpers/forgejo.bash
```

Expected: silent, and no diff.

- [ ] **Step 4: E2E suites against a throwaway Forgejo**

```bash
export GITHUB_USER=<your-github-user>
export GITHUB_TOKEN=<a-token-with-repo-scope>
bats test/strategy.bats test/visibility.bats test/options.bats
```

Expected: all PASS, including the new two-run push-mirror test.

- [ ] **Step 5: Confirm the one-shot path is untouched**

```bash
docker compose run --rm migrate
```

Expected: prompts for anything `.env` leaves blank, runs once, exits — exactly as before this branch.

- [ ] **Step 6: Report**

State plainly which of steps 1–5 ran and passed, and which did not run and why. `TODO.md` item 3 records that the E2E suites have never been executed; if step 4 could not run, say so rather than reporting the branch as verified.
