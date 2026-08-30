# Handover — Docker packaging, test helper, CI

**Date:** 2026-07-31
**Branch:** `main` (all work uncommitted)

## What changed

| File | Status | What it is |
| --- | --- | --- |
| `Dockerfile` | new | Multi-stage. `base` → `test` → `runtime`. **`runtime` is last on purpose** so a plain `docker build .` still yields the migration image. |
| `.dockerignore` | new | Ignore-all; allows the script plus `test/**` (the test stage needs the suites). |
| `docker-compose.yml` | new | Three services: `migrate`, `test`, `forgejo` (throwaway v15 instance). |
| `.env.example` | new | Every variable from the README table, with defaults that work out of the box. |
| `.gitattributes` | new | Forces LF on `*.sh`, `*.bash`, `*.bats`, `Dockerfile`, `docker-compose.yml`, `.env.example`. |
| `.github/workflows/ci.yml` | new | Three jobs: lint, validation suite, image build + smoke test. |
| `test/helpers/forgejo.bash` | new | The missing helper the three E2E suites `source`. Ten functions. |
| `github-forgejo-migrate.sh` | modified | Adds the `MAX_REMOTE_REFS` pre-flight guard. |
| `lint.sh` | modified | Added a trailing newline — it would have failed the new `shfmt` CI job. |
| `.gitignore` | modified | Allow rules for everything above. The file ignores `*` by default, so **any new file needs an explicit `!` rule or git won't see it.** |
| `README.md` | modified | Docker section, compose section, `MAX_REMOTE_REFS`, two FAQ entries, `bats` in requirements. |

## Verified

Run against a real Forgejo 15 container unless noted.

- Runtime image builds (26.6 MB), runs as uid 10001, `tput` colours render, prerequisites detected.
- **Full migration through compose**: 5 repos cloned with real content, forks skipped, `mirror=false` matching `STRATEGY=clone`.
- **Validation suite: 30/30** inside the test image (`docker compose run --rm --build test`).
- **Test helper: 25/25** — every function, including credential recovery in a shell that inherited no exports.
- `shellcheck` clean and `shfmt -d` no diff on all four shell files (checked against LF-normalised copies — see gotchas).
- **Ref guard**: skips `Spoon-Knife` (61,939 refs); `MAX_REMOTE_REFS=0` disables; non-numeric exits 1; with `git` removed it disables itself and migration proceeds.
- CI smoke test reproduced locally (exit 1 + expected message); `ci.yml` parses; compose config valid.
- **What migrates**: git data only — see `DESIGN.md` for the measured comparison.

## NOT verified

Be honest about these when picking the work up.

- **The three E2E `.bats` files have never been executed.** This machine has no `bats` and no `jq`. The helper's ten functions were verified directly instead. The suites should work, but first run may surface fixture problems.
- **CI has never run on a runner.** Locally reproduced, not observed green.
- **Push-mirror duplication** (see `TODO.md`) is inferred from the code path plus separately-observed Forgejo behaviour, not reproduced end to end.
- **Tag transfer** — the fixture repo had no tags. Branches and commits confirmed.
- Running the script natively on this Windows host, given the CRLF state below.

## Environment gotchas

1. **Line endings: resolved, but stay alert.** `core.autocrlf=true` is still set, so a *new* file you create outside the `.gitattributes` rules can arrive as CRLF. The tracked shell files were normalised to LF once they were committed, and `shellcheck`/`shfmt` now pass locally at full repo scope. `.gitattributes` pins `*.sh`, `*.bash`, `*.bats`, `Dockerfile`, `docker-compose.yml` and `.env.example` to LF, so fresh clones and further edits are correct. If SC1017 ever reappears on a tracked file:
   ```bash
   git add --renormalize . && git checkout-index -f -a
   ```
   Note this stages everything, so commit or stash first.
2. **No `jq`, no `bats`, no `shellcheck`, no `shfmt` on this host.** Use `docker compose run --rm --build test` for the credential-free suites (pass a filename to run one, e.g. `... test schedule.bats`). Lint via the same images CI uses, run from **PowerShell** so the bind mount is not path-mangled:
   ```powershell
   docker run --rm -v "${PWD}:/mnt" -w /mnt koalaman/shellcheck:stable <files>
   docker run --rm -v "${PWD}:/mnt" -w /mnt mvdan/shfmt:latest -d <files>
   ```
   The E2E suites still need `bats` and `jq` installed (or WSL) plus a `GITHUB_TOKEN`.
4. **`validation.bats` reaches the network** despite being labelled credential-free: it calls `api.github.com`, and `safe_curl` sets no `--max-time`. A stall hangs the suite forever instead of failing it. Seen locally. If a test run sits at `ok 1` for minutes, that is why.
3. **`docker compose run` attaches stdin**, so unattended runs need `-T </dev/null` or the script waits at a prompt.

## Picking it up

```bash
docker compose run --rm --build test     # 30 validation tests, no credentials
docker build -t github2forgejo .         # runtime image
```

Full round trip into a throwaway instance, and the `MAX_REMOTE_REFS`
demonstration, are both in `README.md`. To migrate against a real Forgejo, set
`FORGEJO_URL` in `.env` and run `docker compose run --rm migrate` — the
`forgejo` service stays down, there's no `depends_on`.

> **Never point the E2E suites at a real Forgejo.** `forgejo_cleanup_repos`
> deletes every repo owned by the token's user and runs at the start of most
> tests. The suites spin up their own disposable container for that reason.
