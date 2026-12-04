#!/usr/bin/env bats
# strategy.bats — E2E tests for STRATEGY and MIRROR_DIRECTION
#
# Requires: GITHUB_USER, GITHUB_TOKEN, Docker
# Assumes: test user has at least one public repo

# Top level, not setup_file: functions defined there do not reach the tests.
source "$BATS_TEST_DIRNAME/helpers/forgejo.bash"

setup_file() {
	forgejo_start
}

teardown_file() {
	forgejo_stop
}

migrate_env() {
	export STRATEGY="${STRATEGY:-clone}"
	export MIRROR_DIRECTION="${MIRROR_DIRECTION:-pull}"
	export DRY_RUN=No
	export FORCE_SYNC=No
	export MIGRATE_ARCHIVE_STATUS=No
	export MIGRATE_FORKS=No
	export VISIBILITY=public
	export SORT=pushed
	export SORT_DIRECTION=desc
	export PUSH_MIRROR_INTERVAL=8h
	export PUSH_MIRROR_SYNC_ON_COMMIT=Yes
	export REPAIR_MIRRORS=No
}

@test "clone: migrates repos as one-time copy (mirror=false)" {
	forgejo_cleanup_repos
	migrate_env
	export STRATEGY=clone

	run_migration
	[ "$status" -eq 0 ]

	repo_name=$(forgejo_first_repo_name)
	[ -n "$repo_name" ] && [ "$repo_name" != "null" ]

	is_mirror=$(forgejo_repo_field "$repo_name" '.mirror')
	[ "$is_mirror" = "false" ]
}

@test "mirror pull: migrates repos as pull mirrors (mirror=true)" {
	forgejo_cleanup_repos
	migrate_env
	export STRATEGY=mirror MIRROR_DIRECTION=pull

	run_migration
	[ "$status" -eq 0 ]

	repo_name=$(forgejo_first_repo_name)
	[ -n "$repo_name" ] && [ "$repo_name" != "null" ]

	is_mirror=$(forgejo_repo_field "$repo_name" '.mirror')
	[ "$is_mirror" = "true" ]
}

@test "mirror push: clones repo and sets up push mirror to GitHub" {
	forgejo_cleanup_repos
	migrate_env
	export STRATEGY=mirror MIRROR_DIRECTION=push

	run_migration
	[ "$status" -eq 0 ]

	repo_name=$(forgejo_first_repo_name)
	[ -n "$repo_name" ] && [ "$repo_name" != "null" ]

	# Repo is NOT a pull mirror — it's writable
	is_mirror=$(forgejo_repo_field "$repo_name" '.mirror')
	[ "$is_mirror" = "false" ]

	# Push mirror is configured pointing back to GitHub
	push_mirrors=$(forgejo_push_mirrors "$repo_name")
	pm_count=$(echo "$push_mirrors" | jq 'length')
	[ "$pm_count" -ge 1 ]
}

@test "mirror push: re-running does not add a second push mirror" {
	forgejo_cleanup_repos
	migrate_env
	export STRATEGY=mirror MIRROR_DIRECTION=push

	run_migration
	[ "$status" -eq 0 ]
	repo_name=$(forgejo_first_repo_name)
	[ -n "$repo_name" ] && [ "$repo_name" != "null" ]
	[ "$(forgejo_push_mirrors "$repo_name" | jq 'length')" -eq 1 ]

	# Second run takes the "Already exists!" path; Forgejo does not deduplicate.
	run_migration
	[ "$status" -eq 0 ]
	[ "$(forgejo_push_mirrors "$repo_name" | jq 'length')" -eq 1 ]
}

@test "health: a push mirror that cannot push is reported broken" {
	forgejo_cleanup_repos
	migrate_env
	export STRATEGY=mirror MIRROR_DIRECTION=push
	run_migration
	[ "$status" -eq 0 ]
	repo_name=$(forgejo_first_repo_name)

	# The suite's token is read-only on purpose, so a real push is refused.
	forgejo_load_env
	_forgejo_api POST "/repos/$FORGEJO_USER/$repo_name/push_mirrors-sync" >/dev/null
	for _ in $(seq 60); do
		[ -n "$(forgejo_push_mirrors "$repo_name" | jq -r '.[0].last_error // empty')" ] && break
		sleep 2
	done

	run_migration
	[ "$status" -eq 1 ]
	[[ "$output" == *"Broken mirrors"* ]]
	[[ "$output" == *"$repo_name"*"push mirror"* ]]
}

@test "repair: a push mirror that cannot push is replaced" {
	forgejo_cleanup_repos
	migrate_env
	export STRATEGY=mirror MIRROR_DIRECTION=push
	run_migration
	repo_name=$(forgejo_first_repo_name)
	forgejo_load_env
	_forgejo_api POST "/repos/$FORGEJO_USER/$repo_name/push_mirrors-sync" >/dev/null
	for _ in $(seq 60); do
		[ -n "$(forgejo_push_mirrors "$repo_name" | jq -r '.[0].last_error // empty')" ] && break
		sleep 2
	done
	old_remote=$(forgejo_push_mirrors "$repo_name" | jq -r '.[0].remote_name')

	export REPAIR_MIRRORS=Yes
	run_migration
	[ "$status" -eq 0 ]
	[[ "$output" == *"Repaired 1 mirror(s)"* ]]
	[ "$(forgejo_push_mirrors "$repo_name" | jq 'length')" -eq 1 ]
	[ "$(forgejo_push_mirrors "$repo_name" | jq -r '.[0].remote_name')" != "$old_remote" ]
}

@test "repair: a pull mirror with the wrong content is detected, then re-migrated" {
	forgejo_cleanup_repos
	migrate_env
	export STRATEGY=mirror MIRROR_DIRECTION=pull
	# The two least recently pushed public repos sharing a default branch: A
	# is the mirror, B supplies content that disagrees with GitHub's A.
	read -r a b < <(curl -sS --max-time 30 "https://api.github.com/users/$GITHUB_USER/repos?type=owner&sort=pushed&direction=asc&per_page=100" |
		jq -r '[.[] | select((.fork or .disabled or .size == 0) | not)] | group_by(.default_branch) |
			map(select(length >= 2)) | first | "\(.[0].name) \(.[1].name)"')
	forgejo_create_repo "$a" false "" "https://github.com/$GITHUB_USER/$b"
	forgejo_repo_exists "$a"

	run_migration
	[ "$status" -eq 1 ]
	[[ "$output" == *"Broken mirrors (1)"* ]]
	[[ "$output" == *"$a"*"behind GitHub"* ]]

	export REPAIR_MIRRORS=Yes
	run_migration
	[ "$status" -eq 0 ]
	[[ "$output" == *"Repaired 1 mirror(s)"* ]]
	[ "$(forgejo_repo_field "$a" '.mirror')" = "true" ]
	! forgejo_repo_exists "$a.repair"

	# And the content now matches GitHub's A.
	branch=$(forgejo_repo_field "$a" '.default_branch')
	gh_sha=$(curl -sS --max-time 30 "https://api.github.com/repos/$GITHUB_USER/$a/commits/$branch" | jq -r .sha)
	[ "$(forgejo_load_env; _forgejo_api GET "/repos/$FORGEJO_USER/$a/branches/$branch" | jq -r .commit.id)" = "$gh_sha" ]
}
