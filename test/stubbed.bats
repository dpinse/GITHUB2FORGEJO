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
data=false url=""
while [ $# -gt 0 ]; do
	case "$1" in
	-H) [[ "$2" == @* ]] && cat "${2#@}" >>"$STUB_HEADERS"; shift ;;
	--data-binary | -d) data=true; [ "$2" = "@-" ] && cat >/dev/null; shift ;;
	http*) url="$1" ;;
	esac
	shift
done
case "$url" in
*api.github.com/user/repos*page=1*)
	echo '[{"name":"r1","full_name":"testuser/r1","html_url":"https://github.com/testuser/r1","private":true,"archived":false,"fork":false,"owner":{"login":"testuser"}}]' ;;
*api.github.com*) echo '[]' ;;
*/push_mirrors) $data && echo '{}' || echo '[]' ;;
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
