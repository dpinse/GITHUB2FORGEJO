#!/bin/bash
# This script migrates a GitHub user's repositories to a Forgejo instance.
# It requires curl and jq to be installed.
# Environment variables (if not provided, you will be prompted):
#   GITHUB_USER: The GitHub username.
#   GITHUB_IS_ORG: Whether the GitHub user is an organization (Yes/No).
#   GITHUB_TOKEN: An access token for private GitHub repositories (optional).
#   FORGEJO_URL: The Forgejo instance URL (include the protocol, e.g. https://forgejo.example.com).
#   FORGEJO_USER: The Forgejo user/organization to migrate to.
#   FORGEJO_TOKEN: A Forgejo access token.
#   STRATEGY: Either "mirror" or "clone". "mirror" will create a mirror, "clone" will only clone once.
#   MIRROR_DIRECTION: When STRATEGY=mirror, direction of sync: "pull" (GitHub→Forgejo, default) or "push" (Forgejo→GitHub).
#   PUSH_MIRROR_INTERVAL: How often push mirrors sync (default: "8h"). Only used when MIRROR_DIRECTION=push.
#   PUSH_MIRROR_SYNC_ON_COMMIT: Push mirrors sync immediately on commit (Yes/No, default: Yes). Only when MIRROR_DIRECTION=push.
#   FORCE_SYNC: Whether to delete repositories on Forgejo that no longer exist on GitHub.
#              Answer Yes (to delete) or No.
#   VISIBILITY: Which repositories to migrate by visibility: "private", "public", or "both" (default).
#   MAX_REMOTE_REFS: Skip repositories advertising more than this many refs (default: 10000, 0 disables).
#                    Guards against heavily forked repos whose refs/pull/* set stalls the migration.
#                    Requires git; the check disables itself if git is missing.
#   SORT: Sort repositories by "created", "updated", "pushed", or "full_name" (default: "pushed").
#   SORT_DIRECTION: Sort direction, "asc" or "desc" (default: "desc").
#   REPAIR_MIRRORS: Repair broken mirrors with the current GITHUB_TOKEN (Yes/No, default: No).
#   MIGRATE_ITEMS: Optional comma-separated extras: issues, pull_requests, releases, wiki, lfs,
#                  labels, milestones (never prompted for). Pull mirrors carry only wiki and lfs.
#   NOTIFY_URL: Optional. Gets a plain-text POST when a pass exits non-zero (never prompted for).

# Define some color codes for output.
red=$(tput setaf 1)
green=$(tput setaf 2)
yellow=$(tput setaf 3)
blue=$(tput setaf 4)
cyan=$(tput setaf 6)
purple=$(tput setaf 5)
white=$(tput setaf 7)
reset=$(tput sgr0)

# Additional check to verify commands are installed as described in the documentation.
command_exists() {
	if command -v "$1" >/dev/null 2>&1; then
		printf "%sChecking Prerequisite: %s is: Installed!\n" "$green" "$1"
	else
		printf "${yellow}%b$1 is not installed...%b\n"
		exit 1
	fi
}

# Function: Wraps curl to validate exit code and non-empty response.
# Parameters:
#   $@ - All arguments are passed to curl
# Output: curl stdout (response body)
# Returns 0 on success (prints response to stdout), 1 on failure. Caller prints error message.
safe_curl() {
	local response
	local curl_exit_code

	# Total-time caps are per call (github_curl, forgejo_curl): the migrate
	# POST legitimately runs for many minutes. A stalled *connection* never
	# has an excuse, so that cap lives here.
	response=$(curl -sS --connect-timeout 30 "$@")
	curl_exit_code=$?

	if [ $curl_exit_code -ne 0 ]; then
		return 1
	fi

	if [ -z "$response" ]; then
		return 1
	fi

	echo "$response"
}

# Tokens reach curl through a file descriptor, never argv: argv is readable by
# every local user via ps. Request bodies carrying tokens go in on stdin
# (--data-binary @-) for the same reason.
github_curl() {
	if [ -n "$GITHUB_TOKEN" ]; then
		safe_curl --max-time 60 -H @<(printf 'Authorization: token %s\n' "$GITHUB_TOKEN") "$@"
	else
		safe_curl --max-time 60 "$@"
	fi
}

# Capped at 120s; pass --max-time 0 to lift the cap. The migrate POST needs
# that: it stays silent while Forgejo clones, for up to [git.timeout] MIGRATE.
forgejo_curl() {
	safe_curl --max-time 120 -H @<(printf 'Authorization: token %s\n' "$FORGEJO_TOKEN") "$@"
}

# Function: DELETE a Forgejo API path. Returns 0 only on a 2xx status: a
# successful DELETE has an empty body, which safe_curl alone counts as failure.
# On failure, delete_error says why (e.g. the token lacks the write:user scope).
forgejo_delete() {
	local out code
	delete_error="network error"
	out=$(forgejo_curl -w $'\n%{http_code}' -X DELETE "$FORGEJO_URL/api/v1/$1") || return 1
	code=${out##*$'\n'}
	[ "$code" -ge 200 ] 2>/dev/null && [ "$code" -lt 300 ] && return 0
	delete_error="HTTP $code: $(jq -r '.message // empty' <<<"${out%$'\n'*}" 2>/dev/null)"
	return 1
}

# Function: add a push mirror from a Forgejo repo to its GitHub repo, using the
# current GITHUB_TOKEN. Prints the outcome; returns 1 on failure.
# Parameters: $1 - Forgejo full_name, $2 - GitHub repo URL
add_push_mirror() {
	local payload response error
	payload=$(jq -n \
		--arg remote_address "$2" \
		--arg remote_username "$GITHUB_USER" \
		--arg interval "$PUSH_MIRROR_INTERVAL" \
		--argjson sync_on_commit "$PUSH_MIRROR_SYNC_ON_COMMIT" \
		'{remote_address: $remote_address, remote_username: $remote_username, remote_password: env.GITHUB_TOKEN, interval: $interval, sync_on_commit: $sync_on_commit}')
	if ! response=$(forgejo_curl -H "Content-Type: application/json" --data-binary @- "$FORGEJO_URL/api/v1/repos/$1/push_mirrors" <<<"$payload"); then
		echo -e " ${red}Push mirror request failed.${reset}"
		return 1
	fi
	error=$(echo "$response" | jq -r '.message // empty')
	if [ -n "$error" ]; then
		echo -e " ${red}Error: $error${reset}"
		return 1
	fi
	echo -e " ${green}Done!${reset}"
}

# Function: list the Forgejo repos this tool manages: owned by FORGEJO_USER and
# migrated from GITHUB_USER's GitHub account. Nothing else on the instance is
# ever touched -- /user/repos also returns other orgs' repos and mirrors of
# non-GitHub sources. Output: a JSON array. Returns 1 if Forgejo can't be listed.
forgejo_managed_repos() {
	local page batch all="[]"
	# Stop on an empty page rather than trusting the page size: the instance's
	# MAX_RESPONSE_ITEMS may be smaller than the limit asked for.
	for ((page = 1; page <= 1000; page++)); do
		batch=$(forgejo_curl "$FORGEJO_URL/api/v1/user/repos?limit=50&page=$page") || return 1
		if ! jq -e 'type == "array"' >/dev/null <<<"$batch"; then
			# e.g. a token without the read:user scope /user/repos requires.
			echo -e "${red}Forgejo refused to list repositories: $(jq -r '.message // .' <<<"$batch" 2>/dev/null || echo "$batch")${reset}" >&2
			return 1
		fi
		[ "$(jq length <<<"$batch")" -eq 0 ] && break
		all=$(jq -s add <<<"$all $batch")
	done
	jq --arg owner "$FORGEJO_USER" --arg src "https://github.com/$GITHUB_USER/" '[.[] |
		select((.owner.login | ascii_downcase) == ($owner | ascii_downcase)) |
		select(.original_url // "" | ascii_downcase | startswith($src | ascii_downcase))]' <<<"$all"
}

command_exists bash
command_exists curl
command_exists jq

# git is only used for the MAX_REMOTE_REFS pre-flight check below, so it is
# optional: without it the check simply turns itself off.
if command -v git >/dev/null 2>&1; then
	git_available=true
else
	git_available=false
fi

# Function: if the passed variable is empty, prompt the user.
# The function trims white space from the input.
# Two display strings are provided:
#   prompt_msg: The prompt to display (this can include color codes)
#   default_value: A plain default value that will be used if the user enters nothing.
#   is_secret: (Optional) If set to true/yes, the input will be hidden and the output masked.
or_default() {
	local current_val="$1"
	local prompt_msg="$2"
	local default_value="$3"
	local is_secret="$4"
	local input_val

	# Normalize is_secret
	if [[ "$is_secret" =~ ^[Yy] ]]; then
		is_secret=true
	else
		is_secret=false
	fi

	# If the variable is already set, notify the user and return that value.
	if [ -n "$current_val" ]; then
		local display_val="$current_val"
		if [ "$is_secret" = true ]; then
			if [ ${#current_val} -gt 5 ]; then
				display_val="...${current_val: -5}"
			else
				display_val="*****"
			fi
		fi
		printf "%b found in environment, using: %s%b\n" "${cyan}${prompt_msg}" "$display_val" "${reset}" >&2
		echo "$current_val"
		return
	fi

	# Prompt the user.
	if [ "$is_secret" = true ]; then
		# Silent input for secrets
		printf "%s " "$prompt_msg" >&2
		read -r -s input_val
		echo "" >&2 # Newline after silent input
	else
		read -r -p "$prompt_msg " input_val
	fi

	# Trim any extraneous whitespace.
	input_val="$(echo "$input_val" | xargs)"

	if [ -z "$input_val" ] && [ -n "$default_value" ]; then
		input_val="$default_value"
		local display_default="$default_value"
		if [ "$is_secret" = true ]; then
			if [ ${#default_value} -gt 5 ]; then
				display_default="...${default_value: -5}"
			else
				display_default="*****"
			fi
		fi
		printf "%bNo input provided. Using default: %s%b\n" "${cyan}" "$display_default" "${reset}" >&2
	fi

	echo "$input_val"
}

# Get configuration from the environment or via prompt.
GITHUB_USER=$(or_default "$GITHUB_USER" "${red}GitHub username:${reset}" "")
if [ -z "$GITHUB_USER" ]; then
	echo -e "${red}Error: GITHUB_USER is required.${reset}" >&2
	exit 1
fi

# Auto-detect GITHUB_IS_ORG if not provided
if [ -z "$GITHUB_IS_ORG" ]; then
	echo -ne "${cyan}Checking account type for $GITHUB_USER...${reset}"
	# github_curl sends the token if available, which avoids rate limits.
	api_response=$(github_curl "https://api.github.com/users/$GITHUB_USER") || {
		echo -e " ${red}Failed to reach GitHub API. Check network connectivity.${reset}" >&2
		exit 1
	}
	account_type=$(echo "$api_response" | jq -r '.type')

	if [[ "$account_type" == "Organization" ]]; then
		GITHUB_IS_ORG=true
		echo -e " ${green}Organization detected.${reset}"
	else
		GITHUB_IS_ORG=false
		echo -e " ${green}User detected.${reset}"
	fi
else
	printf "%b found in environment, using: %s%b\n" "${cyan}Is the GitHub user an organization? (Yes/No):${reset}" "$GITHUB_IS_ORG" "${reset}" >&2
	# Clean up user input if provided manually
	GITHUB_IS_ORG="$(echo "$GITHUB_IS_ORG" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"
	if [[ "$GITHUB_IS_ORG" =~ ^y(es)?$ ]] || [[ "$GITHUB_IS_ORG" == "true" ]]; then
		GITHUB_IS_ORG=true
	else
		GITHUB_IS_ORG=false
	fi
fi

GITHUB_TOKEN=$(or_default "$GITHUB_TOKEN" "${red}GitHub access token (optional, only used for private repositories):${reset}" "" "yes")
# Exported so jq can read it as env.GITHUB_TOKEN instead of taking it in argv.
export GITHUB_TOKEN
FORGEJO_URL=$(or_default "$FORGEJO_URL" "${green}Forgejo instance URL (with https://):${reset}" "")
# Remove any trailing slash.
FORGEJO_URL="${FORGEJO_URL%/}"
FORGEJO_USER=$(or_default "$FORGEJO_USER" "${green}Forgejo username or organization to migrate to:${reset}" "")
FORGEJO_TOKEN=$(or_default "$FORGEJO_TOKEN" "${green}Forgejo access token:${reset}" "" "yes")
STRATEGY=$(or_default "$STRATEGY" "${cyan}Strategy (mirror/clone):${reset}" "mirror")

# Convert STRATEGY to lowercase so input variations are handled.
STRATEGY="$(echo "$STRATEGY" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"

# Validate STRATEGY input.
if [[ "$STRATEGY" != "mirror" && "$STRATEGY" != "clone" ]]; then
	echo -e "${red}Error: Strategy must be either 'mirror' or 'clone'.${reset}" >&2
	exit 1
fi

# Get the MIRROR_DIRECTION setting from the environment or via prompt.
MIRROR_DIRECTION=$(or_default "$MIRROR_DIRECTION" "${cyan}Mirror direction (pull/push):${reset}" "pull")

# Convert MIRROR_DIRECTION to lowercase.
MIRROR_DIRECTION="$(echo "$MIRROR_DIRECTION" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"

# Validate MIRROR_DIRECTION input.
if [[ "$MIRROR_DIRECTION" != "pull" && "$MIRROR_DIRECTION" != "push" ]]; then
	echo -e "${red}Error: MIRROR_DIRECTION must be either 'pull' or 'push'.${reset}" >&2
	exit 1
fi

# MIRROR_DIRECTION only applies when STRATEGY=mirror.
if [[ "$STRATEGY" != "mirror" && "$MIRROR_DIRECTION" != "pull" ]]; then
	echo -e "${yellow}Note: MIRROR_DIRECTION is ignored when STRATEGY is not 'mirror'.${reset}"
fi

# MIRROR_DIRECTION=push requires a GitHub token to push back to GitHub.
if [[ "$STRATEGY" == "mirror" && "$MIRROR_DIRECTION" == "push" && -z "$GITHUB_TOKEN" ]]; then
	echo -e "${red}Error: MIRROR_DIRECTION=push requires GITHUB_TOKEN to push back to GitHub.${reset}" >&2
	exit 1
fi

# Get the PUSH_MIRROR_INTERVAL setting (only relevant for push mirrors).
PUSH_MIRROR_INTERVAL=$(or_default "$PUSH_MIRROR_INTERVAL" "${cyan}Push mirror sync interval (e.g. 8h, 1h, 30m):${reset}" "8h")

# Get the PUSH_MIRROR_SYNC_ON_COMMIT setting.
PUSH_MIRROR_SYNC_ON_COMMIT=$(or_default "$PUSH_MIRROR_SYNC_ON_COMMIT" "${cyan}Sync push mirror on every commit? (Yes/No):${reset}" "Yes")
PUSH_MIRROR_SYNC_ON_COMMIT="$(echo "$PUSH_MIRROR_SYNC_ON_COMMIT" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"
if [[ "$PUSH_MIRROR_SYNC_ON_COMMIT" =~ ^y(es)?$ ]]; then
	PUSH_MIRROR_SYNC_ON_COMMIT=true
else
	PUSH_MIRROR_SYNC_ON_COMMIT=false
fi
# Get the FORCE_SYNC setting from the environment or via prompt.
FORCE_SYNC=$(or_default "$FORCE_SYNC" "${yellow}Should mirrored repos that don't have a GitHub source anymore be deleted? (Yes/No):${reset}" "No")

# Clean up FORCE_SYNC input by removing newlines and converting to lowercase.
FORCE_SYNC="$(echo "$FORCE_SYNC" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"

# Convert response to a boolean: true if the answer is yes (starting with "y"), false otherwise.
if [[ "$FORCE_SYNC" =~ ^y(es)?$ ]]; then
	FORCE_SYNC=true
else
	FORCE_SYNC=false
fi

# Get the MIGRATE_ARCHIVE_STATUS setting from the environment or via prompt.
MIGRATE_ARCHIVE_STATUS=$(or_default "$MIGRATE_ARCHIVE_STATUS" "${yellow}Should the archive status of repositories be transferred? (Yes/No):${reset}" "Yes")

# Clean up MIGRATE_ARCHIVE_STATUS input.
MIGRATE_ARCHIVE_STATUS="$(echo "$MIGRATE_ARCHIVE_STATUS" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"

if [[ "$MIGRATE_ARCHIVE_STATUS" =~ ^y(es)?$ ]]; then
	MIGRATE_ARCHIVE_STATUS=true
else
	MIGRATE_ARCHIVE_STATUS=false
fi

# Get the MIGRATE_FORKS setting from the environment or via prompt.
MIGRATE_FORKS=$(or_default "$MIGRATE_FORKS" "${yellow}Should fork repositories be migrated? (Yes/No):${reset}" "Yes")

# Clean up MIGRATE_FORKS input.
MIGRATE_FORKS="$(echo "$MIGRATE_FORKS" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"

if [[ "$MIGRATE_FORKS" =~ ^y(es)?$ ]]; then
	MIGRATE_FORKS=true
else
	MIGRATE_FORKS=false
fi

# Get the MAX_REMOTE_REFS setting from the environment or via prompt.
MAX_REMOTE_REFS=$(or_default "$MAX_REMOTE_REFS" "${yellow}Skip repositories advertising more refs than this (0 disables the check):${reset}" "10000")

# Clean up MAX_REMOTE_REFS input.
MAX_REMOTE_REFS="$(echo "$MAX_REMOTE_REFS" | tr -d '\n' | xargs)"

if ! [[ "$MAX_REMOTE_REFS" =~ ^[0-9]+$ ]]; then
	echo -e "${red}Error: MAX_REMOTE_REFS must be a non-negative integer.${reset}" >&2
	exit 1
fi

# The check needs git. Fail open rather than refusing to migrate.
if [ "$MAX_REMOTE_REFS" -gt 0 ] && [ "$git_available" = false ]; then
	echo -e "${yellow}Note: git is not installed, so the MAX_REMOTE_REFS check is disabled.${reset}"
	MAX_REMOTE_REFS=0
fi

# MIGRATE_ITEMS: what to bring across besides git data. Optional, so read from
# the environment only rather than adding another prompt. Becomes a JSON object
# merged into every migrate payload.
migrate_items="{}"
if [ -n "$MIGRATE_ITEMS" ]; then
	for item in $(echo "$MIGRATE_ITEMS" | tr '[:upper:],' '[:lower:] '); do
		case "$item" in
		issues | pull_requests | releases | wiki | lfs | labels | milestones) ;;
		*)
			echo -e "${red}Error: MIGRATE_ITEMS: unknown item '$item'. Use issues, pull_requests, releases, wiki, lfs, labels, milestones.${reset}" >&2
			exit 1
			;;
		esac
		# Forgejo silently drops everything but wiki and lfs on a pull mirror
		# (routers/api/v1/repo/migrate.go), so say so rather than pretend.
		if [[ "$STRATEGY" == "mirror" && "$MIRROR_DIRECTION" == "pull" && "$item" != "wiki" && "$item" != "lfs" ]]; then
			echo -e "${yellow}Note: MIGRATE_ITEMS: '$item' is ignored for pull mirrors; only wiki and lfs carry over.${reset}"
			continue
		fi
		migrate_items=$(jq -c --arg i "$item" '. + {($i): true}' <<<"$migrate_items")
	done
	# Issues, pull requests and the like come from GitHub's API, not git, and
	# Forgejo only asks that API when told the source is GitHub.
	if [ "$migrate_items" != "{}" ]; then
		migrate_items=$(jq -c '. + {service: "github"}' <<<"$migrate_items")
	fi
fi

# Get the VISIBILITY setting from the environment or via prompt.
VISIBILITY=$(or_default "$VISIBILITY" "${yellow}Which repositories to migrate? (private/public/both):${reset}" "both")

# Clean up VISIBILITY input.
VISIBILITY="$(echo "$VISIBILITY" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"

if [[ "$VISIBILITY" != "private" && "$VISIBILITY" != "public" && "$VISIBILITY" != "both" ]]; then
	echo -e "${red}Error: VISIBILITY must be 'private', 'public', or 'both'.${reset}" >&2
	exit 1
fi

# Get the REPAIR_MIRRORS setting. Repairing a pull mirror deletes and
# re-migrates it (docs/adr/0001), so this is opt-in.
REPAIR_MIRRORS=$(or_default "$REPAIR_MIRRORS" "${yellow}Repair broken mirrors with the current GitHub token? Pull mirrors are re-migrated, losing Forgejo-only data (Yes/No):${reset}" "No")
REPAIR_MIRRORS="$(echo "$REPAIR_MIRRORS" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"
if [[ "$REPAIR_MIRRORS" =~ ^y(es)?$ ]]; then
	REPAIR_MIRRORS=true
else
	REPAIR_MIRRORS=false
fi

# Get the DRY_RUN setting from the environment or via prompt.
DRY_RUN=$(or_default "$DRY_RUN" "${yellow}Preview actions without executing (dry run)? (Yes/No):${reset}" "No")

# Clean up DRY_RUN input.
DRY_RUN="$(echo "$DRY_RUN" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"

if [[ "$DRY_RUN" =~ ^y(es)?$ ]]; then
	DRY_RUN=true
else
	DRY_RUN=false
fi

echo -e "${green}Force sync is set to: ${FORCE_SYNC}${reset}"
echo -e "${green}Migrate archive status is set to: ${MIGRATE_ARCHIVE_STATUS}${reset}"
echo -e "${green}Migrate forks is set to: ${MIGRATE_FORKS}${reset}"
echo -e "${green}Visibility is set to: ${VISIBILITY}${reset}"
echo -e "${green}Max remote refs is set to: ${MAX_REMOTE_REFS}${reset}"
if [ "$migrate_items" != "{}" ]; then
	echo -e "${green}Migrate items is set to: $(jq -r 'del(.service) | keys | join(", ")' <<<"$migrate_items")${reset}"
fi
echo -e "${green}Dry run is set to: ${DRY_RUN}${reset}"
echo -e "${green}Repair mirrors is set to: ${REPAIR_MIRRORS}${reset}"
# The URL itself may carry a secret (an ntfy topic, a ?token=), so never echo it.
if [ -n "$NOTIFY_URL" ]; then
	echo -e "${green}Notifications are set to: on${reset}"
fi
if [[ "$STRATEGY" == "mirror" ]]; then
	echo -e "${green}Mirror direction is set to: ${MIRROR_DIRECTION}${reset}"
	if [[ "$MIRROR_DIRECTION" == "push" ]]; then
		echo -e "${green}Push mirror interval is set to: ${PUSH_MIRROR_INTERVAL}${reset}"
		echo -e "${green}Push mirror sync on commit is set to: ${PUSH_MIRROR_SYNC_ON_COMMIT}${reset}"
	fi
fi

# Get the SORT setting from the environment or via prompt.
SORT=$(or_default "$SORT" "${yellow}Sort repositories by (created/updated/pushed/full_name):${reset}" "pushed")

# Clean up SORT input.
SORT="$(echo "$SORT" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"

if [[ "$SORT" != "created" && "$SORT" != "updated" && "$SORT" != "pushed" && "$SORT" != "full_name" ]]; then
	echo -e "${red}Error: SORT must be 'created', 'updated', 'pushed', or 'full_name'.${reset}" >&2
	exit 1
fi

# Get the SORT_DIRECTION setting from the environment or via prompt.
SORT_DIRECTION=$(or_default "$SORT_DIRECTION" "${yellow}Sort direction (asc/desc):${reset}" "desc")

# Clean up SORT_DIRECTION input.
SORT_DIRECTION="$(echo "$SORT_DIRECTION" | tr -d '\n' | tr '[:upper:]' '[:lower:]')"

if [[ "$SORT_DIRECTION" != "asc" && "$SORT_DIRECTION" != "desc" ]]; then
	echo -e "${red}Error: SORT_DIRECTION must be 'asc' or 'desc'.${reset}" >&2
	exit 1
fi

echo -e "${green}Sort is set to: ${SORT} (${SORT_DIRECTION})${reset}"

# Notify on any non-zero exit from here on -- early ones too, such as GitHub
# rejecting the token, which is the alert that matters most. Never in a dry run.
# notify_detail is filled in by the report; an early exit leaves it empty.
notify_detail=""
notify_on_failure() {
	local status=$?
	if [ "$status" -eq 0 ] || [ -z "$NOTIFY_URL" ] || $DRY_RUN; then
		return
	fi
	# The URL reaches curl through a config file descriptor, never argv.
	if ! safe_curl --max-time 30 -K <(printf 'url = "%s"\n' "$NOTIFY_URL") -H "Title: GitHub2Forgejo pass failed" \
		--data-binary @- >/dev/null <<<"GitHub2Forgejo: the pass for github.com/$GITHUB_USER -> $FORGEJO_URL exited $status.
${notify_detail:-It stopped early; see the log.}"; then
		echo -e "${yellow}Could not send the notification to NOTIFY_URL.${reset}" >&2
	fi
}
trap notify_on_failure EXIT

if $DRY_RUN; then
	echo -e "${cyan}=== DRY RUN MODE ===${reset}"
	echo -e "${cyan}No changes will be made. Previewing actions only.${reset}"
fi

# -------------------------
# 1. Fetch GitHub Repositories via API (paginated)
# -------------------------
all_repos="[]" # will hold a JSON array of repos
page=1

# Determine API endpoint and headers once
repo_base_url="https://api.github.com/users/$GITHUB_USER/repos"

# Use authenticated user endpoint if token exists (and not overridden by Org)
if [ -n "$GITHUB_TOKEN" ]; then
	repo_base_url="https://api.github.com/user/repos"
fi

# If Organization, force Org endpoint
if $GITHUB_IS_ORG; then
	repo_base_url="https://api.github.com/orgs/$GITHUB_USER/repos"
fi

# Build the visibility query parameter for the GitHub API.
# The API supports type=public, type=private, or type=all on repo listing endpoints.
visibility_param=""
if [[ "$VISIBILITY" == "public" ]]; then
	visibility_param="&type=public"
elif [[ "$VISIBILITY" == "private" ]]; then
	visibility_param="&type=private"
fi

while true; do
	response=$(github_curl "${repo_base_url}?per_page=100&page=${page}${visibility_param}&sort=${SORT}&direction=${SORT_DIRECTION}") || {
		echo -e "${red}Failed to fetch GitHub repositories. Check network connectivity.${reset}" >&2
		exit 1
	}

	# Check for API error messages
	if echo "$response" | jq -e 'if type == "object" and .message then true else false end' >/dev/null; then
		err_msg=$(echo "$response" | jq -r '.message')
		echo -e "${red}GitHub API Error: $err_msg${reset}" >&2
		exit 1
	fi

	# Get total count of repos returned by the API (before filtering).
	total_count=$(echo "$response" | jq 'if type == "array" then length else 0 end')

	# If the API returned no repos at all, we're done paginating.
	if [ "$total_count" -eq 0 ]; then
		break
	fi

	# Filter repos so that only those whose owner.login matches GITHUB_USER are selected.
	filtered=$(echo "$response" | jq --arg gu "$GITHUB_USER" 'if type == "array" then [.[] | select(.owner.login == $gu)] else [] end')
	filtered_count=$(echo "$filtered" | jq 'length')

	# Merge matching repos with the existing JSON array (if any matched).
	if [ "$filtered_count" -gt 0 ]; then
		all_repos=$(echo "$all_repos" "$filtered" | jq -s 'add')
	fi

	# If we received less than 100 repos from the API, we've reached the last page.
	if [ "$total_count" -lt 100 ]; then
		break
	fi
	page=$((page + 1))
done

repo_count=$(echo "$all_repos" | jq 'length')
if [ "$repo_count" -eq 0 ]; then
	echo "No repositories found for user $GITHUB_USER."
	exit 0
fi

# Counts everything that went wrong in this pass; non-zero makes the exit code 1.
failures=0

# -------------------------
# 2. Follow GitHub renames.
# -------------------------
# Matching is by name, so a repo renamed on GitHub would arrive as a new repo
# beside the old one. GitHub still answers the old name, redirecting to the
# repo's current one, so a managed repo whose name has left GitHub's list is
# renamed on Forgejo to match. Nothing needs storing. A repo moved to another
# owner is not followed: it is gone from this account. Git fetches through the
# old URL keep working, since GitHub redirects those too.
if ! managed=$(forgejo_managed_repos); then
	echo -e "${red}Failed to list Forgejo repositories; skipping rename detection.${reset}"
	failures=$((failures + 1))
	managed="[]"
fi
github_repo_names=$(echo "$all_repos" | jq -r '.[].name')
while read -r old_name <&3; do
	if grep -Fxq "$old_name" <<<"$github_repo_names"; then
		continue
	fi
	new_name=$(github_curl -L "https://api.github.com/repos/$GITHUB_USER/$old_name" |
		jq -r --arg u "$GITHUB_USER" 'select((.owner.login // "" | ascii_downcase) == ($u | ascii_downcase)) | .name // empty' 2>/dev/null)
	# Only follow a rename to a repo this pass is about to migrate.
	if [ -z "$new_name" ] || [ "$new_name" = "$old_name" ] || ! grep -Fxq "$new_name" <<<"$github_repo_names"; then
		continue
	fi
	if jq -e --arg n "$new_name" 'any(.[]; .name == $n)' <<<"$managed" >/dev/null; then
		echo -e "${yellow}Not renaming $FORGEJO_USER/$old_name to $new_name: Forgejo already has both.${reset}"
		continue
	fi
	if $DRY_RUN; then
		echo -e "${cyan}[DRY RUN] Would rename $FORGEJO_USER/$old_name to $new_name (renamed on GitHub)${reset}"
		continue
	fi
	echo -ne "${blue}Renaming ${white}$FORGEJO_USER/$old_name${blue} to ${white}$new_name${blue} (renamed on GitHub)...${reset}"
	if ! response=$(forgejo_curl -X PATCH -H "Content-Type: application/json" -d "$(jq -nc --arg n "$new_name" '{name: $n}')" \
		"$FORGEJO_URL/api/v1/repos/$FORGEJO_USER/$old_name") || [ -n "$(jq -r '.message // empty' <<<"$response")" ]; then
		echo -e " ${red}Failed: $(jq -r '.message // "request failed"' <<<"$response" 2>/dev/null)${reset}"
		failures=$((failures + 1))
	else
		echo -e " ${green}Done.${reset}"
	fi
done 3< <(jq -r '.[].name | select(endswith(".repair") | not)' <<<"$managed")

# -------------------------
# 3. Migrate each GitHub repository to Forgejo.
# -------------------------

# Process each GitHub repo. Reading from fd 3 rather than a pipe keeps the loop
# in this shell, so $failures survives it, and nothing inside can eat its input.
while read -r repo <&3; do
	repo_name=$(echo "$repo" | jq -r '.name')
	html_url=$(echo "$repo" | jq -r '.html_url')
	private_flag=$(echo "$repo" | jq -r '.private')
	archived_flag=$(echo "$repo" | jq -r '.archived')
	full_name=$(echo "$repo" | jq -r '.full_name')
	fork_flag=$(echo "$repo" | jq -r '.fork')

	# Skip forked repos if MIGRATE_FORKS is false
	if [ "$fork_flag" = "true" ] && [ "$MIGRATE_FORKS" = false ]; then
		echo -e "${yellow}Skipping fork: ${white}$repo_name${reset}"
		continue
	fi

	# GitHub-disabled repos (e.g. DMCA takedowns) can never be cloned. Not a
	# failure, or every scheduled pass would fail forever. They stay in the
	# GitHub name list, so prune keeps any copy Forgejo already has.
	if [ "$(echo "$repo" | jq -r '.disabled // false')" = "true" ]; then
		echo -e "${yellow}Skipping ${white}$repo_name${yellow}: disabled by GitHub.${reset}"
		continue
	fi

	# Pre-flight ref count. A heavily forked repository advertises one ref per
	# pull request ever opened against it, and Forgejo's migration negotiates
	# every advertised ref — so such a repo stalls until Forgejo's
	# [git.timeout] MIGRATE expires, even when its actual content is tiny
	# (octocat/Spoon-Knife: 61,940 refs, 132 KB of objects). Counting refs first
	# separates that case from a legitimately large repo, which has many objects
	# but few refs. Fails open: if the count can't be taken, migrate anyway.
	if [ "$MAX_REMOTE_REFS" -gt 0 ]; then
		# Authenticate when possible: private repos need it, and it avoids rate
		# limits. The header goes in through the environment, not the URL, so
		# the token stays out of argv. An empty key count sends no header.
		git_auth_count=0 git_auth_header=""
		if [ -n "$GITHUB_TOKEN" ]; then
			git_auth_count=1
			git_auth_header="Authorization: Basic $(printf 'x-access-token:%s' "$GITHUB_TOKEN" | base64 | tr -d '\n')"
		fi
		# GIT_TERMINAL_PROMPT=0 and an empty credential helper keep git from
		# blocking on an interactive password prompt; timeout bounds a stall.
		ref_count=$(GIT_CONFIG_COUNT=$git_auth_count GIT_CONFIG_KEY_0=http.extraHeader \
			GIT_CONFIG_VALUE_0="$git_auth_header" GIT_TERMINAL_PROMPT=0 \
			timeout 120 git -c credential.helper= ls-remote --refs "$html_url" 2>/dev/null |
			wc -l | tr -d '[:space:]')
		if [ -n "$ref_count" ] && [ "$ref_count" -gt "$MAX_REMOTE_REFS" ]; then
			echo -e "${yellow}Skipping ${white}$repo_name${yellow}: advertises ${ref_count} refs, over MAX_REMOTE_REFS=${MAX_REMOTE_REFS}.${reset}"
			continue
		fi
	fi

	# Prepare status message.
	# Capitalize the strategy for display.
	strategy_display="$(tr '[:lower:]' '[:upper:]' <<<"${STRATEGY:0:1}")${STRATEGY:1}"
	if [ "$private_flag" = "true" ]; then
		access_type="${red}private${reset}"
	else
		access_type="${green}public${reset}"
	fi
	echo -ne "${blue}${strategy_display}ing ${access_type} repository ${purple}$html_url${blue} to ${white}$FORGEJO_URL/$FORGEJO_USER/$repo_name${blue}...${reset}"

	# Determine which clone address to use.
	if [ "$private_flag" = "true" ]; then
		if [ -z "$GITHUB_TOKEN" ]; then
			echo -e " ${red}Error: Private repo but no GitHub token provided!${reset}"
			failures=$((failures + 1))
			continue
		fi
	fi
	# Always use the standard URL; authentication is passed via auth_token in the payload.
	github_repo_url="$html_url"

	# Set mirror flag for the migration API:
	# - STRATEGY=clone: mirror=false (one-time copy)
	# - STRATEGY=mirror + MIRROR_DIRECTION=pull: mirror=true (Forgejo pulls from GitHub)
	# - STRATEGY=mirror + MIRROR_DIRECTION=push: mirror=false (clone first, then add push mirror)
	if [ "$STRATEGY" = "clone" ]; then
		mirror=false
	elif [ "$MIRROR_DIRECTION" = "push" ]; then
		mirror=false
	else
		mirror=true
	fi

	# Build the JSON payload.
	payload=$(jq -n \
		--arg addr "$github_repo_url" \
		--argjson mirror "$mirror" \
		--argjson private "$private_flag" \
		--arg owner "$FORGEJO_USER" \
		--arg repo "$repo_name" \
		--arg desc "$(echo "$repo" | jq -r '.description // ""')" \
		--argjson items "$migrate_items" \
		'{clone_addr: $addr, mirror: $mirror, private: $private, repo_owner: $owner, repo_name: $repo, description: $desc, auth_token: (if env.GITHUB_TOKEN != "" then env.GITHUB_TOKEN else null end)} + $items')

	if ! $DRY_RUN; then
		# Send the POST request to the Forgejo migration endpoint.
		response=$(forgejo_curl --max-time 0 -H "Content-Type: application/json" --data-binary @- "$FORGEJO_URL/api/v1/repos/migrate" <<<"$payload") || {
			echo -e " ${red}Migration request failed.${reset}"
			failures=$((failures + 1))
			continue
		}
		error_message=$(echo "$response" | jq -r '.message // empty')

		success=false
		if [[ "$error_message" == *"already exists"* ]]; then
			echo -e " ${yellow}Already exists!${reset}"
			success=true
		elif [ -n "$error_message" ]; then
			echo -e " ${red}Unknown error: $error_message${reset}"
			failures=$((failures + 1))
		else
			echo -e " ${green}Success!${reset}"
			success=true
		fi
	else
		echo -e "\n${cyan}[DRY RUN] Would migrate: $repo_name${reset}"
		success=true
	fi

	# If migration succeeded (or already existed) and the repo is archived on GitHub,
	# and the user wants to transfer archive status, patch the Forgejo repo.
	if [ "$success" = true ] && [ "$archived_flag" = "true" ] && [ "$MIGRATE_ARCHIVE_STATUS" = true ]; then
		if [ "$mirror" = true ]; then
			echo -e "  ${yellow}Skipping archive status transfer (not supported for pull mirrors).${reset}"
		else
			if ! $DRY_RUN; then
				echo -ne "  ${yellow}Archiving repository on Forgejo...${reset}"
				patch_payload='{"archived": true}'
				if ! patch_response=$(forgejo_curl -X PATCH -H "Content-Type: application/json" -d "$patch_payload" "$FORGEJO_URL/api/v1/repos/$FORGEJO_USER/$repo_name"); then
					echo -e " ${red}Archive request failed.${reset}"
					failures=$((failures + 1))
				else
					patch_error=$(echo "$patch_response" | jq -r '.message // empty')
					if [ -n "$patch_error" ]; then
						echo -e " ${red}Error: $patch_error${reset}"
						failures=$((failures + 1))
					else
						echo -e " ${green}Done!${reset}"
					fi
				fi
			else
				echo -e " ${cyan}[DRY RUN] Would archive: $repo_name${reset}"
			fi
		fi
	fi

	# Set up push mirror if requested (after successful migration or if repo already exists).
	if [ "$success" = true ] && [ "$STRATEGY" = "mirror" ] && [ "$MIRROR_DIRECTION" = "push" ]; then
		if ! $DRY_RUN; then
			echo -ne "  ${yellow}Setting up push mirror to GitHub...${reset}"

			# Forgejo does not deduplicate push mirrors, and "already exists" above
			# sets success=true, so without this every re-run adds another one.
			# If listing fails, skip: a missed mirror is added next run, a duplicate is not removed.
			if ! existing_mirrors=$(forgejo_curl \
				"$FORGEJO_URL/api/v1/repos/$FORGEJO_USER/$repo_name/push_mirrors") ||
				! echo "$existing_mirrors" | jq -e 'type == "array"' >/dev/null; then
				echo -e " ${red}Could not list existing push mirrors; skipping to avoid a duplicate.${reset}"
				failures=$((failures + 1))
				continue
			fi
			# Compare without embedded credentials or a trailing .git.
			if echo "$existing_mirrors" | jq -e --arg want "${github_repo_url%.git}" \
				'any(.[]; (.remote_address // "" | sub("^(?<s>https?://)[^/@]*@"; "\(.s)") | sub("\\.git$"; "")) == $want)' >/dev/null; then
				echo -e " ${green}Already configured.${reset}"
				continue
			fi

			if ! add_push_mirror "$FORGEJO_USER/$repo_name" "$github_repo_url"; then
				failures=$((failures + 1))
			fi
		else
			echo -e " ${cyan}[DRY RUN] Would set up push mirror: $repo_name → $github_repo_url${reset}"
		fi
	fi
done 3< <(jq -c '.[]' <<<"$all_repos")

# Everything below works on managed repos only (see forgejo_managed_repos),
# listed once now that migration has created whatever was missing.
if ! managed=$(forgejo_managed_repos); then
	echo -e "${red}Failed to list Forgejo repositories; skipping the health check and prune.${reset}"
	failures=$((failures + 1))
	managed=""
fi

# -------------------------
# 4. Health check: find broken mirrors.
# -------------------------
# One entry per broken mirror, in parallel arrays. broken_remote is the push
# mirror's remote name, empty for a pull mirror.
broken_repo=() broken_reason=() broken_remote=() broken_address=()

# Pull mirrors. Forgejo records no error for a failed pull sync, and its
# mirror_updated advances even on failure, so the only honest signal is the
# content: the default branch is behind GitHub's although GitHub's last push is
# older than two sync intervals. Repos pushed more recently cannot be judged
# yet. A mirror with periodic sync disabled (interval 0) is never checked.
# Output per candidate: full_name, GitHub name, default branch.
# --slurpfile, not --argjson: one argv string is capped at 128 KB.
pull_candidates=$(jq -r --slurpfile gh <(echo "$all_repos") '
	($gh[0] | map({key: .name, value: .}) | from_entries) as $by_name |
	.[] | select(.mirror) | . as $fj | $by_name[$fj.name] // empty | . as $g |
	($fj.mirror_interval // "0s" | capture("^((?<h>[0-9]+)h)?((?<m>[0-9]+)m)?((?<s>[0-9.]+)s)?$") // {}) as $d |
	(($d.h // "0" | tonumber) * 3600 + ($d.m // "0" | tonumber) * 60 + ($d.s // "0" | tonumber)) as $interval |
	select($interval > 0 and ($g.pushed_at // null) != null) |
	select(now - ($g.pushed_at | fromdateiso8601) > 2 * $interval) |
	[$fj.full_name, $g.name, $g.default_branch] | @tsv' <<<"${managed:-[]}")

while IFS=$'\t' read -r full_name gh_name branch <&3; do
	[ -n "$full_name" ] || continue
	# An empty GitHub repo has no commits to compare; nothing can be behind.
	gh_sha=$(github_curl "https://api.github.com/repos/$GITHUB_USER/$gh_name/commits/$branch" | jq -r '.sha // empty' 2>/dev/null)
	if [ -z "$gh_sha" ]; then
		continue
	fi
	fj_sha=$(forgejo_curl "$FORGEJO_URL/api/v1/repos/$full_name/branches/$branch" | jq -r '.commit.id // empty' 2>/dev/null)
	if [ "$fj_sha" != "$gh_sha" ]; then
		broken_repo+=("$full_name") broken_remote+=("") broken_address+=("")
		broken_reason+=("pull mirror: '$branch' is behind GitHub (Forgejo ${fj_sha:-nothing}, GitHub $gh_sha)")
	fi
done 3< <(echo "$pull_candidates")

# Push mirrors: Forgejo does record their errors.
while read -r full_name <&3; do
	if ! push_mirrors=$(forgejo_curl "$FORGEJO_URL/api/v1/repos/$full_name/push_mirrors") ||
		! jq -e 'type == "array"' >/dev/null <<<"$push_mirrors"; then
		echo -e "${red}Could not list push mirrors of $full_name.${reset}"
		failures=$((failures + 1))
		continue
	fi
	while IFS=$'\t' read -r remote_name remote_address last_error <&4; do
		[ -n "$remote_name" ] || continue
		broken_repo+=("$full_name") broken_remote+=("$remote_name") broken_address+=("$remote_address")
		broken_reason+=("push mirror $remote_name: $last_error")
	done 4< <(jq -r '.[] | select((.last_error // "") != "") | [.remote_name, .remote_address, (.last_error | gsub("[\t\n]"; " "))] | @tsv' <<<"$push_mirrors")
done 3< <(jq -r '.[] | select(.mirror | not) | .full_name' <<<"${managed:-[]}")

# -------------------------
# 5. (Optional) Repair broken mirrors with the current GitHub token.
# -------------------------
# See docs/adr/0001. Forgejo has no API to change a pull mirror's credential,
# so a pull mirror is re-migrated: into <name>.repair first, and the broken one
# is deleted only once that copy exists -- a failed repair never loses the repo.
# Push mirrors are deleted and re-added. Either way the current token must be
# able to read the repo on GitHub, or the token is the problem and is reported.
repair_pull_mirror() {
	local full_name="$1" name="${1#*/}" fj gh payload response tmp
	tmp="$name.repair"
	fj=$(jq -c --arg n "$name" '.[] | select(.name == $n)' <<<"$managed")
	gh=$(jq -c --arg n "$name" '.[] | select(.name == $n)' <<<"$all_repos")
	# A leftover from an earlier failed repair; it is ours and stale.
	forgejo_delete "repos/$FORGEJO_USER/$tmp" || true
	payload=$(jq -n --argjson fj "$fj" --argjson gh "$gh" --arg owner "$FORGEJO_USER" --arg tmp "$tmp" --argjson items "$migrate_items" '{
		clone_addr: $gh.html_url, mirror: true, private: $fj.private, repo_owner: $owner,
		repo_name: $tmp, mirror_interval: $fj.mirror_interval, description: ($fj.description // ""),
		auth_token: (if env.GITHUB_TOKEN != "" then env.GITHUB_TOKEN else null end)} + $items')
	echo -ne "  ${blue}Re-migrating into ${white}$tmp${blue}...${reset}"
	if ! response=$(forgejo_curl --max-time 0 -H "Content-Type: application/json" --data-binary @- "$FORGEJO_URL/api/v1/repos/migrate" <<<"$payload") ||
		[ -n "$(jq -r '.message // empty' <<<"$response")" ]; then
		echo -e " ${red}Failed: $(jq -r '.message // "request failed"' <<<"$response" 2>/dev/null). The broken mirror is untouched.${reset}"
		forgejo_delete "repos/$FORGEJO_USER/$tmp" || true
		return 1
	fi
	echo -e " ${green}Done.${reset}"
	echo -ne "  ${blue}Swapping it into place...${reset}"
	if ! forgejo_delete "repos/$full_name"; then
		echo -e " ${red}Could not delete the broken mirror ($delete_error); removing the new copy instead.${reset}"
		forgejo_delete "repos/$FORGEJO_USER/$tmp" ||
			echo -e "  ${red}That failed too; delete $FORGEJO_URL/$FORGEJO_USER/$tmp by hand.${reset}"
		return 1
	fi
	if ! response=$(forgejo_curl -X PATCH -H "Content-Type: application/json" -d "$(jq -nc --arg n "$name" '{name: $n}')" \
		"$FORGEJO_URL/api/v1/repos/$FORGEJO_USER/$tmp") || [ -n "$(jq -r '.message // empty' <<<"$response")" ]; then
		echo -e " ${red}Rename failed. The repaired mirror is at $FORGEJO_URL/$FORGEJO_USER/$tmp -- rename it to $name by hand.${reset}"
		return 1
	fi
	echo -e " ${green}Done.${reset}"
}

repaired=() # indexes into broken_* that were repaired
if $REPAIR_MIRRORS; then
	for i in "${!broken_repo[@]}"; do
		full_name=${broken_repo[$i]} name=${broken_repo[$i]#*/}
		github_url="https://github.com/$GITHUB_USER/$name"
		# A push mirror to anything but this repo's GitHub counterpart belongs to
		# someone else, with credentials this tool does not have.
		if [ -n "${broken_remote[$i]}" ] &&
			[ "$(sed -E 's#^(https?://)[^/@]*@#\1#; s#\.git$##' <<<"${broken_address[$i]}")" != "$github_url" ]; then
			echo -e "${yellow}Not repairing $full_name's push mirror to ${broken_address[$i]}: not its GitHub repo.${reset}"
			continue
		fi
		if ! github_curl "https://api.github.com/repos/$GITHUB_USER/$name" | jq -e '.id' >/dev/null 2>&1; then
			echo -e "${red}Not repairing $full_name: the current GitHub token cannot read $github_url. The token is the problem.${reset}"
			continue
		fi
		if $DRY_RUN; then
			echo -e "${cyan}[DRY RUN] Would repair $full_name (${broken_reason[$i]})${reset}"
			continue
		fi
		echo -e "${blue}Repairing ${white}$FORGEJO_URL/$full_name${blue} (${broken_reason[$i]})${reset}"
		if [ -z "${broken_remote[$i]}" ]; then
			repair_pull_mirror "$full_name" && repaired+=("$i")
		else
			echo -ne "  ${blue}Replacing push mirror ${broken_remote[$i]}...${reset}"
			if ! forgejo_delete "repos/$full_name/push_mirrors/${broken_remote[$i]}"; then
				echo -e " ${red}Could not delete the broken push mirror ($delete_error).${reset}"
			elif add_push_mirror "$full_name" "$github_url"; then
				repaired+=("$i")
			fi
		fi
	done
fi
for i in "${repaired[@]}"; do
	unset "broken_repo[$i]" "broken_reason[$i]"
done

# -------------------------
# 6. (Optional) Prune: delete pull mirrors whose GitHub source no longer exists.
# -------------------------
# The early exit above for an empty GitHub listing also keeps a token that
# suddenly sees nothing from wiping every mirror. A <name>.repair repo is never
# pruned: if a repair's final rename failed, it is the only good copy.
if $FORCE_SYNC && [ -n "$managed" ]; then
	# Without a token GitHub hides private repos, so they are never pruned.
	while read -r full_name <&3; do
		if echo "$github_repo_names" | grep -Fxq "${full_name#*/}"; then
			continue
		fi
		if $DRY_RUN; then
			echo -e "${cyan}[DRY RUN] Would delete: $FORGEJO_URL/$full_name${reset}"
			continue
		fi
		echo -ne "${red}Deleting ${yellow}$FORGEJO_URL/$full_name${red} because the mirror source doesn't exist on GitHub anymore...${reset}"
		if forgejo_delete "repos/$full_name"; then
			echo -e " ${green}Success!${reset}"
		else
			echo -e " ${red}Failed ($delete_error).${reset}"
			failures=$((failures + 1))
		fi
	done 3< <(jq -r '.[] | select(.mirror and (env.GITHUB_TOKEN != "" or .private == false)) |
		select(.full_name | endswith(".repair") | not) | .full_name' <<<"$managed")
fi

# -------------------------
# 7. Report.
# -------------------------
if [ "${#repaired[@]}" -gt 0 ]; then
	echo -e "${green}Repaired ${#repaired[@]} mirror(s).${reset}"
fi
if [ "${#broken_repo[@]}" -gt 0 ]; then
	$REPAIR_MIRRORS || echo -e "${yellow}Set REPAIR_MIRRORS=Yes to repair these with the current GitHub token.${reset}"
	echo -e "${red}Broken mirrors (${#broken_repo[@]}):${reset}"
	for i in "${!broken_repo[@]}"; do
		echo -e "  ${red}$FORGEJO_URL/${broken_repo[$i]}${reset} -- ${broken_reason[$i]}"
	done
fi
if [ "$failures" -gt 0 ] || [ "${#broken_repo[@]}" -gt 0 ]; then
	echo -e "${red}Pass finished with $failures failure(s) and ${#broken_repo[@]} broken mirror(s).${reset}"
	notify_detail="$failures failure(s), ${#broken_repo[@]} broken mirror(s)."
	for i in "${!broken_repo[@]}"; do
		notify_detail+=$'\n'"- ${broken_repo[$i]}: ${broken_reason[$i]}"
	done
	[ "$failures" -eq 0 ] || notify_detail+=$'\n'"Failures are listed in the log."
	exit 1
fi
echo -e "${green}Pass finished with no failures.${reset}"
