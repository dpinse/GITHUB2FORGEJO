#!/usr/bin/env bash
# forgejo.bash — throwaway Forgejo instance for the E2E suites.
#
# Sourced by each .bats file:
#
#   source "$BATS_TEST_DIRNAME/helpers/forgejo.bash"   # top level, not in setup_file
#   setup_file() { forgejo_start; }  teardown_file() { forgejo_stop; }
#
# forgejo_start exports FORGEJO_URL, FORGEJO_USER and FORGEJO_TOKEN — everything
# the migration script needs to target the instance.
#
# One container per .bats file, named after that file and published on a random
# free host port, so suites never collide with each other or with the instance
# from docker-compose.yml.

FORGEJO_IMAGE="${FORGEJO_IMAGE:-codeberg.org/forgejo/forgejo:15}"
FORGEJO_TEST_USER="${FORGEJO_TEST_USER:-testuser}"
FORGEJO_TEST_PASSWORD="${FORGEJO_TEST_PASSWORD:-TestPassw0rd!}"
FORGEJO_BOOT_TIMEOUT="${FORGEJO_BOOT_TIMEOUT:-120}"
# Tiny upstream used to seed mirror repos — see forgejo_create_repo.
FORGEJO_TEST_MIRROR_SOURCE="${FORGEJO_TEST_MIRROR_SOURCE:-https://github.com/octocat/Hello-World}"

# Container name is derived from the .bats file so teardown_file — a different
# shell — can find the container without relying on any shared state.
_forgejo_container() {
	local base="${BATS_TEST_FILENAME:-manual}"
	printf 'g2f-test-%s' "$(basename "$base" .bats)"
}

# Connection details are cached here so any process that sources this file can
# recover them, even where exports don't survive the process boundary.
_forgejo_state_file() {
	printf '%s/%s.env' "${BATS_FILE_TMPDIR:-${TMPDIR:-/tmp}}" "$(_forgejo_container)"
}

_forgejo_save_env() {
	cat >"$(_forgejo_state_file)" <<-EOF
		export FORGEJO_URL="$FORGEJO_URL"
		export FORGEJO_USER="$FORGEJO_USER"
		export FORGEJO_TOKEN="$FORGEJO_TOKEN"
	EOF
}

# Repopulate FORGEJO_* when the current shell didn't inherit them.
forgejo_load_env() {
	if [ -z "$FORGEJO_URL" ] || [ -z "$FORGEJO_TOKEN" ]; then
		local state
		state="$(_forgejo_state_file)"
		if [ -f "$state" ]; then
			# shellcheck source=/dev/null
			source "$state"
		fi
	fi
}

# _forgejo_api METHOD PATH [extra curl args...]
_forgejo_api() {
	local method="$1" path="$2"
	shift 2
	forgejo_load_env
	curl -sS -X "$method" \
		-H "Authorization: token $FORGEJO_TOKEN" \
		-H "Content-Type: application/json" \
		"$@" "$FORGEJO_URL/api/v1$path"
}

# Start a fresh instance, create the admin user, mint a token.
forgejo_start() {
	local name port waited=0
	name="$(_forgejo_container)"

	docker rm -f "$name" >/dev/null 2>&1 || true

	# ROOT_URL is left at its default: these tests only use the API, and the
	# host port isn't known until the container is already running.
	docker run -d --name "$name" \
		-p 127.0.0.1::3000 \
		-e FORGEJO__security__INSTALL_LOCK=true \
		-e FORGEJO__service__DISABLE_REGISTRATION=false \
		-e FORGEJO__git_0X2E_timeout__MIGRATE=1800 \
		"$FORGEJO_IMAGE" >/dev/null || return 1

	port="$(docker port "$name" 3000 | head -n1 | sed 's/.*://')"
	if [ -z "$port" ]; then
		echo "could not determine published port for $name" >&2
		return 1
	fi
	export FORGEJO_URL="http://127.0.0.1:$port"

	until curl -sf -o /dev/null "$FORGEJO_URL/api/v1/version"; do
		waited=$((waited + 1))
		if [ "$waited" -ge "$FORGEJO_BOOT_TIMEOUT" ]; then
			echo "Forgejo was not ready within ${FORGEJO_BOOT_TIMEOUT}s" >&2
			docker logs "$name" >&2 || true
			return 1
		fi
		sleep 1
	done

	docker exec -u git "$name" forgejo admin user create \
		--admin --username "$FORGEJO_TEST_USER" \
		--password "$FORGEJO_TEST_PASSWORD" \
		--email "$FORGEJO_TEST_USER@example.com" \
		--must-change-password=false >/dev/null || return 1

	export FORGEJO_USER="$FORGEJO_TEST_USER"

	FORGEJO_TOKEN="$(docker exec -u git "$name" forgejo admin user generate-access-token \
		-u "$FORGEJO_TEST_USER" --scopes write:repository,write:user --raw | tr -d '\r\n')"
	export FORGEJO_TOKEN
	if [ -z "$FORGEJO_TOKEN" ]; then
		echo "failed to generate a Forgejo access token" >&2
		return 1
	fi

	_forgejo_save_env
}

forgejo_stop() {
	docker rm -f "$(_forgejo_container)" >/dev/null 2>&1 || true
}

# Names of every repo owned by the test user, one per line.
forgejo_repo_names() {
	_forgejo_api GET "/user/repos?limit=100" |
		jq -r 'if type == "array" then .[].name else empty end'
}

forgejo_repo_count() {
	forgejo_repo_names | wc -l | tr -d '[:space:]'
}

forgejo_first_repo_name() {
	forgejo_repo_names | head -n1
}

# forgejo_repo_field NAME JQ_FILTER — e.g. forgejo_repo_field myrepo '.mirror'
forgejo_repo_field() {
	forgejo_load_env
	_forgejo_api GET "/repos/$FORGEJO_USER/$1" | jq -r "$2"
}

# Push mirrors configured on a repo, always as a JSON array so `jq length`
# reports 0 rather than counting the keys of an error object.
forgejo_push_mirrors() {
	forgejo_load_env
	_forgejo_api GET "/repos/$FORGEJO_USER/$1/push_mirrors" |
		jq 'if type == "array" then . else [] end'
}

# forgejo_repo_exists NAME — exit status only, for use as a predicate.
forgejo_repo_exists() {
	forgejo_load_env
	curl -sf -o /dev/null \
		-H "Authorization: token $FORGEJO_TOKEN" \
		"$FORGEJO_URL/api/v1/repos/$FORGEJO_USER/$1"
}

# forgejo_create_repo NAME [PRIVATE] [DESCRIPTION]
#
# Creates the repo as a pull mirror of a tiny upstream rather than as an empty
# repo, because FORCE_SYNC only considers repos where .mirror == true — a plain
# repo is invisible to the code path the force-sync test exercises. The optional
# fourth argument overrides the upstream URL.
forgejo_create_repo() {
	forgejo_load_env
	local name="$1" private="${2:-false}" description="${3:-}" source="${4:-$FORGEJO_TEST_MIRROR_SOURCE}" payload
	case "$private" in
	true | false) ;;
	*) private=false ;;
	esac

	payload="$(jq -n \
		--arg addr "$source" \
		--arg owner "$FORGEJO_USER" \
		--arg repo "$name" \
		--arg desc "$description" \
		--argjson private "$private" \
		'{clone_addr: $addr, mirror: true, private: $private,
		  repo_owner: $owner, repo_name: $repo, description: $desc}')"

	_forgejo_api POST /repos/migrate -d "$payload" >/dev/null
}

# Delete every repo owned by the test user, leaving a clean slate.
forgejo_cleanup_repos() {
	forgejo_load_env
	local name names round=0
	# Loop: Forgejo caps a page at 50 repos, so one listing can miss some.
	# The round cap stops a repo that refuses deletion from looping forever.
	while names=$(forgejo_repo_names) && [ -n "$names" ] && [ $((round += 1)) -le 10 ]; do
		while IFS= read -r name; do
			_forgejo_api DELETE "/repos/$FORGEJO_USER/$name" >/dev/null
		done <<<"$names"
	done
}

# Run the migration script under bats' `run`, then echo its output with tokens
# redacted: bats shows a failing test's stdout, but never `run`'s captured output.
run_migration() {
	run bash "$BATS_TEST_DIRNAME/../github-forgejo-migrate.sh"
	# shellcheck disable=SC2154 # $output is set by bats' run
	sed -E 's/(github_pat_|ghp_)[A-Za-z0-9_]+/[REDACTED]/g' <<<"$output"
}
