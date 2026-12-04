> [!IMPORTANT]
> **Mirror mode requires Forgejo v15.0.0+.** A [bug](https://codeberg.org/forgejo/forgejo/issues/9629)
> where authentication credentials were not properly saved when creating mirrors has been
> [fixed](https://codeberg.org/forgejo/forgejo/pulls/11909) in Forgejo v15.0.0 LTS.
> Please update to v15+ to use the `mirror` strategy reliably.

> This script is inspired by and based on
> [RGBCube's original version](https://github.com/RGBCube/GitHub2Forgejo),
> rewritten in Bash.

# GitHub ➡️ Forgejo Migration Script in Bash

This is a Bash script for migrating repositories from a GitHub user or
organization account to a specified Forgejo instance. By default, it migrates
**all repositories**, but you can filter them by using a fine-grained GitHub
token with specific repository access. It supports **mirroring** or one-time
**cloning** and includes a cleanup feature for removing repositories on Forgejo
that no longer exist on GitHub.

## Features

- Migrates all (or selected) repositories for a GitHub user or organization.
- **User or Org Detection**: Automatically detects if the account is a User or
  Organization.
- Supports selecting **public**, **private**, or **both** repository visibilities.
- **Mirror mode**: repositories stay in sync with GitHub.
- **Clone mode**: one-time copy without ongoing sync.
- **Archive Transfer**: Optionally transfers the archived status so archived
  repos remain read-only on Forgejo.
- **Skip Forks**: Option to ignore forked repositories during migration.
- **Visibility Filter**: Migrate only private, only public, or all repositories.
- **Dry Run Mode**: Preview what would happen without making changes.
- Optional cleanup of outdated mirrors on Forgejo.
- Fully terminal-interactive or configurable via environment variables.

## Requirements

- `bash`
- `curl`
- `jq`
- `docker` (optional — an alternative to the three above, see
  [Docker](#2-docker); also used by the development environment)
- `direnv` (optional, for automated configuration)
- `bats` (optional, for running the test suites)

## Usage

### 1. Manual Approach

You can run the script directly:

```bash
./github-forgejo-migrate.sh
```

You will be prompted for required values unless you provide them via environment
variables:

| Variable                 | Description                                                                       |
| ------------------------ | --------------------------------------------------------------------------------  |
| `GITHUB_USER`            | GitHub username or organization name                                              |
| `GITHUB_IS_ORG`          | (Optional) Force account type (`Yes`/`No`). Auto-detected if omitted.             |
| `GITHUB_TOKEN`           | GitHub access token. **Required for private repos or Organizations.**             |
| `FORGEJO_URL`            | Full URL to your Forgejo instance (e.g., `https://forgejo.example.com`)           |
| `FORGEJO_USER`           | Forgejo username or organization to own the migrated repos                        |
| `FORGEJO_TOKEN`          | Forgejo personal access token                                                     |
| `STRATEGY`               | Either `mirror` (default) or `clone`                                              |
| `MIRROR_DIRECTION`       | When `mirror`: `pull` (GitHub→Forgejo, default) or `push` (Forgejo→GitHub)        |
| `PUSH_MIRROR_INTERVAL`   | Push mirror sync interval, e.g. `8h`, `1h` (default: `8h`). Push mirrors only    |
| `PUSH_MIRROR_SYNC_ON_COMMIT` | Sync push mirror on every commit (default: `Yes`). Push mirrors only          |
| `FORCE_SYNC`             | Set to `Yes` to delete pull mirrors whose GitHub source no longer exists (managed repos only, see below) |
| `MIGRATE_ARCHIVE_STATUS` | Set to `Yes` (default) to transfer the archived status of repositories            |
| `MIGRATE_FORKS`          | Set to `No` to skip fork repositories during migration (default: `Yes`)           |
| `VISIBILITY`             | Filter by visibility: `private`, `public`, or `both` (default: `both`)            |
| `SORT`                   | Sort repos by: `created`, `updated`, `pushed`, or `full_name` (default: `pushed`) |
| `SORT_DIRECTION`         | Sort direction: `asc` or `desc` (default: `desc`)                                 |
| `DRY_RUN`                | Set to `Yes` to preview actions without executing (dry run mode, default: `No`)   |
| `REPAIR_MIRRORS`         | Set to `Yes` to repair broken mirrors with the current `GITHUB_TOKEN` (default: `No`). See below |
| `MIGRATE_ITEMS`          | Optional extras, comma-separated: `issues`, `pull_requests`, `releases`, `wiki`, `lfs`, `labels`, `milestones`. Pull mirrors only carry `wiki` and `lfs` |
| `NOTIFY_URL`             | Optional. Gets a plain-text POST when a pass exits non-zero (works with ntfy). Never prompted for |
| `MAX_REMOTE_REFS`        | Skip repos advertising more refs than this (default: `10000`, `0` disables)       |
| `CRON_SCHEDULE`          | Cron expression for scheduled runs. Blank (default) = run once and exit           |
| `TZ`                     | IANA timezone for `CRON_SCHEDULE`, e.g. `America/Toronto` (default: `UTC`)        |

### 2. Docker

Run the script without installing `bash`, `curl` or `jq` locally. The image is
~27 MB, holds no state and runs as an unprivileged user — it only talks to the
GitHub and Forgejo HTTP APIs.

Use the published image (amd64 and arm64): `:latest` is the newest release,
`:edge` follows `main`:

```bash
docker pull ghcr.io/dpinse/github2forgejo:latest
docker tag ghcr.io/dpinse/github2forgejo:latest github2forgejo
```

Or build it yourself:

```bash
docker build -t github2forgejo .
```

Interactively (`-it` lets the script prompt for anything you don't pass):

```bash
docker run --rm -it \
  -e GITHUB_USER=youruser \
  -e FORGEJO_URL=https://forgejo.example.com \
  -e FORGEJO_USER=youruser \
  github2forgejo
```

Unattended (CI, cron): set every variable you care about, and keep stdin closed
so the optional-token prompt can't block. Omit `-it` — or redirect from
`/dev/null` — and every unset variable falls back to its documented default.

```bash
docker run --rm \
  -e GITHUB_USER=youruser \
  -e GITHUB_TOKEN=ghp_xxx \
  -e FORGEJO_URL=https://forgejo.example.com \
  -e FORGEJO_USER=youruser \
  -e FORGEJO_TOKEN=xxx \
  -e STRATEGY=mirror \
  -e MIRROR_DIRECTION=pull \
  github2forgejo </dev/null
```

Every variable in the table above works as `-e NAME=value`. To keep tokens out
of your shell history, put them in a `.env` file instead
(`cp .env.example .env`) and pass `--env-file .env`.

> [!TIP]
> Colour output relies on `tput`, so the image sets `TERM=xterm`. Pass
> `-e TERM=dumb` if you want plain, escape-code-free logs.

#### Architectures

The image builds for `linux/amd64` and `linux/arm64` (and `linux/arm`,
`linux/386`). A plain `docker build .` picks up your own architecture, so
Apple Silicon and ARM servers need no extra flags.

To build a foreign architecture, or a multi-arch manifest:

```bash
# one architecture, loadable into your local daemon
docker buildx build --platform linux/arm64 --target runtime -t github2forgejo:arm64 --load .

# both at once -- a manifest list, so --load does not apply (it takes one platform)
docker buildx build --platform linux/amd64,linux/arm64 --target runtime -t github2forgejo:multi .
```

Each architecture gets its own pinned `supercronic` checksum. A build for one
that has no entry fails with `no pinned supercronic checksum for TARGETARCH=...`
rather than producing an image that dies at runtime with `exec format error`.
To add an architecture, take its sha1 from the
[supercronic release notes](https://github.com/aptible/supercronic/releases)
and add a `case` arm in the `Dockerfile`.

#### Running on a schedule

The `migrate` service runs once and exits. Forgejo keeps mirrored repos'
*contents* up to date on its own interval, but nothing notices repositories you
create or delete on GitHub after that run. To keep the *set* of repos in step,
set a cron expression and use the `schedule` service:

```bash
# in .env
CRON_SCHEDULE=0 3 * * *
TZ=America/Toronto
```

```bash
docker compose up -d schedule
docker compose logs -f schedule
```

It runs one pass immediately -- so a bad token surfaces now, not at 03:00 --
then follows the schedule. Each run is bracketed in the log:

```
===== migration run started 2026-08-30T07:00:00Z =====
...
===== migration run finished 2026-08-30T07:01:34Z (exit 0, 94s) =====
```

A failed run is logged and the schedule continues, so a transient GitHub outage
does not take the scheduler down. The exit code covers the whole pass: it is
non-zero if any repository failed, and the errors appear above the closing line.

Scheduled mode cannot prompt, so it refuses to start unless `GITHUB_USER`,
`FORGEJO_URL`, `FORGEJO_USER` and `FORGEJO_TOKEN` are all set (plus
`GITHUB_TOKEN` when `MIRROR_DIRECTION=push`). It also stops at startup on a
cron expression that does not parse, rather than running and never firing.

> [!WARNING]
> `FORCE_SYNC=Yes` together with `CRON_SCHEDULE` means unattended deletion of
> Forgejo repositories on a timer. It is allowed, and logged as a warning at
> every startup. Confirm a run with `DRY_RUN=Yes` first.

The scheduler does **not** force content syncs; Forgejo's own mirror interval
handles that. It does catch mirrors that have stopped syncing, for example
after a GitHub token was revoked: see the health check under
[What It Does](#what-it-does).

### 3. Automated Development & Testing Environment

If you want to test the script without setting up a real Forgejo instance, you
can use the provided Docker environment.

#### Throwaway Forgejo instance (Docker Compose)

`docker-compose.yml` pairs the migration image with a disposable Forgejo v15
instance. Configuration comes from a `.env` file:

```bash
cp .env.example .env
```

Bring the instance up and mint a token:

```bash
docker compose up -d --wait forgejo

docker compose exec -u git forgejo forgejo admin user create \
  --admin --username testuser --password 'TestPassw0rd!' \
  --email test@example.com --must-change-password=false

docker compose exec -u git forgejo forgejo admin user generate-access-token \
  -u testuser --scopes write:repository,write:user --raw
```

Put your `GITHUB_USER` in `.env`, along with `FORGEJO_USER=testuser` and the
token printed above as `FORGEJO_TOKEN`. `FORGEJO_URL` already points at
`http://forgejo:3000`, the container's address on the compose network. Then:

```bash
docker compose run --rm migrate
```

The web UI is on <http://localhost:3000>. `docker compose down -v` removes the
instance and its data.

> [!NOTE]
> `docker compose run` attaches stdin, so a fully scripted run should add `-T`
> and `</dev/null`; otherwise the script waits at any prompt whose variable
> you left blank in `.env`.

#### Offline Tests (no Docker, no credentials)

```bash
bats test/validation.bats test/schedule.bats test/stubbed.bats
```

Input validation and the scheduler entrypoint, plus `stubbed.bats`, which runs
whole migration passes against stub `curl` and `git` binaries: tokens never in
argv, timeouts, exit codes, prune scoping, health check, repair, renames,
notifications and `MIGRATE_ITEMS`.

No `bats` or `jq` on your machine? Run the same suite in a container instead:

```bash
docker compose run --rm --build test
```

`--build` matters — the suites are baked into the image rather than
bind-mounted, so line endings are normalised once at build time. The E2E suites
below can't run this way: their helper drives `docker` and reaches Forgejo on a
published host port, so run those from the host.

#### E2E Tests (requires Docker + GitHub credentials)

The E2E tests migrate repos from your GitHub account into a throwaway Forgejo
container. They assume your test account has a mix of repo types:

- At least one **public** and one **private** repo
- At least one **forked** repo
- At least one **archived** repo

> [!WARNING]
> Use a **read-only** GitHub token (Contents and Metadata: read). The push-mirror
> tests point Forgejo push mirrors at your real GitHub repos, and the health and
> repair tests rely on GitHub refusing those pushes. With write access, Forgejo
> would really push, using `git push --mirror`.

```bash
GITHUB_USER=youruser GITHUB_TOKEN=ghp_xxx bats test/
```

Or run individual suites:

```bash
bats test/strategy.bats     # clone, mirror pull/push, health check, repair
bats test/visibility.bats   # public, private, both
bats test/options.bats      # dry-run, forks, archive, sort, force-sync, items
```

Each file spins up its own Forgejo container and tears it down after.

#### Full suite

```bash
./setup_and_test.sh                                # validation only
GITHUB_USER=you GITHUB_TOKEN=ghp_xxx ./setup_and_test.sh  # everything
```

### Generate `GITHUB_TOKEN`

You can use either a **Fine-grained token** (recommended) or a **Classic
token**.

> [!IMPORTANT]
> **For Organizations**: To migrate private repositories belonging to an
> organization, your token must have sufficient permissions. For Fine-grained
> tokens, ensure the **Resource owner** is set to the specific organization if
> your personal token doesn't grant access.

#### Fine-grained Token (Recommended)

1. Go to `Settings` -> `Developer settings` -> `Personal access tokens` ->
   `Fine-grained tokens`.
2. Click `Generate new token`.
3. Set **Resource owner** to your account.
4. Set **Repository access** to `All repositories` (or select specific ones).
5. Set **Permissions**:
   - `Contents`: Read-only
   - `Metadata`: Read-only
6. Click `Generate token`.

#### Classic Token

1. Go to `Settings` -> `Developer settings` -> `Personal access tokens` ->
   `Tokens (classic)`.
2. Click `Generate new token (classic)`.
3. Select scope: `repo`.
4. Click `Generate token`.

### Generate `FORGEJO_TOKEN`

1. Navigate to Forgejo
2. Click your profile at the top right
3. Click `Settings`
4. Click `Applications` on the left
5. Generate a token. Expand the permissions and set:
   - `repository`: **Read and Write**
   - `user`: **Read and Write**. Listing your repos (`/api/v1/user/repos`)
     needs Read; without it the health check, repair, renames and prune all
     fail with `token does not have at least one of required scope(s): [read:user]`.
     Deleting a repo needs Write; without it repair and prune fail with
     `... required scope(s): [write:user]`.
   - `organization`: **Read** too, if `FORGEJO_USER` is an organization.
6. Either enter when prompted or save to FORGEJO_TOKEN w/
   `export FORGEJO_TOKEN=<Your token here>`

## What It Does

1. **Account Auto-Detection**: Checks if the specified GitHub account is a User
   or an Organization (can be overridden via `GITHUB_IS_ORG`).
2. **Repository Discovery**: Fetches all repositories (or specific ones if using
   a restricted token) belonging to the target account.
3. **Renames**: A repo renamed on GitHub is renamed on Forgejo too, instead of
   arriving as a new repo beside the old one. GitHub still answers the old
   name with a redirect, so nothing needs storing. Only renames within the
   account are followed; a repo transferred to another owner counts as gone.
4. **Migration**: Migrates each repository to Forgejo using the selected
   strategy (`mirror` or `clone`), with its GitHub description, plus anything
   listed in `MIGRATE_ITEMS`. Forgejo drops everything but `wiki` and `lfs` on
   a pull mirror (a mirror only re-syncs git data), so the script says so.
   Repos GitHub has disabled (e.g. DMCA takedowns) cannot be cloned and are
   skipped with a note, not failed.
5. **Archive Status (Optional)**: If enabled, ensures repositories archived on
   GitHub are also archived (read-only) on Forgejo after migration.
   - **Note**: This currently only applies to the `clone` strategy. Forgejo
     mirrors cannot be manually archived via the API.
6. **Health check**: Reports every **broken mirror** at the end of the pass.
   - A pull mirror is broken when its default branch is behind GitHub's even
     though GitHub's last push is older than two sync intervals. Forgejo records
     no error for a failed pull sync, so content is the only reliable signal;
     a repo pushed more recently than that is not judged yet.
   - A push mirror is broken when Forgejo recorded a `last_error` for it.
   - A revoked or rotated GitHub token is the usual cause: Forgejo keeps the
     token it was given when the mirror was created.
7. **Repair (Optional, `REPAIR_MIRRORS`)**: Fixes broken mirrors with the
   current `GITHUB_TOKEN`, so after revoking or rotating a token you update
   `.env` and let the next pass repair everything.
   - Forgejo has no API to change a pull mirror's stored token, so a pull
     mirror is **re-migrated**: into `<name>.repair` first, then the broken one
     is deleted and the new copy renamed into place. Anything that exists only
     on Forgejo (local issues, stars, webhooks) is lost; see
     `docs/adr/0001-repair-pull-mirrors-by-re-migration.md`.
   - A push mirror is deleted and re-added. Push mirrors to anywhere other
     than the repo's own GitHub counterpart are reported but never touched.
   - Nothing is repaired unless the current token can read the repo on GitHub.
   - If the final rename ever fails, the repaired copy is left at
     `<name>.repair` and the error says so; prune never deletes it.
8. **Prune (Optional, `FORCE_SYNC`)**: Deletes pull mirrors whose GitHub source
   no longer exists. Only **managed repos** are considered: owned by
   `FORGEJO_USER` and migrated from `github.com/GITHUB_USER/`. Mirrors of other
   sources, and repos of other owners the token can see, are never touched. An
   empty GitHub listing skips pruning entirely.
9. **Exit code**: non-zero if anything in the pass failed or any mirror is
   still broken.
10. **Notification (Optional, `NOTIFY_URL`)**: On any non-zero exit, including
    an early stop such as GitHub rejecting the token, `NOTIFY_URL` gets a
    plain-text POST naming the broken mirrors. Nothing is sent for a clean
    pass or a dry run. The body is raw text, which ntfy accepts directly;
    Gotify, Slack and Discord need a relay that wraps it in their JSON. The URL
    is never logged and never appears in a process's arguments, since it often
    holds a secret topic or token.

## FAQ

### ❓ I revoked or rotated my GitHub token and some mirrors stopped syncing

Forgejo keeps the token each mirror was created with, so revoking it breaks
private pull mirrors and all push mirrors, silently. Re-running the script with
a new token does not touch existing repos. To fix it:

1. Put the new token in `GITHUB_TOKEN`.
2. Run once with `DRY_RUN=Yes REPAIR_MIRRORS=Yes` to see what would be repaired.
3. Run with `REPAIR_MIRRORS=Yes`.

A pull mirror only shows up as broken once GitHub has a commit Forgejo is
missing, after two sync intervals. Read "Repair" under
[What It Does](#what-it-does) for what re-migrating a pull mirror discards.

### ❓ What is the difference between mirroring and cloning?

- **Mirror pull** (`MIRROR_DIRECTION=pull`): Forgejo periodically fetches updates from GitHub. The GitHub repo is the source of truth.
- **Mirror push** (`MIRROR_DIRECTION=push`): Forgejo pushes local changes back to GitHub. The Forgejo repo is the source of truth.
- **Cloning** (`STRATEGY=clone`): One-time copy. No ongoing sync.

### ❓ Can I migrate specific repositories?

Yes! While the script defaults to migrating all accessible repositories, you can
limit the scope by using a **GitHub Fine-grained Personal Access Token**. When
creating the token, select **"Only select repositories"** instead of "All
repositories". The script will then only see and migrate the repositories you
explicitly selected.

### ❓ What about the sort order?

The sort order returned by the GitHub API is preserved through the entire
migration pipeline — repos are migrated in the exact order requested. Note that
`full_name` uses case-sensitive ASCII ordering (e.g. `Z` sorts before `a`),
which is a GitHub API limitation.

### ❓ A repository failed with "Clone timed out"

That limit is Forgejo's, not this script's: `[git.timeout] MIGRATE` defaults to
600 seconds. Raise it in your instance's `app.ini`:

```ini
[git.timeout]
MIGRATE = 1800
```

For a containerised instance, set the equivalent environment variable —
`FORGEJO__git_0X2E_timeout__MIGRATE=1800`. The `_0X2E_` escape is how a dotted
ini section is spelled in an env var; a literal dot is silently ignored. The
bundled `docker-compose.yml` already sets this.

A raised timeout won't rescue every repo. Forgejo migrates using a mirror-style
fetch, which negotiates **every** ref the remote advertises — including
`refs/pull/*`. A heavily forked repo can advertise tens of thousands of them,
and the fetch may not finish at any reasonable timeout even though a plain
`git clone` of the same repo takes a second. `octocat/Spoon-Knife` is the
canonical example: 61,939 refs guarding 132 KB of objects.

`MAX_REMOTE_REFS` (default `10000`) is the guard. Before migrating, the script
counts the remote's refs with `git ls-remote` and skips anything above the
limit, turning a stall of many minutes into a one-second skip:

```
Skipping Spoon-Knife: advertises 61939 refs, over MAX_REMOTE_REFS=10000.
```

Set `MAX_REMOTE_REFS=0` to disable the check and attempt every repo. The check
needs `git`; without it the check disables itself and migration proceeds
unguarded.

## License

```
GPL-3.0

Copyright (C) 2024-present

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program. If not, see <https://www.gnu.org/licenses/>.
```
