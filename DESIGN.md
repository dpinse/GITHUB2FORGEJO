# Design notes

Why the Docker setup, test helper and guard are shaped the way they are.
Decisions worth knowing before changing them, each with the alternative that was
rejected.

## Container images

### `runtime` is the last stage

`Dockerfile` defines `base` → `test` → `runtime`. Docker builds the *last* stage
by default, so ordering it this way keeps `docker build .` producing the
migration image exactly as before; the test runner is opt-in via `--target
test`. Reordering the stages silently changes what a bare `docker build`
produces.

### Alpine, and why each package

`bash` (the script uses `[[ ]]`, `read -s`, `<<<`), `curl` and `jq` (checked by
`command_exists` at startup), `ca-certificates` (HTTPS to both APIs), `ncurses`
(`tput` plus the terminfo database), `git` (the `MAX_REMOTE_REFS` check).
`TERM=xterm` is set because `tput` fails without a valid terminfo entry —
verified that Alpine's `ncurses` provides the `xterm` entry.

Package versions are deliberately unpinned despite hadolint `DL3018`: the base
image is pinned to `alpine:3.22`, and pinning apk versions breaks builds when
Alpine drops old packages.

### CRLF normalisation at build time

Both stages `sed 's/\r$//'` the shell files after copying. `.gitattributes`
already forces LF, which fixes fresh clones — but a Windows checkout with
`core.autocrlf=true` still has CRLF on disk, and a CRLF shebang makes `exec`
fail with a bare `no such file or directory`. This was a real failure, not a
hypothetical: the first build produced exactly that error. Belt and braces, so
`docker build` works on an existing checkout.

### Non-root, numeric UID

`USER 10001` rather than `USER migrate`, per hadolint `DL3066`: the numeric form
resolves where `/etc/passwd` isn't consulted. The script holds no state and
writes nothing, so there's nothing to own.

## Compose

### `env_file` with `required: false`

Configuration lives in `.env` rather than an `environment:` passthrough list.
`required: false` means `docker compose up -d forgejo` still works before anyone
has copied `.env.example`. Blank entries arrive as empty strings, which the
script already treats as unset — so its own defaults and prompts still apply.
(Needs Compose v2.24+; on older versions drop `required` and create `.env`
first.)

### No `depends_on` between `migrate` and `forgejo`

`migrate` is just as useful pointed at a real instance, and `depends_on` would
force a throwaway Forgejo to start every time. `FORGEJO_URL` defaults to
`http://forgejo:3000` in `.env.example` for the local case; override it for a
real one and the `forgejo` service never starts.

### `MIGRATE=1800` on the test instance

`FORGEJO__git_0X2E_timeout__MIGRATE=1800` raises Forgejo's 600s clone timeout.
**`_0X2E_` is how a dotted ini section is spelled in an environment variable** —
this was determined empirically: the intuitive `FORGEJO__git.timeout__MIGRATE`
is *silently ignored*, producing no `[git.timeout]` section at all.

Note the trade-off: a higher timeout means a pathological repo stalls *longer*
before failing. That is what motivated the client-side guard below.

## The `MAX_REMOTE_REFS` guard

### The problem

Forgejo migrates with a mirror-style fetch, which negotiates every ref the
remote advertises — including `refs/pull/*`. Measured on `octocat/Spoon-Knife`:

| | Result |
| --- | --- |
| `git clone --bare` | 1 second, 16 objects, 132 KB |
| `git ls-remote` | **61,940 refs** |
| `git clone --mirror` | did not finish (killed at 200s) |

So a 132 KB repo stalls the migration until the server's `MIGRATE` timeout
expires. The content is trivial; the ref count is not.

### Why a ref count, not a timeout

A client-side `curl --max-time` was rejected: it cannot distinguish a
pathological repo from a legitimately large one, and aborting mid-POST leaves a
half-created empty repo behind — observed repeatedly during testing. Ref count
is the discriminator that actually separates the two cases: a big-but-normal
repo has many objects and few refs.

### Fails open, and `git` stays optional

`git` is deliberately **not** added to `command_exists`, which would hard-fail
existing users who don't have it. If `git` is missing the check disables itself
with a notice; if `ls-remote` fails, the count is empty and the repo migrates
anyway. A broken pre-check must never block a legitimate migration.

`GIT_TERMINAL_PROMPT=0` and an empty credential helper stop git from blocking on
an interactive password prompt — otherwise the guard against hangs could itself
hang. The token is injected into the ls-remote URL when available, so private
repos are countable and rate limits are avoided.

Cost: roughly one second per repo. `MAX_REMOTE_REFS=0` disables it.

## Test helper

### One container per `.bats` file, on a random port

Named after the file, published on `127.0.0.1::3000` (ephemeral). Suites can't
collide with each other or with the compose instance on 3000. `forgejo_stop`
derives the container name rather than reading shared state, so teardown works
from its own shell. `ROOT_URL` is left at its default because the host port
isn't known until after the container starts — harmless, as the tests are
API-only.

### `forgejo_create_repo` creates a *mirror*

Its only caller is the force-sync test in `options.bats`, and `FORCE_SYNC` only
considers repos where `.mirror == true`. A plain repo would be invisible to the
very code path under test, so the helper seeds a pull mirror of a tiny upstream.
Non-obvious enough to be worth the comment in the source.

### State file for credential recovery

`forgejo_start` exports `FORGEJO_URL`/`USER`/`TOKEN` and also writes them under
`BATS_FILE_TMPDIR`. `forgejo_load_env` restores them when a shell didn't inherit
the exports. Bats does propagate `setup_file` exports, so this is redundancy
rather than necessity — cheap, and it makes the helper usable outside bats.

## CI

Three jobs so a failure names its own cause: `lint` (shellcheck + `shfmt -d`),
`validation` (the credential-free suite), `docker` (build, plus a **hermetic**
smoke test asserting an invalid `STRATEGY` is rejected — no network, and exactly
the check that would have caught the CRLF shebang breakage). The last job also
runs the containerised suite, proving the compose `test` service works.

`shfmt` runs via its Docker image rather than a Go install; `shellcheck` is
preinstalled on `ubuntu-latest`.

## Measured: what actually migrates

Migrating `octocat/Hello-World` both ways and comparing with GitHub:

| | GitHub | Forgejo (both `mirror` and `clone`) |
| --- | --- | --- |
| branches / commits | 3 / 3 | 3 / 3 |
| description | "My first repository on GitHub!" | *(empty)* |
| issues | 6,782 open | 0 |
| labels / milestones / releases | — | 0 |

Git data only. The payload at `github-forgejo-migrate.sh:548` sends just
`clone_addr`, `mirror`, `private`, `repo_owner`, `repo_name`, `auth_token`;
Forgejo's `issues`, `pull_requests`, `labels`, `milestones`, `releases`, `wiki`
and `lfs` options all default to false when omitted. Archived status is the one
exception, applied by a follow-up PATCH and only for `clone` — Forgejo won't let
a pull mirror be archived.

Caveat: the fixture had no tags, so tag transfer is unobserved, though tags ride
the same ref fetch as branches.

**Update 2026-12-03:** the description is now always sent, and
`MIGRATE_ITEMS` opts into the rest. Two facts from Forgejo v15's
`routers/api/v1/repo/migrate.go` shape it: for a mirror Forgejo forces
`issues`, `milestones`, `labels`, `comments`, `pull_requests` and `releases` to
false, so only `wiki` and `lfs` can ride along; and anything fetched through
GitHub's API needs `service: "github"`, which the payload now sets whenever an
item is requested. Verified end to end: a clone with issues brings them across.

## Multi-architecture images

### One pinned checksum per architecture

supercronic ships a separate binary per architecture, each with its own sha1,
so the install step switches on BuildKit's `TARGETARCH` and carries a pinned
checksum for `amd64`, `arm64`, `arm` and `386`. Verified by building both
`linux/amd64` and `linux/arm64` and running each: `sha1sum -c` passes and the
resulting binary reports `v0.2.49` under emulation.

The rejected alternative was resolving the architecture at *runtime* inside the
image, which would mean either shipping all four binaries or fetching one on
container start. Both give up the property that matters here: what lands in the
image is fixed and verified at build time, not chosen on a machine you do not
control.

### `ARG TARGETARCH` has no default

Deliberately, and this is the subtle part. With `ARG TARGETARCH=amd64`, a
builder that does not populate the variable silently produces an image of one
architecture containing an amd64 supercronic. That fails at *runtime*, on
someone else's machine, with `exec format error` — long after the build looked
green. With no default the empty value falls through to the `*)` case and stops
the build immediately, naming the architecture it has no checksum for.

The cost is that a build with BuildKit disabled (`DOCKER_BUILDKIT=0`) fails
rather than assuming amd64. That is the intended trade: a loud failure beats a
broken image.

### CI builds both architectures

The `multiarch` job exists because the arch split is the one part of the
Dockerfile a plain `docker build` on an amd64 runner cannot exercise. A wrong
arm64 checksum would otherwise stay invisible until someone on Apple Silicon or
an ARM server tried to build. It builds without pushing, and separately asserts
that an unknown architecture fails.

## The scheduler

### supercronic, not busybox `crond`

`crond` is already in the Alpine base and would have cost no new dependency. It
was rejected on one point: cron jobs under `crond` do not inherit the container
environment, and this tool's entire configuration surface is environment
variables fed by Compose's `env_file`. Bridging that means the entrypoint
writing `export -p` output -- `GITHUB_TOKEN` and `FORGEJO_TOKEN` included -- to
a file the job sources. That puts secrets on the container filesystem and
contradicts the property stated at the bottom of the `Dockerfile`: the script
holds no state and writes nothing. Paying for a convenience feature with a
security regression is the wrong trade.

supercronic inherits the parent environment, logs to stdout/stderr rather than
syslog, and runs unprivileged, so `USER 10001` survives. Verified: the only
thing written to disk in scheduled mode is `/tmp/crontab`, which contains the
schedule and the runner path and no credential.

Note that supercronic parses with `gorhill/cronexpr`, **not** `robfig/cron`.
`@every 6h` does not exist here -- the descriptors are `@yearly`, `@annually`,
`@monthly`, `@weekly`, `@daily`, `@hourly`, plus standard 5-field expressions.

### No lockfile

An earlier draft guarded overlapping runs with `flock`. Dropped once upstream
confirmed supercronic already waits for a job to finish before scheduling it
again; overlap is opt-in via `-overlapping`, which is not passed.

### The entrypoint switches on a variable, not a flag

`CRON_SCHEDULE` being non-empty *is* the mode switch, and the one-shot `exec` is
the first thing `docker-entrypoint.sh` does -- before any logging or validation,
so nothing can make the default path behave differently from the old image.
`exec` also matters for its own sake: it keeps the migration script at PID 1,
exactly as when it was the ENTRYPOINT, so signals still reach it.

The catch this creates is on the Compose side. Both `migrate` and `schedule`
read the same `.env`, so `migrate` pins `CRON_SCHEDULE=` empty in an
`environment:` block. Without it, setting a schedule would quietly turn
`docker compose run --rm migrate` into a container that never exits.

### Config is validated up front, in scheduled mode only

`or_default()` prompts for anything unset. Under a scheduler there is no TTY, so
that `read` hits EOF and returns *empty* rather than failing -- the migration
would run with blank values instead of stopping. Hence the pre-flight check.

It is deliberately scoped to scheduled mode. Applying it to one-shot runs would
break the interactive prompting the script has always had.

### Broken images fail differently from bad luck

Three failure modes were deliberately separated after review, because each one
otherwise impersonated something else:

- A missing `supercronic` used to surface as "not a valid cron expression",
  sending you to check a schedule that was fine. It is now distinguished by
  exit 126/127 and named.
- A missing `run-migration` used to be absorbed by the outage-tolerant startup
  path and read as transient. It is not: the crontab names the same path, so
  every later tick would fail identically and silently. It now fails fast.
- `log()` writes to stderr, matching `github-forgejo-migrate.sh`, so the reason
  a container died reaches whatever is reading the error stream.

The startup pass stays non-fatal for *genuine* transient failures -- a GitHub
outage at container start must not cost you the scheduler.
