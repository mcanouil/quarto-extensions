#!/usr/bin/env bash
# Tests for hold.sh. Run directly: tests/hold.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../hold.sh"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Install a stub sleep, so that retries do not wait, and a stub gh in
# ${WORK}/bin. It answers each endpoint from a JSON file in ${STUB_DIR}, fails
# when the file is missing, and applies --jq as gh does. It writes each label
# change to ${STUB_DIR}/log.
# Responses: prs.json (gh pr list), files-<pr>.json, events-<pr>.json,
# repo-<owner>-<name>.json.
install_gh() {
	mkdir -p "${WORK}/bin"
	cat >"${WORK}/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1 $2" == "pr edit" ]]; then
	case "$*" in
	*"--add-label Status: Blocked :lock:"*) echo "$3 add" >>"${STUB_DIR}/log" ;;
	*"--remove-label Status: Blocked :lock:"*) echo "$3 remove" >>"${STUB_DIR}/log" ;;
	*) echo "unexpected gh call: $*" >&2; exit 1 ;;
	esac
	exit 0
fi
file=""
filter="."
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
	case "${args[i]}" in
	--jq) filter="${args[i + 1]}" ;;
	repos/base/listing/pulls/*/files) file="${args[i]#repos/base/listing/pulls/}"; file="files-${file%/files}.json" ;;
	repos/base/listing/issues/*/events) file="${args[i]#repos/base/listing/issues/}"; file="events-${file%/events}.json" ;;
	repos/*/*) file="${args[i]#repos/}"; file="repo-${file/\//-}.json" ;;
	esac
done
if [[ "$1 $2" == "pr list" ]]; then
	file="prs.json"
fi
if [[ -z "${file}" || ! -e "${STUB_DIR}/${file}" ]]; then
	echo "gh: no response for: $*" >&2
	exit 1
fi
jq -r "${filter}" "${STUB_DIR}/${file}"
STUB
	chmod +x "${WORK}/bin/gh"
	printf '#!/usr/bin/env bash\nexit 0\n' >"${WORK}/bin/sleep"
	chmod +x "${WORK}/bin/sleep"
}

# Remove every canned response and the log.
reset() {
	rm -f "${WORK}"/*.json "${WORK}/log"
	printf '[]' >"${WORK}/prs.json"
}

# Record a repository of the given age.
# Arguments:
#   $1 - owner/repo
#   $2 - Age in days
repo() {
	jq -n --argjson age "$2" '{created_at: (now - $age * 86400 | todate)}' \
		>"${WORK}/repo-${1/\//-}.json"
}

# Record an open pull request that carries the hold label.
# Arguments:
#   $1 - Pull request number
#   $2 - Type of the actor that added the label: Bot or User
#   $3... - Lines that the pull request adds to the listing
pull_request() {
	local number="$1" actor="$2"
	shift 2
	jq --argjson number "${number}" '. += [{number: $number}]' "${WORK}/prs.json" >"${WORK}/prs.tmp"
	mv "${WORK}/prs.tmp" "${WORK}/prs.json"
	jq -n --arg actor "${actor}" '[
		{event: "labeled", label: {name: "Status: Blocked :lock:"}, actor: {type: "User"}},
		{event: "unlabeled", label: {name: "Status: Blocked :lock:"}, actor: {type: "User"}},
		{event: "labeled", label: {name: "Type: Valorisation :tada:"}, actor: {type: "Bot"}},
		{event: "labeled", label: {name: "Status: Blocked :lock:"}, actor: {type: $actor}},
		{event: "labeled", label: {name: "other"}, actor: {type: "User"}}
	]' >"${WORK}/events-${number}.json"
	jq -n --arg patch "$(printf '@@ -1,2 +1,3 @@\n a/b\n-c/d\n' && printf '+%s\n' "$@")" '[
		{filename: "README.md", patch: "@@ -1 +1 @@\n+young/readme"},
		{filename: "extensions/quarto-extensions.csv", patch: $patch}
	]' >"${WORK}/files-${number}.json"
}

# Run hold.sh and print the label changes on one line.
run_hold() {
	STUB_DIR="${WORK}" PATH="${WORK}/bin:${PATH}" \
		CSV_FILE="extensions/quarto-extensions.csv" GITHUB_REPOSITORY="base/listing" \
		"${BASH}" "${SCRIPT}" "$@" >/dev/null 2>&1 || echo "exit $?" >>"${WORK}/log"
	if [[ -e "${WORK}/log" ]]; then
		paste -sd, "${WORK}/log"
	fi
}

install_gh
repo_fixtures() {
	reset
	repo young/readme 1
	repo young/repo 29
	repo old/repo 30
}

repo_fixtures
pull_request 7 Bot young/repo
check "apply holds a pull request that adds a young repository" \
	'7 add' "$(run_hold apply 7)"

repo_fixtures
pull_request 7 Bot old/repo/sub/dir
check "apply leaves a pull request that adds an old repository" \
	'' "$(run_hold apply 7)"

repo_fixtures
pull_request 7 Bot old/repo young/repo
check "apply holds when one of the added repositories is young" \
	'7 add' "$(run_hold apply 7)"

repo_fixtures
pull_request 7 Bot gone/repo
check "apply leaves a pull request whose repository cannot be read" \
	'' "$(run_hold apply 7)"

repo_fixtures
pull_request 7 Bot '../../young/repo' 'young' 'old/repo'
check "apply ignores lines that are not owner/repo" \
	'' "$(run_hold apply 7)"

repo_fixtures
pull_request 7 Bot old/repo
check "release frees a pull request whose repositories are old enough" \
	'7 remove' "$(run_hold release)"

repo_fixtures
pull_request 7 Bot old/repo young/repo
check "release keeps a pull request with a young repository" \
	'' "$(run_hold release)"

repo_fixtures
pull_request 7 User old/repo
check "release keeps a pull request that a person blocked" \
	'' "$(run_hold release)"

repo_fixtures
pull_request 7 Bot old/repo gone/repo
check "release keeps a pull request whose repository cannot be read" \
	'' "$(run_hold release)"

repo_fixtures
pull_request 7 Bot old/repo
rm "${WORK}/files-7.json"
check "release keeps a pull request whose files cannot be read" \
	'' "$(run_hold release)"

repo_fixtures
pull_request 7 Bot young/repo
pull_request 8 Bot old/repo
pull_request 9 User old/repo
check "release handles each pull request on its own" \
	'8 remove' "$(run_hold release)"

repo_fixtures
check "release does nothing without a held pull request" \
	'' "$(run_hold release)"

repo_fixtures
check "an unknown command fails" \
	'exit 2' "$(run_hold frobnicate)"

finish
