# TODO

Ordered by value. Context for each item is in `HANDOVER.md` and `DESIGN.md`.

## Bugs

### 1. Push mirrors duplicate on every re-run

**Now urgent.** `CRON_SCHEDULE` turns this from a footgun you hit on an
occasional manual re-run into one duplicate push mirror per repo per tick.
`@daily` with `MIRROR_DIRECTION=push` accumulates thirty stale configs a
month, all pushing the same content to the same place. Do not schedule a
push-mirror setup until this is fixed. The fix, its test and its rationale
are written up as Task 1 of
`docs/superpowers/plans/2026-08-28-cron-scheduler.md`; it was deferred only
because its test is E2E and needs a `GITHUB_TOKEN` plus host `bats`/`jq`.

`github-forgejo-migrate.sh:606` gates the push-mirror block on `success = true`,
and the `already exists` branch sets `success=true`. So re-running with
`STRATEGY=mirror MIRROR_DIRECTION=push` POSTs another push mirror for a repo
that already has one. Forgejo does not deduplicate — confirmed directly by
adding the same `remote_address` twice and getting two entries back. Each run
leaves another config pushing the same content to the same place.

Fix options:
- `GET /repos/{o}/{r}/push_mirrors` first and skip when the remote is present.
- Track whether the migration *created* the repo rather than found it, and only
  add the push mirror in the created case. Loses the ability to repair a
  half-configured repo.

The first is more robust. Worth a test in `strategy.bats` asserting the count
stays at 1 across two runs.

### 2. Renamed GitHub repos orphan their Forgejo counterpart

Matching is by name, so a rename arrives as a new repo while the old one stays.
`FORCE_SYNC=Yes` cleans it up, but that is also the flag that deletes broadly.
Matching on GitHub repo id would be exact, but nothing currently stores it.

## Verification gaps

### 3. Run the E2E suites for real

Never executed — no `bats`/`jq` on the dev host. Needs `winget install
jqlang.jq && npm install -g bats`, a GitHub token, and a test account with one
each of: public, private, forked, archived repo. Pick fixtures with
`git ls-remote <url> | wc -l` in mind — a heavily forked repo hangs the suite
rather than failing it.

### 4. Watch CI go green once

Reproduced locally, never run on a runner. First push will confirm the `npm
install -g bats` step and the `docker compose run --rm --build test` step behave
on `ubuntu-latest`.

Two newer jobs to watch as well: the `multiarch` job needs QEMU on the runner
to build `linux/arm64`, and the `validation` job now also runs
`test/schedule.bats`. Note `validation.bats` reaches `api.github.com` despite
being labelled credential-free, and `safe_curl` sets no `--max-time`, so a
network stall hangs the job rather than failing it -- seen locally.

## Operations

### 5. Bound mid-transfer stalls in `safe_curl`

`--connect-timeout 30` now stops a stalled *connection* hanging a run, which is
what was hanging `test/validation.bats`. A server that accepts the connection
and then goes silent still hangs forever, which under `CRON_SCHEDULE` means an
unattended run wedged indefinitely.

The obvious fix does not work here. `--max-time` and `--speed-limit`/
`--speed-time` both abort a connection that is open but idle -- and that is
exactly what a legitimate migration looks like: `POST /api/v1/repos/migrate`
blocks with no bytes flowing while Forgejo clones server-side, for up to the
`[git.timeout] MIGRATE` ceiling this repo sets to 1800s. Either flag would kill
every large migration.

So it needs to be per-call, not global: short timeouts on the GitHub API reads,
none on the migrate POST. `safe_curl` already forwards `"$@"` to curl, so the
call sites can pass their own flags without changing the helper.

### 6. Write a key-rotation runbook

Rotation should be rare, but it has to work when it happens — and today nothing
in the repo tells you what to do, so it would be rediscovered under pressure.

**What breaks.** Forgejo stores the credential *when the mirror is created*, so
a rotated or revoked GitHub PAT leaves every existing mirror holding a stale
one. Re-running the script does not repair it: existing repos take the
`Already exists!` path and are skipped without the credential being touched.

| Mirror | Effect of rotating the PAT |
| --- | --- |
| Pull, public repo | **Unaffected** — the fetch needs no auth |
| Pull, private repo | Sync starts failing; the repo silently goes stale |
| Push (any) | Pushes start failing |

**Detection.** Failures are quiet — the repo just stops updating. Forgejo
records the reason per mirror (`last_error`, visible in the repo's mirror
settings and on the push-mirror API), so a check across mirrored repos is the
reliable way to notice.

**Where the credential lives** (verified against Forgejo 15):

- *Push mirrors* — created with `remote_password`; the API exposes
  `GET`/`POST`/`DELETE` on `push_mirrors`, but **no `PATCH`**.
- *Pull mirrors* — stored in the `mirror` table as
  **`encrypted_remote_address`**, a BLOB encrypted with the instance
  `SECRET_KEY`. It is *not* in the bare repo's git config: that remote URL is
  only `https://oauth2@github.com/owner/repo`, with no password, and Forgejo
  rebuilds the real fetch URL at sync time. So `git remote set-url` does **not**
  work, and the DB value can't be hand-edited without Forgejo's own crypto.

**Manual procedure:**

- *Push mirrors* — `DELETE /repos/{owner}/{repo}/push_mirrors/{remote_name}`,
  then POST a new one. Note the interaction with bug 1: re-running the script
  *does* add a working push mirror with the new token, but leaves the stale
  failing one behind, so the delete is still required.
- *Pull mirrors* — the repo's Settings → Mirror Settings form is the only
  in-place path. Otherwise delete the repo and re-migrate. (The storage above is
  verified; that the UI form rewrites that column is inferred, not tested.)

**Possible tooling.** A `REFRESH_CREDENTIALS=Yes` mode is worth building, but it
can only be honest if scoped:

- Push mirrors: fully automatic — list, delete stale, re-create.
- Private pull mirrors: **cannot** be refreshed through the API at all. Either
  skip with a warning, or delete-and-re-migrate behind an explicit opt-in, since
  that destroys any Forgejo-side state (local issues, stars, topics,
  description).

The API surface makes this a permanent constraint rather than a gap to code
around; only public pull mirrors escape it, since they need no credential.

**Reduce how often it bites.** A fine-grained token with a long expiry, or
accepting that rotation means re-creating private mirrors. If tokens are rotated
on a schedule, this needs the tooling rather than the manual procedure.

## Possible improvements

### 7. Migrate more than git data

Only branches/tags/commits cross over today. Forgejo's migrate API also accepts
`issues`, `pull_requests`, `labels`, `milestones`, `releases`, `wiki` and `lfs`,
all defaulting to false because the payload omits them. Exposing them as env
vars would be a small change; note they only apply to `clone`, since pull
mirrors re-sync git data only. `description` is also currently dropped.

### 8. Publish the image

If others should `docker run` without building, add a release job pushing to
`ghcr.io/dpinse/github2forgejo`. The Dockerfile already carries OCI labels.
