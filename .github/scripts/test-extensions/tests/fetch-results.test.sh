#!/usr/bin/env bash
# Tests for fetch-results.sh. Run directly: tests/fetch-results.test.sh
# A stub replaces gh, so no request leaves the machine.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

mkdir -p "${WORK}/bin"
# The stub answers as GitHub does for a file above 1 MB: the raw media type
# gives the file, and the default media type gives an empty "content".
cat >"${WORK}/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "call $*" >>"${STUB_CALLS}"
case "${STUB_MODE}" in
missing)
	echo 'gh: Not Found (HTTP 404)' >&2
	exit 1
	;;
error)
	echo 'gh: Server Error (HTTP 502)' >&2
	exit 1
	;;
esac
if [[ "$*" == *application/vnd.github.raw* ]]; then
	cat "${STUB_FILE}"
fi
STUB
# The retries must not slow the tests.
printf '#!/usr/bin/env bash\n' >"${WORK}/bin/sleep"
chmod +x "${WORK}/bin/gh" "${WORK}/bin/sleep"

# Run the script against the stub, and print its exit status.
# Arguments:
#   $1 - Answer of the stub: file, missing or error
#   $2 - Content of the stored file
fetch() {
	rm -f "${WORK}/calls" "${WORK}/out.json"
	printf '%s' "${2:-}" >"${WORK}/stored.json"
	local status=0
	PATH="${WORK}/bin:${PATH}" STUB_MODE="$1" STUB_FILE="${WORK}/stored.json" \
		STUB_CALLS="${WORK}/calls" GITHUB_REPOSITORY=o/r \
		bash "${HERE}/../fetch-results.sh" "${WORK}/out.json" >"${WORK}/log" 2>&1 || status=$?
	echo "${status}"
}

check 'a stored file is read' '0' "$(fetch file '{"o/a":{"results":[]}}')"
check 'the content is the stored file' '{"o/a":{"results":[]}}' "$(cat "${WORK}/out.json")"

check 'the default file is test-results.json' '1' \
	"$(grep -cF 'contents/test-results.json?ref=quarto-tests' "${WORK}/calls")"

check 'another results file is read' '0' "$(RESULTS_FILE=q2-results.json fetch file '{}')"
check 'the request names the results file' '1' \
	"$(grep -cF 'contents/q2-results.json?ref=quarto-tests' "${WORK}/calls")"
check 'a server error on another results file stops the run' '1' "$(RESULTS_FILE=q2-results.json fetch error)"
check 'the error names the results file' '1' "$(grep -c '^::error.*q2-results.json' "${WORK}/log")"

check 'no stored file is not an error' '0' "$(fetch missing)"
check 'no stored file gives an empty object' '{}' "$(cat "${WORK}/out.json")"
check 'no stored file is not requested again' '1' "$(grep -c call "${WORK}/calls")"

check 'an empty answer stops the run' '1' "$(fetch file '')"
check 'an empty answer is reported' '1' "$(grep -c '^::error' "${WORK}/log")"
check 'a file that is not an object stops the run' '1' "$(fetch file '[]')"
check 'a file that is not JSON stops the run' '1' "$(fetch file '{"o/a":')"

check 'a server error stops the run' '1' "$(fetch error)"
check 'a server error is retried' '3' "$(grep -c call "${WORK}/calls")"
check 'the cause of a server error is shown' '1' "$(grep -c '^::error.*HTTP 502' "${WORK}/log")"

finish
