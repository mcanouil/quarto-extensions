#!/usr/bin/env bash
set -euo pipefail

# Hold the pull requests that submit a repository younger than MIN_AGE_DAYS,
# and release them when the repository is old enough.
# Usage:
#   hold.sh apply <number>  Add the hold label when the pull request adds a
#                           young repository.
#   hold.sh release         Remove the hold label from each open pull request
#                           that this script held and that adds no young
#                           repository any more. The removal starts the check
#                           again.
# The script reads the added lines from the GitHub API and not from the check
# run, because a fork controls what that run reports.
# Inputs (env): CSV_FILE, GITHUB_REPOSITORY, GH_TOKEN

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

HOLD_LABEL="Status: Blocked :lock:"

# Print young when the pull request adds a repository younger than
# MIN_AGE_DAYS, unknown when GitHub cannot tell, and mature in other cases.
# Arguments:
#   $1 - Pull request number
submission_state() {
	local number="$1" patch entry repo age state="mature"
	if ! patch=$(retry 3 2 gh api --paginate "repos/${GITHUB_REPOSITORY}/pulls/${number}/files" \
		--jq ".[] | select(.filename == \"${CSV_FILE}\") | .patch // \"\"" 2>/dev/null); then
		echo "unknown"
		return
	fi
	while read -r entry; do
		# The line comes from a fork, so only a plain owner/repo goes into a URL.
		if [[ ! "${entry}" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9_-][A-Za-z0-9_.-]*(/.*)?$ ]]; then
			continue
		fi
		repo=$(entry_repo "${entry}")
		if ! age=$(retry 3 2 gh api "repos/${repo}" \
			--jq '(now - (.created_at | fromdate)) / 86400 | floor' 2>/dev/null); then
			state="unknown"
		elif [[ "${age}" -lt "${MIN_AGE_DAYS}" ]]; then
			echo "young"
			return
		fi
	done < <(sed -n 's/^+//p' <<<"${patch}")
	echo "${state}"
}

# Succeed when the last actor that added the hold label is a bot, so that a
# pull request that a person blocked stays blocked.
# Arguments:
#   $1 - Pull request number
held_by_bot() {
	local number="$1" actors
	actors=$(retry 3 2 gh api --paginate "repos/${GITHUB_REPOSITORY}/issues/${number}/events" \
		--jq ".[] | select(.event == \"labeled\" and .label.name == \"${HOLD_LABEL}\") | .actor.type" 2>/dev/null) || return 1
	[[ "$(tail -n 1 <<<"${actors}")" == "Bot" ]]
}

case "${1:-}" in
apply)
	number="${2:?Usage: hold.sh apply <number>}"
	if [[ "$(submission_state "${number}")" == "young" ]]; then
		gh pr edit "${number}" --repo "${GITHUB_REPOSITORY}" --add-label "${HOLD_LABEL}"
		echo "Pull request #${number} is on hold."
	fi
	;;
release)
	numbers=$(gh pr list --repo "${GITHUB_REPOSITORY}" --state open --label "${HOLD_LABEL}" \
		--limit 200 --json number --jq '.[].number')
	for number in ${numbers}; do
		if held_by_bot "${number}" && [[ "$(submission_state "${number}")" == "mature" ]]; then
			gh pr edit "${number}" --repo "${GITHUB_REPOSITORY}" --remove-label "${HOLD_LABEL}"
			echo "Pull request #${number} is released."
		fi
	done
	;;
*)
	echo "Usage: hold.sh apply <number> | hold.sh release" >&2
	exit 2
	;;
esac
