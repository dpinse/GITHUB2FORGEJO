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
CMD ["test/validation.bats", "test/schedule.bats", "test/stubbed.bats"]

# ---------------------------------------------------------------------------
# Runtime (default build target)
# ---------------------------------------------------------------------------
FROM base AS runtime

LABEL org.opencontainers.image.title="GitHub2Forgejo" \
	org.opencontainers.image.description="Migrate or mirror a GitHub user's/org's repositories to a Forgejo instance." \
	org.opencontainers.image.licenses="GPL-3.0-or-later"

# supercronic — cron built for containers. Chosen over busybox crond, which is
# already present, because crond does not pass the container environment to its
# jobs: bridging that would mean writing GITHUB_TOKEN and FORGEJO_TOKEN to a
# file for the job to source, and this image otherwise writes nothing.
# See DESIGN.md.
#
# Pinned by version and checksum. Upstream publishes sha1, not sha256; that is
# weaker, but subverting a pinned URL + pinned digest needs a second preimage
# rather than a collision.
# TARGETARCH is populated by BuildKit. Deliberately given no default: with
# one, a builder that does not set it would silently bake an amd64 binary
# into an arm64 image, which fails at runtime instead of at build time.
# Empty falls through to the *) case below and stops the build.
ARG TARGETARCH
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
