#!/usr/bin/env bash
set -euo pipefail

# Fetch the stored test results from the quarto-tests branch.
# Usage: fetch-results.sh <output file>
# Inputs (env): GITHUB_REPOSITORY, GH_TOKEN (for gh api calls)
# Inputs (env, optional): RESULTS_FILE (file to read from the branch, default
# test-results.json)
# Output: the stored results, or an empty object when the branch or the file
# does not exist. Any other failure stops the run, because an empty result
# makes every extension look untested and starts a full sweep.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/retry.sh
source "${SCRIPT_DIR}/retry.sh"

results_file="${RESULTS_FILE:-test-results.json}"
output="${1:?Usage: fetch-results.sh <output file>}"
error_file=$(mktemp)
trap 'rm -f "${error_file}"' EXIT

# The default media type returns an empty "content" for a file above 1 MB. The
# raw media type returns the file up to 100 MB.
fetch_results() {
	if gh api -H 'Accept: application/vnd.github.raw+json' \
		"repos/${GITHUB_REPOSITORY}/contents/${results_file}?ref=quarto-tests" \
		>"${output}" 2>"${error_file}"; then
		return 0
	fi
	if grep -q 'HTTP 404' "${error_file}"; then
		echo '{}' >"${output}"
		return 0
	fi
	return 1
}

if ! retry 3 2 fetch_results; then
	echo "::error::Could not fetch ${results_file} from the quarto-tests branch: $(tr '\n' ' ' <"${error_file}")"
	exit 1
fi

# With -s, an empty file becomes an empty array, so it does not pass the check.
if ! jq -es 'length == 1 and (.[0] | type == "object")' "${output}" >/dev/null 2>&1; then
	echo "::error::${results_file} on the quarto-tests branch is empty or is not a JSON object."
	exit 1
fi

echo "Stored results: $(jq 'length' "${output}") extension(s)."
