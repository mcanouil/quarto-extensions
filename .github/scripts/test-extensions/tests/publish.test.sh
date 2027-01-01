#!/usr/bin/env bash
# Tests for the summary of publish-results.sh. Run directly:
# tests/publish.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# The script commits and pushes. The stubs take the place of git and sleep, so
# nothing leaves the work directory. Only the removal of files reaches the real
# git. The push fails as many times as STUB_PUSH_FAILURES says.
mkdir -p "${WORK}/bin"
cat >"${WORK}/bin/git" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_CALLS}"
case "$1" in
ls-files | rm) exec "${REAL_GIT}" "$@" ;;
diff) exit 1 ;;
push) (($(grep -c '^push ' "${STUB_CALLS}") > ${STUB_PUSH_FAILURES:-0})) ;;
esac
STUB
printf '#!/usr/bin/env bash\nexit 0\n' >"${WORK}/bin/sleep"
chmod +x "${WORK}/bin/git" "${WORK}/bin/sleep"

real_git="$(command -v git)"

# publish <name> <channels> <results file> <artefact JSON> [<artefact folder>]
# An empty value for the channels or the results file gives the default.
publish() {
	RUN="${WORK}/$1"
	SUMMARY="${RUN}/summary"
	CALLS="${RUN}/calls"
	local folder="${RUN}/artefacts/${5-results-batch-000}"
	mkdir -p "${folder}"
	echo '{}' >"${RUN}/test-results.json"
	printf '%s' "$4" >"${folder}/results.json"
	git -C "${RUN}" init -q
	status=0
	(
		cd "${RUN}"
		PATH="${WORK}/bin:${PATH}" STUB_CALLS="${CALLS}" REAL_GIT="${real_git}" \
			GIT_CEILING_DIRECTORIES="${WORK}" CHANNELS="$2" RESULTS_FILE="$3" \
			GITHUB_REPOSITORY=o/r GITHUB_STEP_SUMMARY="${SUMMARY}" \
			bash "${HERE}/../publish-results.sh" >"${RUN}/log" 2>&1
	) || status=$?
}

line() {
	grep -F -- "$1" "${SUMMARY}" || echo "no line"
}

count_of() {
	grep -c "^$1 " "${CALLS}" || true
}

default_results=$(jq -n '
	def result(id; channel; version; status; stage; reason): {
		id: id, type: "example", status: status, log: "logs/\(id)/\(channel)/\(version)",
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
	]')
publish default '' '' "${default_results}"
[[ "${status}" == 0 ]] || cat "${RUN}/log"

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
	"$(jq -r '."o/newer".results[] | select(.quarto_channel == "release") | "\(.status) \(.stage) \(.failure_reason)"' "${RUN}/test-results.json")"
check 'the default summary has one column for each channel' \
	'| Extension | Release (1.11.10) | Pre-release (1.12.4) |' "$(line '| Extension |')"
check 'the default summary has no code section' 'no line' "$(line 'codes that do not block')"
check 'the default summary has no comparison section' 'no line' "$(line 'Comparison with Quarto 1')"

q2_results=$(jq -n '
	def result(id; status): {
		id: id, type: "example", status: status, log: "logs/\(id)/q2/2.0.56",
		quarto_version: "2.0.56", quarto_channel: "q2"
	};
	[
		result("o/good"; "pass"),
		result("o/compared"; "pass") + {comparison: {state: "done", quarto_1_version: "1.11.10", outputs: {expected: 2, missing: 0}}},
		result("o/forged"; "pass") + {comparison: {state: "done", outputs: {expected: -1}, text: {"<b>": {words: 1}}}},
		result("o/unknown"; "pass") + {comparison: {state: "<b>forged</b>"}},
		result("o/bad"; "fail") + {codes: ["Q-13-4", "not a code `x`"]}
	]')
publish q2 q2 q2-results.json "${q2_results}"

check 'q2 results go to their own file' 'pass' "$(jq -r '."o/good".results[0].status' "${RUN}/q2-results.json")"
check 'the Quarto 1 results do not change' '{}' "$(cat "${RUN}/test-results.json")"
check 'the q2 results file is staged' 'add q2-results.json' "$(grep '^add .*json' "${CALLS}")"
check 'the summary has one column for q2' '| Extension | Quarto 2 (2.0.56) |' "$(line '| Extension |')"
check 'the q2 row links to the q2 log' \
	'| o/good | [✅](https://github.com/o/r/tree/quarto-tests/logs/o/good/q2/2.0.56) |' "$(line '| o/good |')"
# shellcheck disable=SC2016 # The backticks are literal Markdown.
check 'the summary lists the codes' '- `Q-13-4`: 1' "$(line 'Q-13-4')"
check 'only a code reaches the summary' 'no line' "$(line 'not a code')"
check 'the codes are not stored' 'null' "$(jq -c '."o/bad".results[0].codes' "${RUN}/q2-results.json")"

comparison_of() {
	jq -c --arg id "$1" '.[$id].results[0].comparison' "${RUN}/q2-results.json"
}
check 'a comparison is stored' \
	'{"state":"done","quarto_1_version":"1.11.10","outputs":{"expected":2,"missing":0}}' "$(comparison_of o/compared)"
check 'a forged comparison is cleaned' '{"state":"done","outputs":{},"text":{}}' "$(comparison_of o/forged)"
check 'an unknown state is not stored' '{"state":"not-comparable"}' "$(comparison_of o/unknown)"
check 'a result without a comparison has no such field' 'false' \
	"$(jq '."o/good".results[0] | has("comparison")' "${RUN}/q2-results.json")"
# shellcheck disable=SC2016 # The backticks are literal Markdown.
check 'the summary counts the states' '- `done`: 2 - `not-comparable`: 1' \
	"$(grep -E '^- `(done|no-reference|not-comparable)`' "${SUMMARY}" | paste -sd ' ' -)"

publish one-batch q2 q2-results.json "${q2_results}" ''
check 'the results of a single batch are published' 'pass' "$(jq -r '."o/good".results[0].status' "${RUN}/q2-results.json")"
check 'the summary counts the results of a single batch' '- **Extensions tested:** 5' "$(line 'Extensions tested')"

# seed <name> <log file>...
seed() {
	local run="${WORK}/$1" file
	shift
	for file; do
		mkdir -p "${run}/$(dirname "${file}")"
		echo old >"${run}/${file}"
	done
	git -C "${run}" init -q
	git -C "${run}" add logs
}

kept() {
	(cd "${RUN}" && find logs -type f | LC_ALL=C sort | paste -sd ' ' -)
}

partial_results=$(jq -n '
	def result(id; log): {
		id: id, type: "example", status: "pass", log: log,
		quarto_version: "2.0.56", quarto_channel: "q2"
	};
	[
		result("o/tested"; "logs/o/tested/q2/2.0.56"),
		result("o/nested/sub"; "logs/o/nested/sub/q2/2.0.56"),
		result("o/slash/"; "logs/invalid-id-8/q2/2.0.56")
	]')
seed partial \
	logs/o/tested/q2/2.0.56/old.log logs/o/tested/q2/2.0.55/old.log logs/o/tested/release/1.11.10/old.log \
	logs/o/nested/sub/q2/2.0.56/old.log logs/invalid-id-8/q2/2.0.56/old.log \
	logs/o/untested/q2/2.0.56/old.log
publish partial q2 q2-results.json "${partial_results}"
check 'a run removes only the old logs of its own results' \
	'logs/o/tested/q2/2.0.55/old.log logs/o/tested/release/1.11.10/old.log logs/o/untested/q2/2.0.56/old.log' \
	"$(kept)"

forged_results=$(jq -n '
	def result(log): {
		id: "o/forged", type: "example", status: "pass", log: log,
		quarto_version: "2.0.56", quarto_channel: "q2"
	};
	[
		result("logs/*/*/q2/2.0.56"),
		result("logs/o/forged/../untested/q2/2.0.56"),
		result("logs/q2/2.0.56"),
		result("logs/o/untested/q2/2.0.55")
	]')
seed forged logs/o/untested/q2/2.0.56/old.log logs/o/untested/q2/2.0.55/old.log
publish forged q2 q2-results.json "${forged_results}"
check 'a forged log path removes nothing' \
	'0 logs/o/untested/q2/2.0.55/old.log logs/o/untested/q2/2.0.56/old.log' "${status} $(kept)"

STUB_PUSH_FAILURES=1 publish refused-once q2 q2-results.json "${q2_results}"
check 'a refused push is tried again after a rebase' '0 2 1' "${status} $(count_of push) $(count_of pull)"

STUB_PUSH_FAILURES=99 publish refused-always q2 q2-results.json "${q2_results}"
check 'a push that is always refused fails the run' '1' "${status}"

finish
