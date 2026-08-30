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
