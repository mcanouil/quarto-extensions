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
unset EXT_TYPE EXT_ID
PHASE=""
[[ "$*" == *"git clone"* ]] && PHASE="clone"
while [[ $# -gt 0 ]]; do
	case "$1" in
	-e)
		export "${2?}"
		shift
		;;
	-v)
		[[ "$2" == *extension-test* ]] && PHASE="framework"
		shift
		;;
	esac
	shift
done
if [[ -z "${PHASE}" ]]; then
	if [[ -n "${EXT_TYPE:-}" ]]; then PHASE="render"; else PHASE="deps"; fi
fi
export PHASE STUB_WORKDIR="${HOME}"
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
chmod +x "${WORK}/bin/docker" "${WORK}/bin/timeout"

# Run the clone and render scripts on one batch in a new workspace.
# Sets RUN to the workspace and RUN_STATUS to the exit status.
# Arguments:
#   $1 - Name of the workspace
#   $2 - Content of extensions-batch.json
#   $3 - Shell code that each container runs, with PHASE (clone, deps, render
#        or framework), STUB_WORKDIR, STUB_STDIN and the -e pairs in its
#        environment
run_batch() {
	RUN="${WORK}/$1"
	RUN_STATUS=0
	mkdir -p "${RUN}/extension-test/_extensions/extension-test"
	touch "${RUN}/extension-test/_extensions/extension-test/run.lua" "${RUN}/calls"
	printf '%s' "$2" >"${RUN}/extensions-batch.json"
	(
		cd "${RUN}"
		export PATH="${WORK}/bin:${PATH}" QUARTO_CHANNEL=release GITHUB_WORKSPACE="${RUN}" \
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

mkdir "${WORK}/target"
touch "${WORK}/target/file"
chmod 500 "${WORK}/target"
ln -s "${WORK}/target" "${WORK}/link"
status=0
remove_tree "${WORK}/link" || status=$?
check 'remove_tree removes a symlink' '0 no' "${status} $(exists "${WORK}/link")"
check 'remove_tree keeps the target of a symlink' 'yes read-only' \
	"$(exists "${WORK}/target/file") $(if [[ -w "${WORK}/target" ]]; then echo "writable"; else echo "read-only"; fi)"

finish
