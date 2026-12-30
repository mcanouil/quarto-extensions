#!/usr/bin/env bash
set -euo pipefail

# Flag added repositories that are too young, archived, or without a recent
# push. A repository that is created and submitted in the same days is the
# usual sign of a mass promotion pull request.
# Inputs (env): DIFF, CSV_FILE, GITHUB_OUTPUT, GITHUB_TOKEN

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

MAX_IDLE_DAYS=365

# Whole days since the creation and since the last push, the archived flag,
# then the date on which the repository is MIN_AGE_DAYS old. A repository
# without a push counts from its creation.
METADATA_FILTER="
	def days_since: (now - fromdate) / 86400 | floor;
	[
		(.created_at | days_since),
		(.pushed_at // .created_at | days_since),
		.archived,
		(.created_at | fromdate + ${MIN_AGE_DAYS} * 86400 | todate[:10])
	] | @tsv"

while IFS=, read -r entry; do
	repo=$(entry_repo "${entry}")
	if ! metadata=$(retry 3 2 gh api "repos/${repo}" --jq "${METADATA_FILTER}" 2>/dev/null); then
		add_error "${entry}" "Could not retrieve repository metadata to verify its age and activity."
		continue
	fi
	IFS=$'\t' read -r age_days idle_days archived eligible <<<"${metadata}"
	if [[ "${age_days}" -lt "${MIN_AGE_DAYS}" ]]; then
		add_error "${entry}" "Repository was created ${age_days} days ago. It must be at least ${MIN_AGE_DAYS} days old. The pull request stays on hold, and the check runs again by itself on ${eligible} or the day after."
	fi
	if [[ "${archived}" == "true" ]]; then
		add_error "${entry}" "Repository is archived."
	elif [[ "${idle_days}" -gt "${MAX_IDLE_DAYS}" ]]; then
		add_error "${entry}" "Repository had no push for ${idle_days} days. It must have a push in the last ${MAX_IDLE_DAYS} days."
	fi
done < <(read_diff_entries)

write_check_outputs
fail_if_errors
