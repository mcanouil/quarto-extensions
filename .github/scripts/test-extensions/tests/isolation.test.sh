#!/usr/bin/env bash
# Tests for the isolation between the entries of a batch. Run directly:
# tests/isolation.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"
# shellcheck source=SCRIPTDIR/../docker-config.sh
source "${HERE}/../docker-config.sh"

WORK="$(mktemp -d)"
trap 'chmod -R u+rwX "${WORK}" 2>/dev/null; rm -rf "${WORK}"' EXIT

mkdir -p "${WORK}/bin"
cat >"${WORK}/bin/docker" <<'STUB'
#!/usr/bin/env bash
jq -cn '$ARGS.positional' --args -- "$@" >>"${GITHUB_WORKSPACE}/calls"
[[ "$1" == "run" ]] || exit 0
if [[ "$*" == *"quarto --version"* ]]; then
	echo "1.11.9"
	exit 0
fi
unset EXT_TYPE EXT_ID HARNESS_STEP QUARTO_CHANNEL
PHASE=""
NAME=""
MOUNTS=()
[[ "$*" == *"git clone"* ]] && PHASE="clone"
while [[ $# -gt 0 ]]; do
	case "$1" in
	-e)
		export "${2?}"
		shift
		;;
	--name)
		NAME="$2"
		shift
		;;
	-v)
		[[ "$2" == *extension-test* ]] && PHASE="framework"
		MOUNTS+=("${2%%:*}")
		shift
		;;
	esac
	shift
done
if [[ -z "${PHASE}" ]]; then
	if [[ "${NAME}" == compare-* ]]; then
		PHASE="compare"
	elif [[ "${QUARTO_CHANNEL:-}" == "reference" ]]; then
		PHASE="reference"
	elif [[ -n "${HARNESS_STEP:-}" ]]; then
		PHASE="${HARNESS_STEP}"
	elif [[ -n "${EXT_TYPE:-}" ]]; then
		PHASE="render"
	else
		PHASE="deps"
	fi
fi
# A real container sees the first mount at the path of the entry.
export PHASE STUB_WORKDIR="${MOUNTS[0]}"
[[ -z "${LOG_DIR:-}" ]] || export LOG_DIR="${STUB_WORKDIR}/logs"
echo "${NAME} ${PHASE}" >>"${GITHUB_WORKSPACE}/phases"
STUB_STDIN="$(mktemp "${GITHUB_WORKSPACE}/stdin.XXXXXX")"
export STUB_STDIN
[[ "${PHASE}" == "clone" ]] || cat >"${STUB_STDIN}"
bash -c "${STUB_PAYLOAD}"
STUB
cat >"${WORK}/bin/timeout" <<'STUB'
#!/usr/bin/env bash
while [[ "$1" == -* ]]; do shift; done
shift
exec "$@"
STUB
printf '#!/usr/bin/env bash\nexit 0\n' >"${WORK}/bin/git"
chmod +x "${WORK}/bin/docker" "${WORK}/bin/timeout" "${WORK}/bin/git"

# Run the clone and render scripts on one batch in a new workspace.
# Sets RUN to the workspace and RUN_STATUS to the exit status.
# The file "keep" of the workspace stands for a file that no entry owns.
# The channel is CHANNEL (default: release).
# Arguments:
#   $1 - Name of the workspace
#   $2 - Content of extensions-batch.json
#   $3 - Shell code that each container runs, with PHASE (clone, deps, declare,
#        render, reference, compare or framework), STUB_WORKDIR, STUB_STDIN and
#        the -e pairs in its environment
run_batch() {
	RUN="${WORK}/$1"
	RUN_STATUS=0
	mkdir -p "${RUN}/extension-test/_extensions/extension-test"
	touch "${RUN}/extension-test/_extensions/extension-test/run.lua" "${RUN}/calls"
	printf '%s' "$2" >"${RUN}/extensions-batch.json"
	printf 'keep' >"${RUN}/keep"
	(
		cd "${RUN}"
		export PATH="${WORK}/bin:${PATH}" QUARTO_CHANNEL="${CHANNEL:-release}" Q2_VERSION=2.0.56 \
			GITHUB_WORKSPACE="${RUN}" \
			RENDER_CONCURRENCY=1 STUB_PAYLOAD="$3"
		bash "${HERE}/../clone-extensions.sh" && bash "${HERE}/../render-extensions.sh"
	) >"${RUN}/log" 2>&1 || RUN_STATUS=$?
}

# Print each result of the last batch as id|status|stage|failure_reason.
results() {
	if [[ -f "${RUN}/results.json" ]]; then
		jq -r '[.[] | "\(.id)|\(.status)|\(.stage)|\(.failure_reason)"] | join(" ")' "${RUN}/results.json"
	else
		echo "no results.json"
	fi
}

exists() {
	if [[ -e "$1" ]] || [[ -L "$1" ]]; then echo "yes"; else echo "no"; fi
}

BATCH='[{"id":"o/first","type":"document"},{"id":"o/second","type":"document"}]'

run_batch named "${BATCH}" 'exit 0'
check 'every container has a name and is removed' \
	'render-test-0 render-test-1 render-test-0 render-test-0 render-test-1 render-test-1' \
	"$(jq -rs '
		. as $calls
		| [range(length) | select($calls[.][0] == "run" and ($calls[.] | index("-v")))
			| . as $n | $calls[$n] as $call
			| (if ($call | index("--name")) then $call[($call | index("--name")) + 1] else "unnamed" end) as $name
			| if $calls[$n + 1] == ["rm", "-f", $name] then $name else "\($name):kept" end]
		| join(" ")' "${RUN}/calls")"

check 'a time limit can stop every container' '6 0' \
	"$(jq -rs '[.[] | select(.[0] == "run" and index("-v"))]
		| "\(length) \(map(select(index("--init") | not)) | length)"' "${RUN}/calls")"

check 'no container mounts the published logs' '0' \
	"$(jq -s --arg logs "${RUN}/logs" '
		[.[] | . as $call | range(length) | select($call[.] == "-v") | $call[. + 1]
			| select(startswith($logs))] | length' "${RUN}/calls")"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch timeout "${BATCH}" '[[ "${PHASE}|${EXT_ID:-}" == "render|o/first" ]] && exit 124; exit 0'
check 'a timed-out container is removed' '["rm","-f","render-test-0"]' \
	"$(grep -A 1 -F '"EXT_TYPE=document"' "${RUN}/calls" | sed -n 2p)"
check 'a timed-out render keeps its reason' 'o/first|fail|render|timeout o/second|pass||' "$(results)"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch locked "${BATCH}" '
	if [[ "${PHASE}|${EXT_ID:-}" == "render|o/first" ]]; then
		mkdir -p "${STUB_WORKDIR}/a/b"
		chmod 000 "${STUB_WORKDIR}/a"
	fi'
check 'an entry that cannot be cleaned does not stop the next one' \
	'o/first|pass|| o/second|pass||' "$(results)"
check 'a directory without permissions is removed' 'no' "$(exists "${RUN}/test-0")"

run_batch empty '[]' 'exit 0'
check 'an empty batch gives an empty result' '0 []' "${RUN_STATUS} $(jq -c . "${RUN}/results.json")"

# Print a published log of o/first in the last batch.
published() {
	cat "${RUN}/logs/o/first/release/1.11.9/$1" 2>/dev/null || true
}

# shellcheck disable=SC2016 # The container expands the payload.
run_batch linked-stderr "${BATCH}" '
	if [[ "${PHASE}|${EXT_ID:-}" == "deps|o/first" ]]; then
		ln -sf "${GITHUB_WORKSPACE}/keep" "${LOG_DIR}/stderr.log"
		exit 1
	fi'
check 'a linked stderr.log is not written through' 'keep' "$(cat "${RUN}/keep")"
check 'a linked stderr.log does not stop the batch' 'o/first|fail|deps|exit 1 o/second|pass||' "$(results)"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch linked-log "${BATCH}" '
	if [[ "${PHASE}|${EXT_ID:-}" == "render|o/first" ]]; then
		ln -s "${GITHUB_WORKSPACE}/keep" "${LOG_DIR}/x.log"
		printf "own" >"${STUB_WORKDIR}/x.log"
		exit 1
	fi'
check 'a linked extra log is not written through' 'keep' "$(cat "${RUN}/keep")"
check 'an extra log of the work directory is published' 'own' "$(published x.log)"
check 'a linked extra log does not stop the batch' 'o/first|fail|render|exit 1 o/second|pass||' "$(results)"

SCHEMA_BATCH='[{"id":"o/first","type":"document","test_mode":"schema"},{"id":"o/second","type":"document"}]'

# shellcheck disable=SC2016 # The container expands the payload.
run_batch linked-project "${SCHEMA_BATCH}" '
	if [[ "${PHASE}|${EXT_ID:-}" == "render|o/first" ]]; then
		mkdir -p "${STUB_WORKDIR}/framework-tests"
		ln -s "${GITHUB_WORKSPACE}/keep" "${STUB_WORKDIR}/framework-tests/_quarto.yml"
	fi'
check 'a replaced framework directory is not written through' 'keep' "$(cat "${RUN}/keep")"
check 'a replaced framework directory does not stop the batch' 'o/first|pass|| o/second|pass||' "$(results)"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch locked-workdir "${SCHEMA_BATCH}" '
	if [[ "${PHASE}|${EXT_ID:-}" == "render|o/first" ]]; then
		mkdir "${GITHUB_WORKSPACE}/other"
		ln -s "${GITHUB_WORKSPACE}/other" "${STUB_WORKDIR}/framework-tests"
		chmod 500 "${STUB_WORKDIR}"
	fi'
check 'a read-only work directory does not keep a link' '' "$(ls -A "${RUN}/other")"
check 'a read-only work directory does not stop the batch' 'o/first|pass|| o/second|pass||' "$(results)"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch linked-logs "${BATCH}" '
	if [[ "${PHASE}|${EXT_ID:-}" == "render|o/first" ]]; then
		mkdir "${GITHUB_WORKSPACE}/other"
		echo "other" >"${GITHUB_WORKSPACE}/other/stdout.log"
		rm -rf "${STUB_WORKDIR}/logs"
		ln -s "${GITHUB_WORKSPACE}/other" "${STUB_WORKDIR}/logs"
	fi'
check 'the target of a replaced log directory is kept' 'other' "$(cat "${RUN}/other/stdout.log")"
check 'a replaced log directory is ignored' '0' "$(published stdout.log | grep -c other || true)"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch unreadable "${BATCH}" '
	if [[ "${PHASE}|${EXT_ID:-}" == "render|o/first" ]]; then
		rm -f "${LOG_DIR}/stdout.log"
		touch "${LOG_DIR}/stderr.log"
		chmod 000 "${LOG_DIR}/stderr.log"
	fi'
check 'a missing or unreadable log does not stop the batch' 'o/first|pass|| o/second|pass||' "$(results)"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch retry "${BATCH}" '
	if [[ "${PHASE}|${EXT_ID:-}" == "deps|o/first" ]]; then
		if [[ -f "${STUB_WORKDIR}/tried" ]]; then
			echo "try-2" >>"${LOG_DIR}/stderr.log"
			exit 0
		fi
		touch "${STUB_WORKDIR}/tried"
		echo "try-1" >>"${LOG_DIR}/stderr.log"
		exit 1
	fi'
check 'both install attempts are published in order' 'try-1 retrying once try-2' \
	"$(published stderr.log | grep -oE 'try-[12]|retrying once' | paste -sd ' ' -)"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch clone-failure "${BATCH}" '
	if [[ "${PHASE}" == "clone" && "${STUB_WORKDIR}" == */test-0 ]]; then
		echo "clone broke" >&2
		exit 1
	fi'
check 'a clone failure has a result' 'o/first|fail|clone|clone failed o/second|pass||' "$(results)"
check 'a clone failure keeps its log' 'clone broke' "$(published stderr.log)"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch verdict '[{"id":"o/first","type":"document","test_mode":"suite"}]' '
	if [[ "${PHASE}" == "framework" ]]; then
		json="$(sed -n "s/.*--json \"\([^\"]*\)\".*/\1/p" "${STUB_STDIN}")"
		printf "%s" "{\"status\":\"pass\",\"summary\":{\"total\":3,\"pass\":3,\"fail\":0,\"skip\":0},\"layers\":{\"render\":{\"total\":2,\"pass\":2,\"fail\":0,\"skip\":0}}}" >"${json}"
	fi'
check 'the framework verdict still arrives' '3 3 0 0' \
	"$(jq -r '.[0].cases | "\(.total) \(.pass) \(.fail) \(.skip)"' "${RUN}/results.json")"
check 'the framework report is published' 'pass' "$(published extension-test.json | jq -r .status)"

PAIR_BATCH='[{"id":"o/first","type":"document","test_mode":"suite"},{"id":"o/second","type":"document"}]'

run_batch mounts "${PAIR_BATCH}" 'exit 0'
check 'an entry mounts only its own work directory' '' \
	"$(jq -rs --arg run "${RUN}" '
		[.[] | . as $call | select(index("--name"))
			| $call[index("--name") + 1] as $name
			| "\($run)/\($name | ltrimstr("render-"))" as $own
			| range(length) | select($call[.] == "-v") | $call[. + 1]
			| select(. != "\($own):\($own)" and . != "\($run)/extension-test:\($run)/extension-test:ro")
			| "\($name)=\(.)"]
		| join(" ")' "${RUN}/calls")"

# The five calls are deps, render and framework of o/first, then deps and render of o/second.
check 'the package caches are private' '5 0' \
	"$(jq -rs --arg run "${RUN}" '
		[.[] | select(index("-i"))
			| . as $call
			| "\($run)/\($call[index("--name") + 1] | ltrimstr("render-"))/cache" as $cache
			| ["UV_CACHE_DIR=\($cache)/uv",
				"JULIA_DEPOT_PATH=\($cache)/julia:", "R_LIBS_USER=\($cache)/r-lib",
				"RIG_CACHE_DIR=\($cache)/rig"] - $call
			| length]
		| "\(length) \(add)"' "${RUN}/calls")"
check 'the size of each package cache is reported' '2' \
	"$(grep -cE '^Package cache for o/(first|second): [0-9]' "${RUN}/log" || true)"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch cache-dirs "${PAIR_BATCH}" '
	if [[ "${PHASE}" == "deps" ]]; then
		for dir in "${UV_CACHE_DIR}" "${JULIA_DEPOT_PATH%:}" "${R_LIBS_USER}" "${RIG_CACHE_DIR:-}"; do
			[[ -d "${dir}" ]] || exit 1
		done
	fi'
check 'the package caches exist before the install' 'o/first|pass|| o/second|pass||' "$(results)"

# The exit status of the framework is ignored, so it records what it saw.
# shellcheck disable=SC2016 # The container expands the payload.
run_batch cache-marker "${PAIR_BATCH}" '
	if [[ "${PHASE}" == "deps" ]]; then
		[[ ! -e "${R_LIBS_USER}/marker" ]] || exit 1
		touch "${R_LIBS_USER}/marker" || exit 1
	elif [[ "${PHASE}" == "framework" ]]; then
		if [[ -e "${R_LIBS_USER}/marker" ]]; then echo "seen"; else echo "missing"; fi >>"${GITHUB_WORKSPACE}/framework-saw"
	fi'
check 'an entry does not see the packages of another' 'o/first|pass|| o/second|pass||' "$(results)"
check 'the framework sees the packages of its entry' 'seen' "$(cat "${RUN}/framework-saw" 2>/dev/null)"

# The dependency step reads the same allowlist as the source policy.
printf 'o/second\n' >"${WORK}/allowlist.txt"
# shellcheck disable=SC2016 # The container expands the payload.
DEP_POLICY_ALLOWLIST_FILE="${WORK}/allowlist.txt" run_batch allowlist "${BATCH}" '
	if [[ "${PHASE}" == "deps" ]]; then
		echo "${EXT_ID}=${ALLOWLISTED:-}" >>"${GITHUB_WORKSPACE}/allowlisted"
	fi'
check 'only a listed entry is allowlisted' 'o/first=false o/second=true' \
	"$(paste -sd ' ' - <"${RUN}/allowlisted")"

mkdir "${WORK}/target"
touch "${WORK}/target/file"
chmod 500 "${WORK}/target"
ln -s "${WORK}/target" "${WORK}/link"
status=0
remove_tree "${WORK}/link" || status=$?
check 'remove_tree removes a symlink' '0 no' "${status} $(exists "${WORK}/link")"
check 'remove_tree keeps the target of a symlink' 'yes read-only' \
	"$(exists "${WORK}/target/file") $(if [[ -w "${WORK}/target" ]]; then echo "writable"; else echo "read-only"; fi)"

# shellcheck disable=SC2016 # The container expands the payload.
NEEDS_NEWER='
	if [[ "${PHASE}" == "clone" ]]; then
		mkdir -p "${STUB_WORKDIR}/repo/_extensions/demo"
		[[ "${STUB_WORKDIR}" == */test-1 && -n "${SECOND_FAILS:-}" ]] && exit 1
		[[ "${STUB_WORKDIR}" == */test-1 && -n "${SECOND_RUNS:-}" ]] && exit 0
		echo "quarto-required: \">=1.12.1\"" >"${STUB_WORKDIR}/repo/_extensions/demo/_extension.yml"
	fi'
SECOND_RUNS=1 run_batch newer "${BATCH}" "${NEEDS_NEWER}"
check 'an extension that needs a newer Quarto is skipped with the reason' \
	'o/first|skip|quarto-version|requires Quarto >=1.12.1 o/second|pass||' "$(results)"
check 'a skipped extension runs no container after the clone' '1' \
	"$(jq -s '[.[] | select(.[0] == "run" and index("render-test-0"))] | length' "${RUN}/calls")"
run_batch all-newer "${BATCH}" "${NEEDS_NEWER}"
check 'a batch of version skips does not fail the job' '0' "${RUN_STATUS}"
SECOND_FAILS=1 run_batch newer-and-failed "${BATCH}" "${NEEDS_NEWER}"
check 'a version skip does not hide a batch without a render' '1' "${RUN_STATUS}"

# shellcheck disable=SC2016 # The container expands the payload.
CHANNEL=q2 run_batch q2-blocking "${BATCH}" '
	if [[ "${PHASE}|${EXT_ID:-}" == "render|o/first" ]]; then
		[[ "${QUARTO_CHANNEL:-}" == "q2" ]] || exit 9
		printf "%s\n" "{\"code\":\"Q-16-3\",\"title\":\"<b>forged</b>\"}" \
			"{\"code\":\"<b>forged</b>\"}" "{\"code\":\"Q-13-4\"}" "<b>forged</b>" \
			>"${LOG_DIR}/q2-diagnostics.jsonl"
	fi'
check 'a blocking code of Quarto 2 fails an entry with exit 0' \
	'o/first|fail|render|Q-16-3 o/second|pass||' "$(results)"
check 'the other codes are in the result' '[["Q-13-4"],[]]' "$(jq -c 'map(.codes)' "${RUN}/results.json")"
check 'no text of a container is in the results' '0' "$(grep -c forged "${RUN}/results.json" || true)"
check 'each render knows its time limit' '2' \
	"$(jq -s '[.[] | select(index("QUARTO_CHANNEL=q2") and index("RUN_TIMEOUT=300"))] | length' "${RUN}/calls")"

# shellcheck disable=SC2016 # The container expands the payload.
CHANNEL=q2 run_batch q2-exit "${BATCH}" '
	[[ "${PHASE}|${EXT_ID:-}" == "render|o/first" ]] && exit 66
	[[ "${PHASE}|${EXT_ID:-}" == "render|o/second" ]] && exit 124
	exit 0'
check 'the exit code of the container gives the reason' \
	'o/first|fail|render|nothing-rendered o/second|fail|render|timeout' "$(results)"

# shellcheck disable=SC2016 # The container expands the payload.
CHANNEL=q2 run_batch q2-links "${BATCH}" '
	secret="{\"code\":\"Q-16-3\",\"title\":\"secret\"}"
	if [[ "${PHASE}|${EXT_ID:-}" == "render|o/first" ]]; then
		echo "${secret}" >"${GITHUB_WORKSPACE}/secret"
		ln -s "${GITHUB_WORKSPACE}/secret" "${LOG_DIR}/q2-diagnostics.jsonl"
	elif [[ "${PHASE}|${EXT_ID:-}" == "render|o/second" ]]; then
		mkdir "${GITHUB_WORKSPACE}/other"
		echo "${secret}" >"${GITHUB_WORKSPACE}/other/q2-diagnostics.jsonl"
		rm -rf "${STUB_WORKDIR}/logs"
		ln -s "${GITHUB_WORKSPACE}/other" "${STUB_WORKDIR}/logs"
	fi'
check 'linked diagnostics are not read, and give a result' 'o/first|pass|| o/second|pass||' "$(results)"
check 'the target of linked diagnostics is not published' '' "$(grep -rl secret "${RUN}/logs" || true)"

# shellcheck disable=SC2016 # The container expands the payload.
run_batch q1-diagnostics "${BATCH}" '
	[[ "${PHASE}" == "render" ]] && echo "{\"code\":\"Q-16-3\"}" >"${LOG_DIR}/q2-diagnostics.jsonl"
	exit 0'
check 'the diagnostics do not count for Quarto 1' 'o/first|pass|| o/second|pass||' "$(results)"
check 'a Quarto 1 result has no codes' 'false' "$(jq 'any(has("codes"))' "${RUN}/results.json")"

# Print the phases of the containers of an entry in the last batch, in order.
phases_of() {
	awk -v entry="-$1" 'index($1, entry) { print $2 }' "${RUN}/phases" | paste -sd ' ' -
}

phase_count() {
	grep -c " $1\$" "${RUN}/phases" || true
}

# Print a jq filter of the comparison of an entry in the last batch.
comparison_of() {
	jq -r --arg id "$1" ".[] | select(.id == \$id) | .comparison | $2" "${RUN}/results.json"
}

result_of() {
	jq -r --arg id "$1" '.[] | select(.id == $id) | "\(.id)|\(.status)|\(.stage)|\(.failure_reason)"' "${RUN}/results.json"
}

results_and_state() {
	echo "$(result_of "$1") $(comparison_of "$1" .state)"
}

# Print whether the comparison of the first entry has no network and a
# read-only root, and how many of its mounts are read-only.
compare_options() {
	jq -rs '[.[] | select(index("compare-test-0") and .[0] == "run")][0]
		| . as $call
		| "\($call[index("--network") + 1] == "none") \(index("--read-only") != null) \([.[] | select(endswith(":ro"))] | length)"' \
		"${RUN}/calls"
}

# Print the first mount of the Quarto 1 container of the first entry.
reference_mount() {
	jq -rs '[.[] | select(index("QUARTO_CHANNEL=reference"))][0] | .[index("-v") + 1]' "${RUN}/calls"
}

# The containers of a batch where every comparison finishes. Set BREAK to shell
# code that runs first.
# shellcheck disable=SC2016 # The container expands the payload.
COMPARED='
	case "${PHASE}" in
	clone)
		mkdir -p "${STUB_WORKDIR}/repo"
		echo "title: x" >"${STUB_WORKDIR}/repo/_quarto.yml"
		;;
	esac
	eval "${BREAK:-}"
	case "${PHASE}" in
	declare) echo "quarto-required: x" >>"${STUB_WORKDIR}/repo/_quarto.yml" ;;
	render)
		# A real container cannot reach the target of a link.
		rm -f "${STUB_WORKDIR}/render-plan.jsonl"
		echo "{\"render\":1}" >"${STUB_WORKDIR}/render-plan.jsonl"
		;;
	reference)
		if grep -q quarto-required "${STUB_WORKDIR}/repo/_quarto.yml"; then echo "yes"; else echo "no"; fi \
			>"${GITHUB_WORKSPACE}/reference-saw-key"
		cp "${STUB_WORKDIR}/render-plan.jsonl" "${GITHUB_WORKSPACE}/reference-plan"
		echo "from Quarto 1" >"${LOG_DIR}/reference.log"
		;;
	compare)
		echo "the report" >&2
		echo "{\"state\":\"done\",\"outputs\":{\"expected\":1,\"missing\":0},\"extra\":\"forged\",\"quarto_1_version\":\"forged\"}"
		;;
	esac'

CHANNEL=q2 run_batch compared "${BATCH}" "${COMPARED}"
check 'the containers of a Quarto 2 entry' 'clone deps declare render reference compare' "$(phases_of test-0)"
check 'a clean render has a comparison' 'done 1.11.9' "$(comparison_of o/first '"\(.state) \(.quarto_1_version)"')"
check 'forged text is not in the results' '0' "$(grep -c forged "${RUN}/results.json" || true)"
check 'the comparison has no network and cannot write' 'true true 2' "$(compare_options)"
check 'the comparison gets the render directory' '["/quarto-2","/quarto-1","repo"]' \
	"$(jq -c 'select(index("compare-test-0") and .[0] == "run") | .[-3:]' "${RUN}/calls")"
check 'the reference is mounted at the path of the entry' "${RUN}/reference-0:${RUN}/test-0" "$(reference_mount)"
check 'the reference does not get the added key' 'no' "$(cat "${RUN}/reference-saw-key")"
check 'the reference gets the list of renders' '{"render":1}' "$(cat "${RUN}/reference-plan")"
check 'both trees are removed' 'no no' "$(exists "${RUN}/test-0") $(exists "${RUN}/reference-0")"
check 'the log of Quarto 1 is published' 'from Quarto 1' "$(cat "${RUN}/logs/o/first/q2/2.0.56/reference.log")"
check 'the report of the comparison is published' 'the report' "$(cat "${RUN}/logs/o/first/q2/2.0.56/comparison.log")"
check 'the version of Quarto 1 is asked one time' '1' "$(grep -c '"quarto","--version"' "${RUN}/calls")"

run_batch quarto-1 "${BATCH}" "${COMPARED}"
check 'a Quarto 1 channel has no new container' 'clone deps render' "$(phases_of test-0)"
check 'a Quarto 1 result has no comparison' 'false' "$(jq 'any(has("comparison"))' "${RUN}/results.json")"

# Run a Quarto 2 batch where the containers of the first entry also run a code.
# Arguments:
#   $1 - Name of the workspace
#   $2 - Phase in which the code runs
#   $3 - Shell code
run_broken() {
	BREAK="[[ \"\${PHASE} \${STUB_WORKDIR##*-}\" != \"$2 0\" ]] || { $3; }" \
		CHANNEL=q2 run_batch "$1" "${BATCH}" "export BREAK; ${COMPARED}"
}

run_broken render-fails render 'exit 1'
check 'a failed render has no comparison and no reference' 'null 1' "$(comparison_of o/first .) $(phase_count reference)"
check 'the copy of a failed render is removed' 'no' "$(exists "${RUN}/reference-0")"

run_broken declare-fails declare 'exit 1'
check 'a project file that cannot take the key is not a failure' 'o/first|pass|| done' "$(results_and_state o/first)"

for code in 1 124; do
	run_broken "reference-${code}" reference "exit ${code}"
	check "a reference that ends with ${code}" 'o/first|pass|| no-reference' "$(results_and_state o/first)"
	run_broken "compare-${code}" compare "echo '{\"state\":\"done\"}'; exit ${code}"
	check "a comparison that ends with ${code}" 'o/first|pass|| not-comparable' "$(results_and_state o/first)"
done
check 'the next entry keeps its comparison' 'o/second|pass|| done' "$(results_and_state o/second)"

run_broken compare-text compare 'echo "<b>forged</b>"; exit 0'
check 'an answer that is not JSON' 'o/first|pass|| not-comparable' "$(results_and_state o/first)"
run_broken compare-twice compare 'echo "{\"state\":\"done\"}"'
check 'an answer with two values' 'o/first|pass|| not-comparable' "$(results_and_state o/first)"
run_broken compare-large compare 'head -c 3000000 /dev/zero | tr "\0" " " | tee /dev/stderr'
check 'an answer above the limit' 'o/first|pass|| not-comparable' "$(results_and_state o/first)"
check 'the published report has a size limit' '1048576' \
	"$(wc -c <"${RUN}/logs/o/first/q2/2.0.56/comparison.log" | tr -d ' ')"

# shellcheck disable=SC2016 # The container expands the payload.
run_broken linked-plan render '
	echo "{}" >"${GITHUB_WORKSPACE}/secret"
	ln -s "${GITHUB_WORKSPACE}/secret" "${STUB_WORKDIR}/render-plan.jsonl"
	exit 0'
check 'a linked list of renders is not copied' 'no-reference 1' "$(comparison_of o/first .state) $(phase_count reference)"

# shellcheck disable=SC2016 # The container expands the payload.
run_broken large-plan render 'head -c 1048577 /dev/zero >"${STUB_WORKDIR}/render-plan.jsonl"; exit 0'
check 'a large list of renders is not copied' 'no-reference 1' "$(comparison_of o/first .state) $(phase_count reference)"

# shellcheck disable=SC2016 # The container expands the payload.
run_broken planted-plan deps 'ln -s "${GITHUB_WORKSPACE}/keep" "${STUB_WORKDIR}/render-plan.jsonl"'
check 'the list of renders is not written through a link' 'keep' "$(cat "${RUN}/keep")"

# A link in place of the package cache would mount its target.
# shellcheck disable=SC2016 # The container expands the payload.
run_broken linked-cache render '
	rm -rf "${STUB_WORKDIR}/cache"
	ln -s "${GITHUB_WORKSPACE}" "${STUB_WORKDIR}/cache"'
check 'a linked package cache is not mounted' 'no-reference 1' "$(comparison_of o/first .state) $(phase_count reference)"

# shellcheck disable=SC2016 # The container expands the payload.
run_broken unreadable-tree deps '
	mkdir -p "${STUB_WORKDIR}/repo/locked"
	echo "x" >"${STUB_WORKDIR}/repo/locked/file"
	chmod 000 "${STUB_WORKDIR}/repo/locked/file"'
check 'a tree that cannot be read has no reference' 'o/first|pass|| no-reference' "$(results_and_state o/first)"
check 'a tree that cannot be read does not stop the batch' 'o/second|pass||' "$(result_of o/second)"
check 'a copy that is not complete is removed' 'no' "$(exists "${RUN}/reference-0")"

finish
