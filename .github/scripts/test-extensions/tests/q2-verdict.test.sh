#!/usr/bin/env bash
# Tests for the result of a Quarto 2 render. Run directly:
# tests/q2-verdict.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"
# shellcheck source=SCRIPTDIR/../q2-verdict.sh
source "${HERE}/../q2-verdict.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Write each argument as one line of the diagnostics file.
write_lines() {
	: >"${WORK}/diagnostics"
	[[ $# -eq 0 ]] || printf '%s\n' "$@" >"${WORK}/diagnostics"
}

# Print the reason for a render.
# Arguments:
#   $1 - Exit code of the container
#   $@ - Lines of the diagnostics file
reason() {
	local exit_code="$1"
	shift
	write_lines "$@"
	q2_reason "${WORK}/diagnostics" "${exit_code}"
}

# Print the codes that are not in the list.
# Arguments:
#   $@ - Lines of the diagnostics file
codes() {
	write_lines "$@"
	q2_codes "${WORK}/diagnostics"
}

shortcode_line='{"kind":"warning","code":"Q-16-3","title":"Unknown shortcode"}'
engine_line="{\"kind\":\"error\",\"title\":\"Engine 'jupyter' is registered but its runtime is not available. Install the required runtime.\"}"
printf '%s\n' "${shortcode_line}" '{"code":"Q-13-4"}' >"${WORK}/target"
ln -s "${WORK}/target" "${WORK}/link"

check 'no diagnostic passes' '' "$(reason 0)"
check 'another warning passes' '' "$(reason 0 '{"kind":"warning","code":"Q-5-53","title":"x"}')"
check 'a blocking code fails with exit 0' 'Q-16-3' "$(reason 0 "${shortcode_line}")"
check 'a shortcode crash fails' 'shortcode-error' "$(reason 0 '{"kind":"warning","title":"Shortcode error"}')"
check 'a missing engine is not the extension' 'engine-unavailable' "$(reason 1 "${engine_line}")"
check 'a Pandoc that is too old is not the extension' 'engine-unavailable' \
	"$(reason 1 '{"kind":"error","code":"Q-20-2","title":"Pandoc Version Too Old"}')"
check 'a missing Pandoc is not the extension' 'engine-unavailable' \
	"$(reason 1 '{"kind":"error","code":"Q-20-1"}')"
check 'a blocking code comes before a missing engine' 'Q-16-3' "$(reason 1 "${engine_line}" "${shortcode_line}")"
check 'a failure with no known code' 'exit 1' "$(reason 1 '{"kind":"error","code":"Q-99-99","title":"<b>forged</b>"}')"
check 'a timeout' 'timeout' "$(reason 124 "${shortcode_line}")"
check 'nothing rendered' 'nothing-rendered' "$(reason 66)"
check 'text and JSON that is not an object are ignored' '' "$(reason 0 'Analyzing imports' '42' '[]' 'null')"
check 'a blocking code after ignored lines still counts' 'Q-16-3' \
	"$(reason 0 'Analyzing imports' '42' '[]' 'null' '' '{"code":' "${shortcode_line}")"
check 'a code of the wrong type is ignored' '' "$(reason 0 '{"code":["Q-16-3"],"title":7}')"
check 'the first code in the order of the list' 'Q-16-1' "$(reason 0 "${shortcode_line}" '{"code":"Q-16-1"}')"
check 'no file' 'exit 1' "$(q2_reason "${WORK}/none" 1)"
check 'a symlink is not read' '' "$(q2_reason "${WORK}/link" 0)"
check 'only codes that are not in the list' '["Q-13-4"]' \
	"$(codes '{"code":"Q-13-4"}' '{"code":"Q-13-4"}' "${shortcode_line}" '{"code":"<b>"}')"
check 'no file gives no codes' '[]' "$(q2_codes "${WORK}/none")"
check 'the codes of a symlink are not read' '[]' "$(q2_codes "${WORK}/link")"
check 'a code with a newline is refused' '[]' "$(codes '{"code":"Q-13-4\n"}')"
check 'a very long code is refused' '[]' "$(codes "{\"code\":\"Q-1-$(printf '%0999d' 0)\"}")"

many=()
for ((n = 100; n < 130; n++)); do
	many+=("{\"code\":\"Q-99-${n}\"}")
done
check 'at most 20 codes' '20' "$(codes "${many[@]}" | jq length)"

{
	printf '%s\n' '{"code":"Q-16-1"}'
	printf '%0200d\n' 0
	printf '%s\n' "${shortcode_line/Q-16-3/Q-13-4}"
} >"${WORK}/large"
# Run one function of the script with a limit of 100 bytes.
limited() {
	env Q2_DIAGNOSTICS_LIMIT=100 bash -c 'source "$1" && "${@:2}"' _ "${HERE}/../q2-verdict.sh" "$@"
}
check 'the start of a large file is read' 'Q-16-1' "$(limited q2_reason "${WORK}/large" 0)"
check 'a large file is read up to the limit only' '[]' "$(limited q2_codes "${WORK}/large")"

finish
