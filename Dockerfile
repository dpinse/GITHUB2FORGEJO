# syntax=docker/dockerfile:1

# ---------------------------------------------------------------------------
# Shared base. `runtime` is the last stage on purpose, so a plain
# `docker build .` still produces the migration image; the test runner is
# opt-in via `--target test`.
# ---------------------------------------------------------------------------
FROM alpine:3.22 AS base

# bash            — the script uses bash-isms ([[ ]], read -s, <<<)
# curl, jq        — hard prerequisites the script checks for on startup
# git             — optional, for the MAX_REMOTE_REFS pre-flight ref count
# ncurses         — provides tput plus the terminfo database used for coloured output
# ca-certificates — HTTPS against api.github.com and your Forgejo instance
RUN apk add --no-cache \
	bash \
	ca-certificates \
	curl \
	git \
	jq \
	ncurses

# tput needs a valid terminfo entry or the colour setup fails. Override if yours differs.
ENV TERM=xterm

# ---------------------------------------------------------------------------
# Test runner: runs the suites without bats or jq installed on the host.
#   docker compose run --rm --build test
# ---------------------------------------------------------------------------
FROM base AS test

RUN apk add --no-cache bats

WORKDIR /work
COPY . /work
# Same CRLF normalisation as the runtime stage, for the tests and the script
# they invoke: bash mis-parses CRLF even when it isn't the interpreter of record.
RUN find /work -type f \( -name '*.sh' -o -name '*.bats' -o -name '*.bash' \) \
	-exec sed -i 's/\r$//' {} +

ENTRYPOINT ["bats"]
CMD ["test/validation.bats"]

# ---------------------------------------------------------------------------
# Runtime (default build target)
# ---------------------------------------------------------------------------
FROM base AS runtime

LABEL org.opencontainers.image.title="GitHub2Forgejo" \
	org.opencontainers.image.description="Migrate or mirror a GitHub user's/org's repositories to a Forgejo instance." \
	org.opencontainers.image.licenses="GPL-3.0-or-later"

# Copied via a normalisation step on purpose: a Windows checkout with
# core.autocrlf=true produces CRLF endings, and a CRLF shebang makes exec fail
# with a bare "no such file or directory". .gitattributes prevents that for
# fresh clones; this keeps `docker build` working on an existing checkout too.
COPY github-forgejo-migrate.sh /tmp/github-forgejo-migrate.sh
RUN sed 's/\r$//' /tmp/github-forgejo-migrate.sh >/usr/local/bin/github-forgejo-migrate \
	&& chmod 0755 /usr/local/bin/github-forgejo-migrate \
	&& rm /tmp/github-forgejo-migrate.sh

# The script only talks to HTTP APIs — no state on disk, nothing to write — so run unprivileged.
RUN adduser -D -H -u 10001 migrate
# Numeric so the identity resolves even where /etc/passwd isn't consulted.
USER 10001

ENTRYPOINT ["/usr/local/bin/github-forgejo-migrate"]
