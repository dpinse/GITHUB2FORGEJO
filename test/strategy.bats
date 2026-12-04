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
