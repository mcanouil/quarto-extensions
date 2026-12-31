#!/usr/bin/env bash
# Tests for build-matrix.sh. Run directly: tests/build-matrix.test.sh
# Stubs replace docker and gh, so no request leaves the machine.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

mkdir -p "${WORK}/bin"
# The digest comes from the tag, so each image has its own.
cat >"${WORK}/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$4" in
*:release) digit=a ;;
*:prerelease) digit=b ;;
*)
	echo "unexpected image: $4" >&2
	exit 1
	;;
esac
printf 'sha256:%s\n' "$(printf "%064d" 0 | tr 0 "${digit}")"
STUB
# Only o/suite has a tree, and it holds a test suite.
cat >"${WORK}/bin/gh" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == *repos/o/suite/git/trees/main* ]] || exit 1
printf '%s\n' _extensions/demo/_extension.yml example.qmd tests/_quarto.yml tests/basic.qmd
STUB
# The retries must not slow the tests.
printf '#!/usr/bin/env bash\n' >"${WORK}/bin/sleep"
chmod +x "${WORK}/bin/docker" "${WORK}/bin/gh" "${WORK}/bin/sleep"

cat >"${WORK}/quarto-extensions.json" <<'JSON'
{
  "o/passed": {"template": true, "example": false, "defaultBranchRef": "main"},
  "o/failed": {"template": true, "example": false, "defaultBranchRef": "main"},
  "o/suite": {"template": false, "example": false, "defaultBranchRef": "main"}
}
JSON

# Write a results file with one result for each extension.
# Arguments:
#   $1 - File name
#   $2 - Channel
#   $3 - Status of o/passed and o/suite
#   $4 - Status of o/failed
write_results() {
	jq -n --arg ch "$2" --arg others "$3" --arg failed "$4" '
		def entry(s): {results: [{quarto_channel: $ch, quarto_version: "2.0.56", status: s}]};
		{"o/passed": entry($others), "o/suite": entry($others), "o/failed": entry($failed)}
	' >"${WORK}/$1"
}
write_results q2-results.json q2 pass fail
write_results test-results.json release fail pass

# Run the script against the stubs, and return its exit status.
# Arguments:
#   $1 - Channels, or "default" to leave the input unset
run_matrix() {
	local channels=()
	if [[ "$1" != default ]]; then
		channels=("CHANNELS=$1")
	fi
	: >"${WORK}/output"
	(
		cd "${WORK}"
		env "${channels[@]}" PATH="${WORK}/bin:${PATH}" GITHUB_OUTPUT="${WORK}/output" \
			DEBUG=false BATCH_SIZE=2 bash "${HERE}/../build-matrix.sh"
	) >"${WORK}/log" 2>&1
}

# Read the matrix of a run with a jq filter.
# Arguments:
#   $1 - Channels
#   $@ - Arguments of jq
matrix_of() {
	run_matrix "$1" || true
	sed -n 's/^matrix=//p' "${WORK}/output" | jq -r "${@:2}"
}

channels_of() {
	matrix_of "$1" '[.include[].quarto_channel] | unique | join(" ")'
}

# shellcheck disable=SC2016 # $ch is a variable of jq.
image_of() {
	matrix_of "$1" --arg ch "$2" '[.include[] | select(.quarto_channel == $ch) | .image_ref] | unique | join(" ")'
}

# shellcheck disable=SC2016 # $ch and $id are variables of jq.
mode_of() {
	matrix_of "$1" --arg id "$2" --arg ch "$3" \
		'.include[] | select(.quarto_channel == $ch) | .extensions[] | select(.id == $id) | .test_mode'
}

ids_of() {
	matrix_of "$1" '[.include[].extensions[].id] | join(" ")'
}

count_of() {
	run_matrix "$1" || true
	sed -n 's/^render_count=//p' "${WORK}/output"
}

status_of() {
	local status=0
	run_matrix "$1" || status=$?
	echo "${status}"
}

check 'the default channels' 'prerelease release' "$(channels_of default)"
check 'the default run keeps the test mode' 'suite' "$(mode_of default o/suite release)"
check 'q2 alone' 'q2' "$(channels_of q2)"
check 'q2 uses the release image' "$(image_of default release)" "$(image_of q2 q2)"
check 'q2 renders only' 'render-only' "$(mode_of q2 o/suite q2)"
check 'the render count follows the channels' '6 3' "$(count_of default) $(count_of q2)"
check 'failing-only reads the q2 results' 'o/failed' "$(FAILING_ONLY=true RESULTS_FILE=q2-results.json ids_of q2)"

check 'failing-only reads the default results' 'o/passed o/suite' \
	"$(FAILING_ONLY=true matrix_of default '[.include[] | select(.quarto_channel == "release") | .extensions[].id] | join(" ")')"
FAILING_ONLY=true run_matrix default
check 'failing-only counts each default channel' '1' \
	"$(grep -cx 'Failing-only selection: release=2, prerelease=3' "${WORK}/log")"

check 'an unknown channel stops the run' '1' "$(status_of nightly)"
check 'an unknown channel is reported' '1' "$(grep -c "^::error.*'nightly'" "${WORK}/log")"
check 'a list with no channel stops the run' '1' "$(status_of ' ')"

finish
