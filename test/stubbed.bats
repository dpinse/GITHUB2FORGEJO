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
data=false url="" method=GET body="" status_only=false notify=false
while [ $# -gt 0 ]; do
	case "$1" in
	-H) [[ "$2" == @* ]] && cat "${2#@}" >>"$STUB_HEADERS"; shift ;;
	--data-binary | -d)
		data=true
		if [ "$2" = "@-" ]; then body=$(cat); else body=$2; fi
		shift ;;
	-X) method="$2"; shift ;;
	-w) status_only=true; shift ;;
	-K) url=$(sed -n 's/^url = "\(.*\)"$/\1/p' "$2"); notify=true; shift ;;
	http*) url="$1" ;;
	esac
	shift
done
# Logged after parsing, once the URL is known; secrets redacted, JSON kept valid.
[ -n "$body" ] && printf '%s %s\n' "$url" "$body" | sed 's/[a-z]*_SENTINEL[A-Za-z_]*/REDACTED/g' >>"$STUB_LOG.bodies"
if $notify; then
	printf '%s\n%s\n' "$url" "$body" >>"$STUB_LOG.notify"
	echo ok
	exit 0
fi
case "$method $url" in
*api.github.com/user/repos*page=1*)
	[ -n "$STUB_GH_LIST_ERROR" ] && { echo "$STUB_GH_LIST_ERROR"; exit 0; }
	echo '[{"name":"r1","full_name":"testuser/r1","html_url":"https://github.com/testuser/r1","private":true,"pushed_at":"2020-01-01T00:00:00Z","default_branch":"main","description":"the r1 repo","archived":false,"fork":false,"owner":{"login":"testuser"}},{"name":"dmca","full_name":"testuser/dmca","html_url":"https://github.com/testuser/dmca","private":false,"archived":false,"fork":false,"disabled":true,"owner":{"login":"testuser"}}]' ;;
*api.github.com/repos/*/commits/*) echo "${STUB_GH_COMMIT:-{\"sha\":\"aaa\"\}}" ;;
*api.github.com/repos/*) echo "${STUB_GH_REPO:-{\"id\":1\}}" ;;
*api.github.com*) echo '[]' ;;
# Like the real API: a DELETE has an empty body; only -w prints the status.
DELETE*)
	if [ -n "$STUB_DELETE_REFUSED" ]; then printf '%s\n403' "$STUB_DELETE_REFUSED"
	else $status_only && echo 204; true; fi ;;
*/user/repos*page=1) echo "${STUB_FORGEJO_REPOS:-[]}" ;;
*/user/repos*) echo '[]' ;;
*/repos/migrate)
	if [[ "$body" == *'.repair"'* && -n "$STUB_REPAIR_MIGRATE_FAIL" ]]; then echo '{"message":"clone failed"}'
	else echo "${STUB_MIGRATE_RESPONSE:-{\}}"; fi ;;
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

	export TERM=dumb # plain output, as under the scheduler
	export GITHUB_USER=testuser GITHUB_IS_ORG=No
	export GITHUB_TOKEN=$SECRET_GH FORGEJO_TOKEN=$SECRET_FJ
	export FORGEJO_URL=http://forgejo.invalid FORGEJO_USER=testuser
	export STRATEGY=mirror MIRROR_DIRECTION=push DRY_RUN=No FORCE_SYNC=Yes
	export VISIBILITY=both SORT=pushed SORT_DIRECTION=desc
	export MIGRATE_ARCHIVE_STATUS=Yes MIGRATE_FORKS=Yes MAX_REMOTE_REFS=10000 REPAIR_MIRRORS=No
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

# ---- REPAIR_MIRRORS ----

@test "repair: off by default; broken mirrors are reported with a hint" {
	export STUB_FORGEJO_REPOS=$PULL_R1 STUB_FJ_BRANCH='{"commit":{"id":"old"}}'
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	[[ "$output" == *"Set REPAIR_MIRRORS=Yes"* ]]
	! grep -q '\.repair' "$STUB_LOG"
}

@test "repair: a broken pull mirror is re-migrated beside it, then swapped in" {
	export STUB_FORGEJO_REPOS=$PULL_R1 STUB_FJ_BRANCH='{"commit":{"id":"old"}}' REPAIR_MIRRORS=Yes
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"Repaired 1 mirror(s)"* ]]
	# Order matters: new copy first, old deleted only after, then the rename.
	grep -q '"repo_name": *"r1.repair"' "$STUB_LOG.bodies"
	grep -q '"mirror_interval": *"8h0m0s"' "$STUB_LOG.bodies"
	del_old=$(grep -n -- '-X DELETE.*/repos/testuser/r1$' "$STUB_LOG" | cut -d: -f1)
	rename=$(grep -n -- '-X PATCH.*/repos/testuser/r1.repair$' "$STUB_LOG" | cut -d: -f1)
	post=$(grep -n 'repos/migrate' "$STUB_LOG" | tail -1 | cut -d: -f1)
	[ "$post" -lt "$del_old" ] && [ "$del_old" -lt "$rename" ]
}

@test "repair: if the new copy fails, the broken mirror is left alone" {
	export STUB_FORGEJO_REPOS=$PULL_R1 STUB_FJ_BRANCH='{"commit":{"id":"old"}}' REPAIR_MIRRORS=Yes
	export STUB_REPAIR_MIGRATE_FAIL=1
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	[[ "$output" == *"broken mirror is untouched"* ]]
	! grep -q -- '-X DELETE.*/repos/testuser/r1$' "$STUB_LOG"
}

@test "repair: a refused delete says why, and leaves no PATCH behind" {
	export STUB_FORGEJO_REPOS=$PULL_R1 STUB_FJ_BRANCH='{"commit":{"id":"old"}}' REPAIR_MIRRORS=Yes
	export STUB_DELETE_REFUSED='{"message":"token does not have at least one of required scope(s): [write:user]"}'
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	[[ "$output" == *"Could not delete the broken mirror (HTTP 403: token does not have"*"[write:user])"* ]]
	[[ "$output" == *"delete $FORGEJO_URL/testuser/r1.repair by hand"* ]]
	! grep -q -- '-X PATCH' "$STUB_LOG"
}

@test "repair: not attempted when the current token cannot read the repo" {
	export STUB_FORGEJO_REPOS=$PULL_R1 STUB_FJ_BRANCH='{"commit":{"id":"old"}}' REPAIR_MIRRORS=Yes
	export STUB_GH_REPO='{"message":"Not Found"}'
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	[[ "$output" == *"token cannot read"* ]]
	! grep -q '\.repair' "$STUB_LOG"
}

@test "repair: dry run only says what it would repair" {
	export STUB_FORGEJO_REPOS=$PULL_R1 STUB_FJ_BRANCH='{"commit":{"id":"old"}}' REPAIR_MIRRORS=Yes DRY_RUN=Yes
	run bash "$SCRIPT"
	[[ "$output" == *"[DRY RUN] Would repair testuser/r1"* ]]
	! grep -q -- '-X DELETE\|-X PATCH' "$STUB_LOG"
}

@test "repair: a broken GitHub push mirror is replaced, a foreign one is not" {
	export STUB_FORGEJO_REPOS='[{"name":"r1","full_name":"testuser/r1","owner":{"login":"testuser"},"mirror":false,"private":true,"original_url":"https://github.com/testuser/r1"}]'
	export STUB_PUSH_MIRRORS='[
	 {"remote_name":"gh","remote_address":"https://github.com/testuser/r1.git","last_error":"auth failed"},
	 {"remote_name":"gl","remote_address":"https://gitlab.com/someone/r1","last_error":"auth failed"}]'
	export REPAIR_MIRRORS=Yes
	run bash "$SCRIPT"
	[[ "$output" == *"Not repairing testuser/r1's push mirror to https://gitlab.com/someone/r1"* ]]
	grep -q -- '-X DELETE.*/push_mirrors/gh$' "$STUB_LOG"
	! grep -q -- '-X DELETE.*/push_mirrors/gl$' "$STUB_LOG"
	[[ "$output" == *"Repaired 1 mirror(s)"* ]] # deleted *and* re-added
	[[ "$output" == *"Broken mirrors (1)"* ]]   # the foreign one stays broken
}

@test "prune: never deletes a .repair copy" {
	export STUB_FORGEJO_REPOS='[{"name":"r1.repair","full_name":"testuser/r1.repair","owner":{"login":"testuser"},"mirror":true,"private":false,"original_url":"https://github.com/testuser/r1"}]'
	run bash "$SCRIPT"
	! grep -q -- '-X DELETE' "$STUB_LOG"
}

# ---- Renames ----

OLD_NAME_MIRROR='[{"name":"old-name","full_name":"testuser/old-name","owner":{"login":"testuser"},"mirror":true,"private":false,"original_url":"https://github.com/testuser/old-name"}]'

@test "rename: a repo renamed on GitHub is renamed on Forgejo, not migrated twice" {
	export STUB_FORGEJO_REPOS=$OLD_NAME_MIRROR FORCE_SYNC=No
	export STUB_GH_REPO='{"id":1,"name":"r1","owner":{"login":"testuser"}}'
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	[[ "$output" == *"Renaming testuser/old-name to r1"* ]]
	grep -q -- '-L .*api.github.com/repos/testuser/old-name' "$STUB_LOG"
	grep -q -- '-X PATCH.*{"name":"r1"}.*/repos/testuser/old-name$' "$STUB_LOG"
	# The rename happens before migration, so r1 is then found, not duplicated.
	[ "$(grep -n -- '-X PATCH' "$STUB_LOG" | cut -d: -f1)" -lt "$(grep -n 'repos/migrate' "$STUB_LOG" | head -1 | cut -d: -f1)" ]
}

@test "rename: a repo transferred to another owner is not followed" {
	export STUB_FORGEJO_REPOS=$OLD_NAME_MIRROR FORCE_SYNC=No
	export STUB_GH_REPO='{"id":1,"name":"r1","owner":{"login":"someone-else"}}'
	run bash "$SCRIPT"
	! grep -q -- '-X PATCH' "$STUB_LOG"
}

@test "rename: not done when Forgejo already has the new name" {
	export STUB_FORGEJO_REPOS='[{"name":"old-name","full_name":"testuser/old-name","owner":{"login":"testuser"},"mirror":true,"private":false,"original_url":"https://github.com/testuser/old-name"},
	 {"name":"r1","full_name":"testuser/r1","owner":{"login":"testuser"},"mirror":true,"private":false,"original_url":"https://github.com/testuser/r1"}]'
	export STUB_GH_REPO='{"id":1,"name":"r1","owner":{"login":"testuser"}}' FORCE_SYNC=No
	run bash "$SCRIPT"
	[[ "$output" == *"Forgejo already has both"* ]]
	! grep -q -- '-X PATCH' "$STUB_LOG"
}

@test "rename: dry run only says what it would rename" {
	export STUB_FORGEJO_REPOS=$OLD_NAME_MIRROR FORCE_SYNC=No DRY_RUN=Yes
	export STUB_GH_REPO='{"id":1,"name":"r1","owner":{"login":"testuser"}}'
	run bash "$SCRIPT"
	[[ "$output" == *"[DRY RUN] Would rename testuser/old-name to r1"* ]]
	! grep -q -- '-X PATCH' "$STUB_LOG"
}

# ---- NOTIFY_URL ----

NOTIFY='https://ntfy.example/SENTINEL_topic'

@test "notify: a clean pass sends nothing" {
	export NOTIFY_URL=$NOTIFY
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	[ ! -e "$STUB_LOG.notify" ]
}

@test "notify: broken mirrors are sent, by name, to NOTIFY_URL" {
	export NOTIFY_URL=$NOTIFY STUB_FORGEJO_REPOS=$PULL_R1 STUB_FJ_BRANCH='{"commit":{"id":"old"}}'
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	head -1 "$STUB_LOG.notify" | grep -qx "$NOTIFY"
	grep -q '1 broken mirror' "$STUB_LOG.notify"
	grep -q 'testuser/r1: pull mirror' "$STUB_LOG.notify"
	! grep -q SENTINEL "$STUB_LOG" # the URL never reaches argv
}

@test "notify: an early exit (GitHub rejects the token) is sent too" {
	export NOTIFY_URL=$NOTIFY STUB_GH_LIST_ERROR='{"message":"Bad credentials"}'
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	grep -q 'stopped early' "$STUB_LOG.notify"
}

@test "notify: never in a dry run" {
	export NOTIFY_URL=$NOTIFY DRY_RUN=Yes STUB_FORGEJO_REPOS=$PULL_R1 STUB_FJ_BRANCH='{"commit":{"id":"old"}}'
	run bash "$SCRIPT"
	[ ! -e "$STUB_LOG.notify" ]
}

# ---- MIGRATE_ITEMS and description ----

# The first migrate request's JSON body.
migrate_body() { sed -n '/repos\/migrate {/,/^}/p' "$STUB_LOG.bodies" | sed '1s/^[^{]*//' | sed -n '1,/^}/p'; }

@test "items: the GitHub description is always copied" {
	run bash "$SCRIPT"
	migrate_body | grep -q '"description": *"the r1 repo"'
}

@test "items: nothing extra and no service by default" {
	run bash "$SCRIPT"
	! migrate_body | grep -q '"service"\|"issues"'
}

@test "items: requested items are sent, with service github, for a clone" {
	export STRATEGY=clone MIGRATE_ITEMS='Issues, releases,wiki'
	run bash "$SCRIPT"
	[ "$status" -eq 0 ]
	body=$(migrate_body)
	jq -e '.issues and .releases and .wiki and .service == "github" and (.pull_requests | not)' <<<"$body"
}

@test "items: a pull mirror keeps only wiki and lfs, and says so" {
	export STRATEGY=mirror MIRROR_DIRECTION=pull MIGRATE_ITEMS=issues,wiki
	run bash "$SCRIPT"
	[[ "$output" == *"'issues' is ignored for pull mirrors"* ]]
	jq -e '.wiki and (.issues | not)' <<<"$(migrate_body)"
}

@test "items: an unknown item is rejected before anything runs" {
	export MIGRATE_ITEMS=issues,stars
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	[[ "$output" == *"unknown item 'stars'"* ]]
	! grep -q 'repos/migrate' "$STUB_LOG"
}

@test "listing: Forgejo's reason is shown when it refuses to list repos" {
	export STUB_FORGEJO_REPOS='{"message":"token does not have at least one of required scope(s): [read:user]"}'
	run bash "$SCRIPT"
	[ "$status" -eq 1 ]
	[[ "$output" == *"Forgejo refused to list repositories: token does not have"*"[read:user]"* ]]
}
