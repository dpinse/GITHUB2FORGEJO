# TODO

The roadmap agreed on 2026-12-03. Vocabulary is defined in `GLOSSARY.md`, and decisions are recorded in `docs/adr/`.

**Workflow:** one branch per item, worked in order. Each branch merges to `main` before the next one starts.

**Order of every migration pass:** discover → renames → create missing →
health check → repair → prune (`FORCE_SYNC`) → report/notify. Renames run
before pruning; otherwise `FORCE_SYNC` deletes a renamed repo's mirror and then
creates it again from scratch.

**`DRY_RUN=Yes`** runs the health check and rename detection and reports what
it would change. It makes no changes and sends no notification.

## 1. ~~Merge `feature/cron-scheduler`~~ (done 2026-12-03)

## 2. ~~Get the E2E suites green~~ (done 2026-12-03)

12/12 passing against Forgejo 15 on Fedora aarch64; four test bugs fixed on the
way. Still open: watch CI go green on a runner, including `multiarch`, which
needs QEMU. That happens on the first push.

## 3. Push mirrors duplicate on every re-run

`github-forgejo-migrate.sh` gates the push-mirror block on `success = true`,
and the `already exists` branch sets that too, so every re-run POSTs another
push mirror, and Forgejo does not deduplicate them. The fix: `GET /repos/{o}/{r}/push_mirrors` first and skip if the remote address is already present. Test in `strategy.bats` that the count stays at 1 across two runs. Full write-up: Task 1 of `docs/superpowers/plans/2026-08-28-cron-scheduler.md`.

## 4. Per-call curl timeouts, and keep tokens out of `ps`

`safe_curl` passes `Authorization:` headers, and the migrate payload's
`auth_token`, on curl's command line. Any local user can read them with `ps`;
this was observed during the E2E run on 2026-12-03. Feed both through stdin
(`-H @-`, `-d @-`) or a curl `--config` read from stdin instead.


`--connect-timeout 30` covers a stalled connection, but not a server that
accepts the connection and then goes silent. A global `--max-time` would
kill legitimate migrations: `POST /repos/migrate` stays idle while Forgejo
clones server-side, for up to the 1800s `MIGRATE` timeout. So give GitHub API
reads short timeouts at each call site, and give the migrate request none. `safe_curl` already passes its extra arguments through to curl.

## 5. Exit code reflects the whole pass

The per-repo loop runs in a pipeline subshell, so per-repo failures never reach
the exit status. A pass must exit non-zero if any repo failed or any broken
mirror remains after repair.

## 6. Health report

The report lists every broken mirror at the end of each pass.

- **Pull mirror:** broken when the latest commit on the default branch differs
  between GitHub and Forgejo, **and** GitHub's `pushed_at` is older than 2× the
  mirror's sync interval. Forgejo's `mirror_updated` can't be used, because it moves forward even when a sync fails. Forgejo also exposes no error field for pull mirrors.
- **Push mirror:** broken when `last_error` on `GET .../push_mirrors` is non-empty.
- Clones are not checked.

## 7. Repair (`REPAIR_MIRRORS=Yes`)

See ADR 0001. Repair only when the current `GITHUB_TOKEN` can read the repo on
GitHub; otherwise report that the token is the problem.

- **Pull mirror:** migrate to `<name>.repair` with the current token. Only if that succeeds, delete the broken mirror and rename the new copy into place.
- **Push mirror:** `DELETE .../push_mirrors/{name}`, then POST it again with the current token.

Tag `v1.0.0` once this ships.

## 8. Follow GitHub renames

For a Forgejo mirror whose name no longer exists on GitHub, request its
`original_url` from the GitHub API. GitHub redirects a renamed repo to its new name, so the tool can rename the Forgejo repo in place with `PATCH /repos/{o}/{r}`. Nothing is stored. Git fetches through the old URL keep working because GitHub redirects them as well.

## 9. Notifications

`NOTIFY_URL` gets a plain-text POST when a pass exits non-zero or finds broken
mirrors, and nothing on a clean pass. This works with ntfy and Gotify; Discord and Slack need a small adapter.

## 10. Migrate more than git data

`MIGRATE_ITEMS`, a comma-separated list that defaults to empty: `issues`, `pull_requests`, `releases`, `wiki`,
`lfs`, `labels`, `milestones`. Items Forgejo can't carry on a mirror are skipped with
a warning (check against the Forgejo source which ones those are). Always copy the GitHub `description`.

## 11. Publish the image

`ghcr.io/dpinse/github2forgejo`, built for amd64 and arm64. Publish `edge` on every push to `main`. On `vX.Y.Z` tags, publish `X.Y.Z` and `latest`.
