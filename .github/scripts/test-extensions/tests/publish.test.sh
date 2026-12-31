#!/usr/bin/env bash
# Tests for the summary of publish-results.sh. Run directly:
# tests/publish.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# The script commits and pushes. The stub takes the place of git, so nothing
# leaves the work directory.
mkdir -p "${WORK}/bin" "${WORK}/run/artefacts/results-batch-000-release"
printf '#!/usr/bin/env bash\nexit 0\n' >"${WORK}/bin/git"
chmod +x "${WORK}/bin/git"

jq -n '
	def result(id; channel; version; status; stage; reason): {
		id: id, type: "example", status: status, log: "logs/\(id)",
		quarto_version: version, quarto_channel: channel, stage: stage, failure_reason: reason
	};
	def release(id; status; stage; reason): result(id; "release"; "1.11.10"; status; stage; reason);
	def prerelease(id; status; stage; reason): result(id; "prerelease"; "1.12.4"; status; stage; reason);
	[
		release("o/newer"; "skip"; "quarto-version"; "requires Quarto >=1.12.1"), prerelease("o/newer"; "pass"; ""; ""),
		release("o/future"; "skip"; "quarto-version"; "requires Quarto >=1.13"),
		prerelease("o/future"; "skip"; "quarto-version"; "requires Quarto >=1.13"),
		release("o/private"; "skip"; "clone"; "repository-inaccessible"),
		prerelease("o/private"; "skip"; "clone"; "repository-inaccessible"),
		release("o/good"; "pass"; ""; ""), prerelease("o/good"; "pass"; ""; ""),
		release("o/bad"; "fail"; "render"; "exit 1"), prerelease("o/bad"; "pass"; ""; "")
	]' >"${WORK}/run/artefacts/results-batch-000-release/results.json"

(
	cd "${WORK}/run"
	PATH="${WORK}/bin:${PATH}" GITHUB_REPOSITORY=o/r GITHUB_STEP_SUMMARY="${WORK}/summary" \
		bash "${HERE}/../publish-results.sh" >"${WORK}/log" 2>&1
) || cat "${WORK}/log"

line() {
	grep -F -- "$1" "${WORK}/summary" || echo "no line"
}

check 'every extension is in the total' '- **Extensions tested:** 5' "$(line 'Extensions tested')"
check 'a pass and a skip count as a pass' '- **Pass:** 2' "$(line '**Pass:**')"
check 'a failure on one channel counts as a failure' '1' "$(line '**Fail:**' | sed -E 's/.*\*\* ([0-9]+) .*/\1/')"
check 'an inaccessible repository has its own line' \
	'- **Skipped (repository not publicly accessible):** 1' "$(line 'not publicly accessible')"
check 'a version skip has its own line' \
	'- **Skipped (needs a newer Quarto on every channel):** 1' "$(line 'needs a newer Quarto')"
check 'the table shows the reason of a version skip' \
	'| o/newer | ⏭️ (requires Quarto >=1.12.1) | [✅](https://github.com/o/r/tree/quarto-tests/logs/o/newer/prerelease/1.12.4) |' \
	"$(line '| o/newer |')"
check 'the table keeps an inaccessible repository as it was' '| o/private | ⏭️ | ⏭️ |' "$(line '| o/private |')"
check 'the published result keeps the reason' 'skip quarto-version requires Quarto >=1.12.1' \
	"$(jq -r '."o/newer".results[] | select(.quarto_channel == "release") | "\(.status) \(.stage) \(.failure_reason)"' "${WORK}/run/test-results.json")"

finish
