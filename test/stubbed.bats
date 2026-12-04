#!/usr/bin/env bats
# stubbed.bats — runs the migration script against stub curl and git binaries.
# No network, no Docker, no credentials. The stubs record every argv they get
# and answer with canned JSON, so a full pass runs offline.

SCRIPT="$BATS_TEST_DIRNAME/../github-forgejo-migrate.sh"
SECRET_GH=ghp_SENTINEL_github_secret
SECRET_FJ=fj_SENTINEL_forgejo_secret

setup() {
	STUB_DIR="$BATS_TEST_TMPDIR/bin"
	export STUB_LOG="$BATS_TEST_TMPDIR/argv.log"
	export STUB_HEADERS="$BATS_TEST_TMPDIR/headers.log"
	mkdir -p "$STUB_DIR"

	# curl stub: log argv, log any header file passed as -H @file, answer by URL.
	cat >"$STUB_DIR/curl" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$STUB_LOG"
data=false url="" method=GET
while [ $# -gt 0 ]; do
	case "$1" in
	-H) [[ "$2" == @* ]] && cat "${2#@}" >>"$STUB_HEADERS"; shift ;;
	--data-binary | -d) data=true; [ "$2" = "@-" ] && cat >/dev/null; shift ;;
	-X) method="$2"; shift ;;
	http*) url="$1" ;;
	esac
	shift
done
case "$method $url" in
*api.github.com/user/repos*page=1*)
	echo '[{"name":"r1","full_name":"testuser/r1","html_url":"https://github.com/testuser/r1","private":true,"pushed_at":"2020-01-01T00:00:00Z","default_branch":"main","archived":false,"fork":false,"owner":{"login":"testuser"}},{"name":"dmca","full_name":"testuser/dmca","html_url":"https://github.com/testuser/dmca","private":false,"archived":false,"fork":false,"disabled":true,"owner":{"login":"testuser"}}]' ;;
*api.github.com/repos/*/commits/*) echo "${STUB_GH_COMMIT:-{\"sha\":\"aaa\"\}}" ;;
*api.github.com*) echo '[]' ;;
DELETE*) echo 204 ;;
*/user/repos*page=1) echo "${STUB_FORGEJO_REPOS:-[]}" ;;
*/user/repos*) echo '[]' ;;
*/repos/migrate) echo "${STUB_MIGRATE_RESPONSE:-{\}}" ;;
*/branches/*) echo "${STUB_FJ_BRANCH:-{\"commit\":{\"id\":\"aaa\"\}\}}" ;;
*/push_mirrors) $data && echo '{}' || echo "${STUB_PUSH_MIRRORS:-[]}" ;;
*) echo '{}' ;;
esac
STUB
	# git stub: log argv only; ls-remote prints no refs.
	cat >"$STUB_DIR/git" <<'STUB'
#!/bin/bash
printf 'git %s\n' "$*" >>"$STUB_LOG"
STUB
	chmod +x "$STUB_DIR/curl" "$STUB_DIR/git"
	export PATH="$STUB_DIR:$PATH"

	export GITHUB_USER=testuser GITHUB_IS_ORG=No
	export GITHUB_TOKEN=$SECRET_GH FORGEJO_TOKEN=$SECRET_FJ
	export FORGEJO_URL=http://forgejo.invalid FORGEJO_USER=testuser
	export STRATEGY=mirror MIRROR_DIRECTION=push DRY_RUN=No FORCE_SYNC=Yes
	export VISIBILITY=both SORT=pushed SORT_DIRECTION=desc
	export MIGRATE_ARCHIVE_STATUS=Yes MIGRATE_FORKS=Yes MAX_REMOTE_REFS=10000
	export PUSH_MIRROR_INTERVAL=8h PUSH_MIRROR_SYNC_ON_COMMIT=Yes
}

@test "secrets: no token ever appears in a child process's argv" {
	run bash "$SCRIPT"
	# The pass must have reached the push-mirror POST, or this proves nothing.
	grep -q 'push_mirrors' "$STUB_LOG"
	grep -q 'git .*ls-remote' "$STUB_LOG"
	! grep -q SENTINEL "$STUB_LOG"
}

@test "secrets: both tokens still reach curl through header files" {
	run bash "$SCRIPT"
	grep -q "Authorization: token $SECRET_GH" "$STUB_HEADERS"
	grep -q "Authorization: token $SECRET_FJ" "$STUB_HEADERS"
}

@test "timeouts: every curl call is capped except the migrate POST" {
	run bash "$SCRIPT"
	while IFS= read -r call; do
		[[ "$call" == git* ]] && continue
		if [[ "$call" == */repos/migrate* ]]; then
			[[ "$call" == *"--max-time 0"* ]]
		else
			[[ "$call" =~ --max-time\ [1-9] ]]
		fi
	done <"$STUB_LOG"
}

@test "exit code: a clean pass exits 0" {
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"Pass finished with no failures"* ]]
}

@test "exit code: one failed repo makes the whole pass exit 1" {
	export STUB_MIGRATE_RESPONSE='{"message":"boom"}'
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	[[ "$output" == *"Pass finished with 1 failure(s)"* ]]
}

@test "prune: deletes only managed pull mirrors missing from GitHub" {
	export STUB_FORGEJO_REPOS='[
	 {"full_name":"testuser/gone","owner":{"login":"testuser"},"mirror":true,"private":false,"original_url":"https://github.com/testuser/gone"},
	 {"full_name":"testuser/r1","owner":{"login":"testuser"},"mirror":true,"private":false,"original_url":"https://github.com/testuser/r1"},
	 {"full_name":"testuser/from-gitlab","owner":{"login":"testuser"},"mirror":true,"private":false,"original_url":"https://gitlab.com/testuser/from-gitlab"},
	 {"full_name":"otherorg/gone2","owner":{"login":"otherorg"},"mirror":true,"private":false,"original_url":"https://github.com/testuser/gone2"},
	 {"full_name":"testuser/pushed","owner":{"login":"testuser"},"mirror":false,"private":false,"original_url":"https://github.com/testuser/pushed"}]'
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	[ "$(grep -c -- '-X DELETE' "$STUB_LOG")" -eq 1 ]
	grep -q -- '-X DELETE.*/repos/testuser/gone$' "$STUB_LOG"
}

@test "disabled: a GitHub-disabled repo is skipped, not failed or pruned" {
	export STUB_FORGEJO_REPOS='[{"full_name":"testuser/dmca","owner":{"login":"testuser"},"mirror":true,"private":false,"original_url":"https://github.com/testuser/dmca"}]'
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"dmca"*"disabled by GitHub"* ]]
	! grep -q 'clone_addr.*dmca' "$STUB_LOG"
	! grep -q -- '-X DELETE' "$STUB_LOG"
}

# A managed pull mirror of r1 that last synced long ago (interval 8h, GitHub
# pushed in 2020) -- old enough to judge.
PULL_R1='[{"name":"r1","full_name":"testuser/r1","owner":{"login":"testuser"},"mirror":true,"private":true,"mirror_interval":"8h0m0s","original_url":"https://github.com/testuser/r1"}]'

@test "health: an in-sync pull mirror is healthy" {
	export STUB_FORGEJO_REPOS=$PULL_R1
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	[[ "$output" != *"Broken mirrors"* ]]
	grep -q '/branches/main' "$STUB_LOG" # the comparison really ran
}

@test "health: a pull mirror behind GitHub is broken and fails the pass" {
	export STUB_FORGEJO_REPOS=$PULL_R1 STUB_FJ_BRANCH='{"commit":{"id":"old"}}'
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	[[ "$output" == *"Broken mirrors (1)"* ]]
	[[ "$output" == *"testuser/r1"*"behind GitHub"* ]]
}

@test "health: a recently pushed repo is not judged yet" {
	export STUB_FORGEJO_REPOS=${PULL_R1/8h0m0s/999999h0m0s} STUB_FJ_BRANCH='{"commit":{"id":"old"}}'
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	! grep -q '/branches/' "$STUB_LOG"
}

@test "health: a push mirror with last_error is broken" {
	export STUB_FORGEJO_REPOS='[{"name":"r1","full_name":"testuser/r1","owner":{"login":"testuser"},"mirror":false,"private":true,"original_url":"https://github.com/testuser/r1"}]'
	export STUB_PUSH_MIRRORS='[{"remote_name":"remote_mirror_x","remote_address":"https://github.com/testuser/r1","last_error":"authentication required"}]'
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	[[ "$output" == *"push mirror remote_mirror_x: authentication required"* ]]
}
