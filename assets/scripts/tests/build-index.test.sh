#!/usr/bin/env bash
# Tests for build-index.sh. Run directly: assets/scripts/tests/build-index.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../../.github/scripts/quarto-wizard/tests/helpers.sh
source "${HERE}/../../../.github/scripts/quarto-wizard/tests/helpers.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/extensions"
printf '{}' >"${work}/results.json"
printf '{}' >"${work}/q2-results.json"

# Build ${work}/index.json from ${work}/extensions.json.
# Arguments:
#   $1 - Quarto 1 results file
#   $2 - Quarto 2 results file
run_build() {
	EXTENSIONS_FILE="${work}/extensions.json" RESULTS_FILE="$1" \
		Q2_RESULTS_FILE="$2" OUTPUT_FILE="${work}/index.json" EXTENSIONS_DIR="${work}/extensions" \
		bash "${HERE}/../build-index.sh"
}

# Build the index of one extension, and print the value of one field.
# Arguments:
#   $1 - Field of the index record
#   $2 - Description, as JSON
#   $3 - Repository topics, as JSON
#   $4 - Archived state, as JSON; null when left out
field_of() {
	jq -n --argjson description "$2" --argjson topics "$3" --argjson archived "${4:-null}" '{
		"owner/demo": {
			nameWithOwner: "owner/demo",
			title: "DEMO",
			owner: "owner",
			description: $description,
			repositoryTopics: $topics,
			isArchived: $archived
		}
	}' >"${work}/extensions.json"
	run_build "${work}/results.json" "${work}/q2-results.json" >/dev/null
	jq -c --arg field "$1" '.[0][$field]' "${work}/index.json"
}

check 'a description counts' 'true' "$(field_of hasDescription '"A demo."' '[]')"
check 'the stored text for a missing description does not count' 'false' \
	"$(field_of hasDescription '"No description available."' '[]')"
check 'an empty description does not count' 'false' "$(field_of hasDescription '""' '[]')"
check 'a null description does not count' 'false' "$(field_of hasDescription 'null' '[]')"

check 'a topic counts' 'true' "$(field_of hasTopics '""' '["html"]')"
check 'no topics do not count' 'false' "$(field_of hasTopics '""' '[]')"
check 'null topics do not count' 'false' "$(field_of hasTopics '""' 'null')"
check 'the topics that the harvester adds do not count' 'false' \
	"$(field_of hasTopics '""' '["template","example"]')"
check 'a topic beside one that the harvester adds counts' 'true' \
	"$(field_of hasTopics '""' '["html","example"]')"

check 'an archived repository gets the archived category' '["html","archived"]' \
	"$(field_of categories '""' '["html"]' true)"
check 'the archived category is not added twice' '["archived","html"]' \
	"$(field_of categories '""' '["archived","html"]' true)"
check 'a repository that is not archived keeps its topics' '["html"]' \
	"$(field_of categories '""' '["html"]' false)"
check 'a missing archived state adds no category' '[]' "$(field_of categories '""' 'null')"
check 'the added archived category does not count as a topic' 'false' \
	"$(field_of hasTopics '""' '[]' true)"

# Build the index of one extension with test results, in ${work}/index.json.
# Arguments:
#   $1 - Contributions, as JSON
#   $2 - Quarto 1 results, as JSON
#   $3 - Quarto 2 results, as JSON, or "missing" for no Quarto 2 file
index_with_results() {
	local q2_file="${work}/q2.json"
	jq -n --argjson contributes "$1" '{
		"owner/demo": {nameWithOwner: "owner/demo", title: "DEMO", owner: "owner", contributes: $contributes}
	}' >"${work}/extensions.json"
	jq -n --argjson results "$2" '{"owner/demo": {type: "example", results: $results}}' >"${work}/q1.json"
	if [[ "$3" == "missing" ]]; then
		q2_file="${work}/no-such-file.json"
	else
		jq -n --argjson results "$3" '{"owner/demo": {type: "example", results: $results}}' >"${q2_file}"
	fi
	run_build "${work}/q1.json" "${q2_file}" >/dev/null 2>&1
}

# Print the Quarto 2 state and its reason, as "<state>|<reason>".
# Arguments: those of index_with_results.
q2_of() {
	index_with_results "$@"
	jq -r '.[0].q2 | if . == null then "null" else "\(.state)|\(.reason)" end' "${work}/index.json"
}

# Print one test result as a JSON array.
# Arguments:
#   $1 - Channel
#   $2 - Quarto version
#   $3 - Status
#   $4 - Stage
#   $5 - Failure reason
result() {
	jq -nc --arg channel "$1" --arg version "$2" --arg status "$3" --arg stage "${4:-}" --arg reason "${5:-}" '[{
		quarto_version: $version, quarto_channel: $channel, status: $status,
		log: "logs/owner/demo/\($channel)/\($version)", date: "2027-01-01",
		stage: $stage, failure_reason: $reason
	}]'
}

# Join JSON arrays of results.
join_results() {
	printf '%s\n' "$@" | jq -sc 'add'
}

q2_pass="$(result q2 2.0.56 pass)"
q2_blocked="$(result q2 2.0.56 fail render Q-16-3)"
could_not_run='unknown|The test could not run.'
also_quarto_1='unknown|This extension also fails with Quarto 1.'

check 'no Quarto 2 result gives no state' 'null' "$(q2_of '[]' '[]' '[]')"
check 'no Quarto 2 file gives no state' 'null' "$(q2_of '[]' '[]' missing)"
check 'a pass is compatible' 'compatible|null' "$(q2_of '["filter"]' '[]' "${q2_pass}")"
check 'a pass of a Reveal.js plugin is not yet' \
	'not-yet|Quarto 2 does not support Reveal.js plugins yet.' \
	"$(q2_of '["filter","revealjs-plugin"]' '[]' "${q2_pass}")"
check 'a pass of an engine is unknown' \
	'unknown|Quarto 2 support for engine extensions is not tested yet.' \
	"$(q2_of '["engine"]' '[]' "${q2_pass}")"
check 'a failure of an engine keeps its own reason' \
	'not-yet|The render with Quarto 2 failed (Q-16-12).' \
	"$(q2_of '["engine"]' '[]' "$(result q2 2.0.56 fail render Q-16-12)")"
check 'a newer required version is not yet' 'not-yet|Needs Quarto 2.1 or later.' \
	"$(q2_of '[]' '[]' "$(result q2 2.0.56 skip quarto-version 'requires Quarto >=2.1')")"
check 'a timeout is unknown' 'unknown|The render with Quarto 2 took too long.' \
	"$(q2_of '[]' '[]' "$(result q2 2.0.56 fail render timeout)")"
check 'nothing rendered is unknown' 'unknown|The test found no document to render.' \
	"$(q2_of '[]' '[]' "$(result q2 2.0.56 fail render nothing-rendered)")"
check 'a missing engine is unknown' \
	'unknown|The test environment could not run the code in the documents.' \
	"$(q2_of '[]' '[]' "$(result q2 2.0.56 fail render engine-unavailable)")"
check 'a failed clone is unknown' "${could_not_run}" \
	"$(q2_of '[]' '[]' "$(result q2 2.0.56 fail clone 'clone failed')")"
check 'a skipped clone is unknown' "${could_not_run}" \
	"$(q2_of '[]' '[]' "$(result q2 2.0.56 skip clone repository-inaccessible)")"
check 'a refused dependency source is unknown' "${could_not_run}" \
	"$(q2_of '[]' '[]' "$(result q2 2.0.56 fail policy 'dependency source policy violation')")"
check 'a timeout of the dependencies is not a timeout of the render' "${could_not_run}" \
	"$(q2_of '[]' '[]' "$(result q2 2.0.56 fail deps timeout)")"

check 'a failure on the Quarto 1 release too is unknown' "${also_quarto_1}" \
	"$(q2_of '[]' "$(result release 1.11.10 fail render 'exit 1')" "${q2_blocked}")"
check 'the prerelease decides when the release is skipped' "${also_quarto_1}" \
	"$(q2_of '[]' "$(join_results "$(result release 1.11.10 skip quarto-version 'requires Quarto >=1.12.1')" \
		"$(result prerelease 1.12.4 fail render 'exit 1')")" "${q2_blocked}")"
check 'the prerelease does not count when the release passes' \
	'not-yet|The render with Quarto 2 failed (Q-16-3).' \
	"$(q2_of '[]' "$(join_results "$(result release 1.11.10 pass)" \
		"$(result prerelease 1.12.4 fail render 'exit 1')")" "${q2_blocked}")"
check 'only the latest Quarto 1 release counts' \
	'not-yet|The render with Quarto 2 failed (Q-16-3).' \
	"$(q2_of '[]' "$(join_results "$(result release 1.11.10 pass)" \
		"$(result release 1.11.9 fail render 'exit 1')")" "${q2_blocked}")"
check 'a Quarto 1 failure before the render does not count' \
	'not-yet|The render with Quarto 2 failed (Q-16-3).' \
	"$(q2_of '[]' "$(result release 1.11.10 fail deps 'exit 1')" "${q2_blocked}")"
check 'a shortcode error is not yet' 'not-yet|A shortcode fails with Quarto 2.' \
	"$(q2_of '[]' '[]' "$(result q2 2.0.56 fail render shortcode-error)")"
check 'an exit code is not yet' 'not-yet|The render with Quarto 2 failed (exit 1).' \
	"$(q2_of '[]' '[]' "$(result q2 2.0.56 fail render 'exit 1')")"

index_with_results '[]' "$(result release 1.11.10 pass)" \
	"$(join_results "$(result q2 2.0.56 fail render 'exit 1')" "$(result q2 2.0.9 pass)")"
check 'the highest Quarto 2 version counts' \
	'{"state":"not-yet","version":"2.0.56","date":"2027-01-01","log":"logs/owner/demo/q2/2.0.56","reason":"The render with Quarto 2 failed (exit 1)."}' \
	"$(jq -c '.[0].q2' "${work}/index.json")"
with_q2="$(jq -c '.[0].tests' "${work}/index.json")"
index_with_results '[]' "$(result release 1.11.10 pass)" missing
check 'a Quarto 2 result does not change the tests' "$(jq -c '.[0].tests' "${work}/index.json")" "${with_q2}"

finish
