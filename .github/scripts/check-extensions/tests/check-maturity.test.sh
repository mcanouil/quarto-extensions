#!/usr/bin/env bash
# Tests for check-maturity.sh. Run directly: tests/check-maturity.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../check-maturity.sh"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Install a stub sleep, so that retries do not wait, and a stub gh in
# ${WORK}/bin that answers the repository endpoint from repo.json, and
# applies --jq to the canned response as gh does.
install_gh() {
	mkdir -p "${WORK}/bin"
	cat >"${WORK}/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1 $2" != "api repos/owner/repo" ]]; then
	echo "unexpected gh call: $*" >&2
	exit 1
fi
if [[ -e "${STUB_DIR}/fail" ]]; then
	echo "gh: simulated failure" >&2
	exit 1
fi
filter="."
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
	if [[ "${args[i]}" == "--jq" ]]; then
		filter="${args[i + 1]}"
	fi
done
jq -r "${filter}" "${STUB_DIR}/repo.json"
STUB
	chmod +x "${WORK}/bin/gh"
	printf '#!/usr/bin/env bash\nexit 0\n' >"${WORK}/bin/sleep"
	chmod +x "${WORK}/bin/sleep"
}

# Run check-maturity.sh for one entry and print "<exit> <errors>".
# Arguments:
#   $1 - Age of the repository in days
#   $2 - Days since the last push, or null for a repository without a push
#   $3 - true when the repository is archived
#   $4 - Optional "fail" to make the gh call fail
run_check() {
	jq -n --argjson age "$1" --argjson idle "$2" --argjson archived "$3" '{
		created_at: (now - $age * 86400 | todate),
		pushed_at: (if $idle == null then null else (now - $idle * 86400 | todate) end),
		archived: $archived
	}' >"${WORK}/repo.json"
	: >"${WORK}/output"
	rm -f "${WORK}/fail"
	if [[ "${4:-}" == "fail" ]]; then
		: >"${WORK}/fail"
	fi
	printf 'owner/repo\n' >"${WORK}/extensions.csv"
	local status=0
	STUB_DIR="${WORK}" PATH="${WORK}/bin:${PATH}" \
		CSV_FILE="${WORK}/extensions.csv" GITHUB_OUTPUT="${WORK}/output" \
		DIFF="$(printf 'owner/repo\n' | base64)" \
		"${BASH}" "${SCRIPT}" >/dev/null 2>&1 || status=$?
	printf '%s %s' "${status}" "$(sed -n 's/^errors=//p' "${WORK}/output")"
}

# Print the error for a repository of the given age, with the date on which
# it becomes old enough.
# Arguments:
#   $1 - Age of the repository in days
young_error() {
	local eligible
	eligible=$(jq -rn --argjson age "$1" 'now + (30 - $age) * 86400 | todate[:10]')
	printf '1 [{"line":"1","message":"Repository was created %s days ago. It must be at least 30 days old. The pull request stays on hold, and the check runs again by itself on %s or the day after."}]' "$1" "${eligible}"
}

install_gh

check "an old and active repository raises nothing" \
	'0 []' \
	"$(run_check 400 3 false)"

check "a repository of exactly 30 days raises nothing" \
	'0 []' \
	"$(run_check 30 1 false)"

check "a repository of 29 days is too young" \
	"$(young_error 29)" \
	"$(run_check 29 1 false)"

check "a repository created today is too young" \
	"$(young_error 0)" \
	"$(run_check 0 0 false)"

check "a last push 365 days ago raises nothing" \
	'0 []' \
	"$(run_check 800 365 false)"

check "a last push 366 days ago is inactive" \
	'1 [{"line":"1","message":"Repository had no push for 366 days. It must have a push in the last 365 days."}]' \
	"$(run_check 800 366 false)"

check "an old repository without a push is inactive" \
	'1 [{"line":"1","message":"Repository had no push for 800 days. It must have a push in the last 365 days."}]' \
	"$(run_check 800 null false)"

check "an archived repository is rejected" \
	'1 [{"line":"1","message":"Repository is archived."}]' \
	"$(run_check 800 3 true)"

check "a failing metadata call is an error" \
	'1 [{"line":"1","message":"Could not retrieve repository metadata to verify its age and activity."}]' \
	"$(run_check 800 3 false fail)"

finish
