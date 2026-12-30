#!/usr/bin/env bash
# Tests for dependency-policy.sh. Run directly: tests/dependency-policy.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Print the exit status of the policy for a renv.lock with the content $1.
verdict() {
	local status=0
	printf '%s' "$1" >"${WORK}/renv.lock"
	(cd "${WORK}" && EXT_ID=o/x DEP_POLICY_ALLOWLIST_FILE=/dev/null \
		bash "${HERE}/../dependency-policy.sh" >/dev/null 2>&1) || status=$?
	echo "${status}"
}

lock() {
	printf '{"Packages":{"a":{"Package":"a","Source":"%s"}}}' "$1"
}

check "a registry source passes" 0 "$(verdict "$(lock Repository)")"
check "a lock file with no packages passes" 0 "$(verdict '{}')"
check "a repository source is refused" 1 "$(verdict "$(lock GitHub)")"
check "a padded source is refused" 1 "$(verdict "$(lock ' GitHub ')")"
check "a source with a line break is refused" 1 "$(verdict "$(lock 'GitHub\n')")"
check "a lock file that is not JSON is refused" 1 "$(verdict '{"Packages":{},}')"
check "an empty lock file is refused" 1 "$(verdict '')"
check "a source that is not text is refused" 1 "$(verdict '{"Packages":{"a":{"Source":1}}}')"

finish
