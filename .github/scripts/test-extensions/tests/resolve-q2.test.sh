#!/usr/bin/env bash
# Tests for resolve-q2.sh. Run directly: tests/resolve-q2.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# gh answers with the tag of the case, and "downloads" an archive with known
# content. minisign fails when the case says so, or when the key is not the key
# of the Quarto 2 releases, and prints the trusted comment of the case.
mkdir -p "${WORK}/bin"
cat >"${WORK}/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "api" ]]; then
	printf '%s\n' "${STUB_TAG}"
	exit 0
fi
while (($# > 0)); do
	case "$1" in
	--dir) dir="$2" ;;
	--pattern) printf 'archive' >"${dir}/$2" ;;
	esac
	shift
done
STUB
cat >"${WORK}/bin/minisign" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == *"-P RWR2A9ILpZX1kVF3Q6uk5TRus8FDM25H2F+KKKHEuqlxv+JJSLyPalvN"* ]] || exit 1
[[ "${STUB_SIGNATURE}" == "good" ]] || exit 1
printf '%s\n' "${STUB_COMMENT}"
STUB
chmod +x "${WORK}/bin/gh" "${WORK}/bin/minisign"

# Resolve a release with the given tag, signature state and trusted comment, and
# print the exit status, then each line the script wrote to GITHUB_OUTPUT.
run_resolve() {
	local output="${WORK}/output" status=0
	: >"${output}"
	PATH="${WORK}/bin:${PATH}" GH_TOKEN=stub GITHUB_OUTPUT="${output}" \
		STUB_TAG="$1" STUB_SIGNATURE="$2" STUB_COMMENT="$3" \
		bash "${HERE}/../resolve-q2.sh" >"${WORK}/log" 2>&1 || status=$?
	printf '%s' "${status}"
	sed 's/^/ /' "${output}" | tr -d '\n'
}

# The SHA-256 of the text "archive".
SHA256=0eb3e36bfb24dcd9bb1d1bece1531216b59539a8fde17ee80224af0653c92aa3
FILE=q2-2.0.56-linux_amd64.tar.gz

check 'a good release gives its version and the hash of the file' \
	"0 version=2.0.56 sha256=${SHA256}" "$(run_resolve v2.0.56 good "${FILE}")"
check 'a bad signature stops the run' '1' \
	"$(run_resolve v2.0.56 bad "${FILE}")"
check 'a bad signature is reported' "::error::The signature of '${FILE}' is not valid." \
	"$(cat "${WORK}/log")"
check 'a signature for another file stops the run' '1' \
	"$(run_resolve v2.0.56 good q2-2.0.55-linux_amd64.tar.gz)"
check 'a signature for another file is reported' \
	"::error::The signature of '${FILE}' is for 'q2-2.0.55-linux_amd64.tar.gz'." \
	"$(cat "${WORK}/log")"
check 'a pre-release tag stops the run' '1' \
	"$(run_resolve v2.1.0-rc.1 good q2-2.1.0-rc.1-linux_amd64.tar.gz)"
check 'a pre-release tag is reported' "::error::Unexpected Quarto 2 release tag 'v2.1.0-rc.1'." \
	"$(cat "${WORK}/log")"

finish
