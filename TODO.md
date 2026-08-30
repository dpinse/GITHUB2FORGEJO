# TODO

Ordered by value. Context for each item is in `HANDOVER.md` and `DESIGN.md`.

## Bugs

### 1. Push mirrors duplicate on every re-run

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

## Operations

### 5. Write a key-rotation runbook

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

## Housekeeping

### 6. Commit the work

Everything is uncommitted. Suggested split, following the repo's existing
`feature:`/`chore:` prefixes:
- Docker setup — `Dockerfile`, `.dockerignore`, `docker-compose.yml`,
  `.env.example`, `.gitattributes`, `.gitignore`, README
- `test/helpers/forgejo.bash`
- `MAX_REMOTE_REFS` guard + `lint.sh` newline
- CI workflow
- These three docs

### 7. Normalise the working tree's line endings

```bash
git add --renormalize . && git checkout-index -f -a
```

Until then `lint.sh` and `shellcheck` can't pass locally. See `HANDOVER.md`.

## Possible improvements

### 8. Migrate more than git data

Only branches/tags/commits cross over today. Forgejo's migrate API also accepts
`issues`, `pull_requests`, `labels`, `milestones`, `releases`, `wiki` and `lfs`,
all defaulting to false because the payload omits them. Exposing them as env
vars would be a small change; note they only apply to `clone`, since pull
mirrors re-sync git data only. `description` is also currently dropped.

### 9. Publish the image

If others should `docker run` without building, add a release job pushing to
`ghcr.io/dpinse/github2forgejo`. The Dockerfile already carries OCI labels.
