#!/usr/bin/env bash
# Decide the result of a Quarto 2 render from its exit code and diagnostics.
# Source this file; do not execute it directly.
#
# The container writes the diagnostics, so a repository can put any text there.
# These functions print only fixed words, codes of the list, and strings that
# have the shape of a code.

Q2_BLOCKING_CODES_FILE="$(dirname "${BASH_SOURCE[0]}")/q2-blocking-codes.txt"
readonly Q2_BLOCKING_CODES_FILE
readonly Q2_DIAGNOSTICS_LIMIT="${Q2_DIAGNOSTICS_LIMIT:-10485760}"

# Run a jq filter on the diagnostics. The filter gets the diagnostics as
# $diagnostics and the blocking codes, in the order of the list, as $blocking.
# A file that is missing or is not a regular file has no diagnostics.
# Arguments:
#   $1 - Diagnostics file, one JSON object for each line
#   $2 - jq filter
q2_query() {
	local file="$1" filter="$2"
	{
		if [[ -f "${file}" ]] && [[ ! -L "${file}" ]]; then
			head -c "${Q2_DIAGNOSTICS_LIMIT}" "${file}" || true
		fi
	} | jq -nRrc --rawfile list "${Q2_BLOCKING_CODES_FILE}" "
		(\$list | split(\"\n\") | map(select(. != \"\"))) as \$blocking
		| [inputs | fromjson? | objects] as \$diagnostics
		| ${filter}"
}

# Print why a Quarto 2 render does not pass, or nothing for a pass.
# Arguments:
#   $1 - Diagnostics file
#   $2 - Exit code of the container
q2_reason() {
	local file="$1" exit_code="$2" reason
	case "${exit_code}" in
	124)
		echo "timeout"
		return 0
		;;
	66)
		echo "nothing-rendered"
		return 0
		;;
	esac
	# shellcheck disable=SC2016 # jq expands the variables.
	reason=$(q2_query "${file}" '
		[$diagnostics[].code | strings] as $codes
		| [$diagnostics[].title | strings] as $titles
		| first($blocking[] | select(IN($codes[])))
			// (if any($titles[]; . == "Shortcode error") then "shortcode-error"
				elif any($titles[]; startswith("Engine ") and contains("is registered but its runtime is not available"))
					or any($codes[]; IN("Q-20-1", "Q-20-2"))
				then "engine-unavailable"
				else "" end)')
	if [[ -z "${reason}" ]] && [[ "${exit_code}" -ne 0 ]]; then
		reason="exit ${exit_code}"
	fi
	echo "${reason}"
}

# Print the unique codes that are not in the list, as a JSON array of at most
# 20 codes. The length limit keeps the array small enough for an argument.
# Arguments:
#   $1 - Diagnostics file
q2_codes() {
	# shellcheck disable=SC2016 # jq expands the variables.
	q2_query "$1" '
		[$diagnostics[].code | strings
			| select(length <= 20 and test("\\AQ-[0-9]+-[0-9]+\\z"))]
		| unique - $blocking | .[:20]'
}
