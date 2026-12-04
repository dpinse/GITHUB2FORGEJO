#!/usr/bin/env bats
# options.bats — E2E tests for migration options
#
# Requires: GITHUB_USER, GITHUB_TOKEN, Docker
# Assumes: test user has public repos, forked repos, and archived repos

# Top level, not setup_file: functions defined there do not reach the tests.
source "$BATS_TEST_DIRNAME/helpers/forgejo.bash"

setup_file() {
	forgejo_start
}

teardown_file() {
	forgejo_stop
}

migrate_env() {
	export STRATEGY=clone
	export MIRROR_DIRECTION=pull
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

# ---- DRY_RUN ----

@test "dry run: previews migration without creating any repos" {
	forgejo_cleanup_repos
	migrate_env
	export DRY_RUN=Yes

	run_migration
	[ "$status" -eq 0 ]
	[[ "$output" == *"[DRY RUN]"* ]]

	count=$(forgejo_repo_count)
	[ "$count" -eq 0 ]
}

# ---- MIGRATE_FORKS ----

# Forgejo's .fork only means "forked inside Forgejo" and is never true for a
# migrated repo, so forks are identified by name against GitHub's own list.
migrated_github_forks() {
	comm -12 \
		<(curl -sS --max-time 30 -H "Authorization: Bearer $GITHUB_TOKEN" \
			"https://api.github.com/users/$GITHUB_USER/repos?type=owner&per_page=100" |
			jq -r '.[] | select(.fork) | .name' | sort) \
		<(forgejo_repo_names | sort)
}

@test "forks=No: skips forked repos" {
	forgejo_cleanup_repos
	migrate_env
	export MIGRATE_FORKS=No

	run_migration
	[ "$status" -eq 0 ]

	# No GitHub fork should have arrived
	[ -z "$(migrated_github_forks)" ]
}

@test "forks=Yes: includes forked repos" {
	forgejo_cleanup_repos
	migrate_env
	export MIGRATE_FORKS=Yes

	run_migration
	# Exit 0 although this account has GitHub-disabled (DMCA) forks: those
	# are skipped, not failed.
	[ "$status" -eq 0 ]

	# At least one GitHub fork should have arrived
	[ -n "$(migrated_github_forks)" ]
}

# ---- MIGRATE_ARCHIVE_STATUS ----

@test "archive status=Yes: archived GitHub repos are archived on Forgejo" {
	forgejo_cleanup_repos
	migrate_env
	export MIGRATE_ARCHIVE_STATUS=Yes

	run_migration
	[ "$status" -eq 0 ]

	# Each migrated repo's archived flag must match GitHub
	while IFS= read -r name; do
		gh_archived=$(curl -sf "https://api.github.com/repos/$GITHUB_USER/$name" | jq -r '.archived // false')
		fj_archived=$(forgejo_repo_field "$name" '.archived')
		[ "$gh_archived" = "$fj_archived" ]
	done < <(forgejo_repo_names)
}

# ---- SORT order ----

@test "sort=pushed desc: repos are migrated in pushed-descending order" {
	forgejo_cleanup_repos
	migrate_env
	export SORT=pushed SORT_DIRECTION=desc

	run_migration
	[ "$status" -eq 0 ]

	# Get the order GitHub returns for pushed+desc
	mapfile -t gh_list < <(curl -sf \
		"https://api.github.com/users/$GITHUB_USER/repos?per_page=100&sort=pushed&direction=desc" \
		| jq -r '.[].name')

	# /user/repos is not in creation order; ids are, so sort by id
	mapfile -t migrated < <(_forgejo_api GET "/user/repos?limit=50" | jq -r 'sort_by(.id) | .[].name')

	# Migrated repos must appear in the same relative order as GitHub's pushed-desc
	prev_idx=-1
	for repo in "${migrated[@]}"; do
		for ((i = 0; i < ${#gh_list[@]}; i++)); do
			if [ "$repo" = "${gh_list[$i]}" ]; then
				[ "$i" -ge "$prev_idx" ]
				prev_idx=$i
				break
			fi
		done
	done
}

# ---- FORCE_SYNC ----

@test "force sync: deletes managed mirrors that no longer exist on GitHub" {
	# A mirror whose source is under GITHUB_USER (so the tool manages it) but
	# whose name has no GitHub counterpart -- what a GitHub deletion leaves.
	source=$(curl -sS --max-time 30 "https://api.github.com/users/$GITHUB_USER/repos?type=owner&per_page=100" |
		jq -r 'first(.[] | select(.fork | not)) | .html_url')
	forgejo_create_repo "force-sync-test-repo-not-on-github" false "test" "$source"
	forgejo_repo_exists "force-sync-test-repo-not-on-github"

	migrate_env
	export FORCE_SYNC=Yes

	run_migration
	[ "$status" -eq 0 ]

	! forgejo_repo_exists "force-sync-test-repo-not-on-github"
}

@test "force sync: never deletes mirrors of another account's repos" {
	forgejo_cleanup_repos
	forgejo_create_repo "not-managed-by-this-tool" false "test" # octocat/Hello-World
	migrate_env
	export FORCE_SYNC=Yes

	run_migration
	[ "$status" -eq 0 ]

	forgejo_repo_exists "not-managed-by-this-tool"
}

# ---- MIGRATE_ITEMS and description ----

@test "items: a clone brings issues and the description across" {
	forgejo_cleanup_repos
	migrate_env
	export STRATEGY=clone MIGRATE_ITEMS=issues,pull_requests,labels,milestones,releases,wiki
	run_migration
	[ "$status" -eq 0 ]

	gh=$(curl -sS --max-time 30 "https://api.github.com/users/$GITHUB_USER/repos?type=owner&per_page=100")
	# Description: every migrated repo matches GitHub.
	while IFS=$'\t' read -r name desc; do
		[ "$(forgejo_repo_field "$name" '.description')" = "$desc" ]
	done < <(jq -r '.[] | select((.fork or .disabled or .description == null) | not) | [.name, .description] | @tsv' <<<"$gh")

	# Issues: the repo with the most open issues/PRs on GitHub has some on Forgejo.
	busiest=$(jq -r '[.[] | select((.fork or .disabled) | not)] | max_by(.open_issues_count) | select(.open_issues_count > 0) | .name' <<<"$gh")
	if [ -n "$busiest" ]; then
		forgejo_load_env
		[ "$(_forgejo_api GET "/repos/$FORGEJO_USER/$busiest/issues?state=all&limit=50" | jq 'length')" -gt 0 ]
	fi
}
