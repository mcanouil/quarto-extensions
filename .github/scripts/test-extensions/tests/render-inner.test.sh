#!/usr/bin/env bash
# Tests for the document discovery and the _extensions links of
# render-inner.sh. Run directly: tests/render-inner.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "${WORK}"' EXIT

# The stub has no format to report, so each document is rendered one time.
mkdir -p "${WORK}/bin"
cat >"${WORK}/bin/quarto" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == "render" ]] || exit 1
[[ "$2" == --* ]] && set -- render project
echo "$2" >>"${WORKDIR}/rendered"
STUB
chmod +x "${WORK}/bin/quarto"

# Make a repository with one extension, "demo".
# Sets ENTRY to the work directory of the entry.
# Arguments:
#   $1 - Name of the entry
#   $@ - Files to create, empty
make_repo() {
	ENTRY="${WORK}/$1"
	shift
	mkdir -p "${ENTRY}/logs" "${ENTRY}/repo/_extensions/demo"
	touch "${ENTRY}/repo/_extensions/demo/_extension.yml"
	local file
	for file in "$@"; do
		mkdir -p "$(dirname "${ENTRY}/repo/${file}")"
		touch "${ENTRY}/repo/${file}"
	done
}

# Run the script on the current entry, and print the documents it rendered.
# Arguments:
#   $1 - Render directory, relative to the repository (default: its root)
render() {
	(
		cd "${ENTRY}/repo/${1:-.}"
		PATH="${WORK}/bin:${PATH}" EXT_TYPE=example EXT_ID=o/a WORKDIR="${ENTRY}" \
			LOG_DIR="${ENTRY}/logs" IMAGE_VENV="${WORK}/none" bash "${HERE}/../render-inner.sh"
	) >&2
	sort "${ENTRY}/rendered" 2>/dev/null | paste -sd ' ' -
}

# Print where the _extensions link of a directory points.
link_of() {
	readlink "${ENTRY}/repo/$1/_extensions" || echo "no link"
}

make_repo tests-out example.qmd tests/a.qmd tests/fixtures/b.qmd
check 'documents in tests/ are left out' './example.qmd' "$(render)"

make_repo nested-tests example.qmd sub/tests/a.qmd
check 'only the tests/ at the root is left out' './example.qmd ./sub/tests/a.qmd' "$(render)"

make_repo tests-only tests/a.qmd
check 'tests/ is rendered when there is nothing else' './tests/a.qmd' "$(render)"

make_repo docs-and-tests docs/index.qmd tests/a.qmd
check 'tests/ comes before docs/' './tests/a.qmd' "$(render)"

make_repo docs-only docs/index.qmd
check 'docs/ is rendered when there is nothing else' './docs/index.qmd' "$(render)"

make_repo extension-document example.qmd _extensions/demo/template.qmd
check 'documents of the extension are left out' './example.qmd' "$(render)"

# The script of the pre-render makes the copy, so only the comment names it.
make_repo comment site/a.qmd
printf 'project:\n  # Copies ../_extensions here (see the script)\n  pre-render: copy.py\n' \
	>"${ENTRY}/repo/site/_quarto.yml"
render >/dev/null
check 'a project that names _extensions in a comment gets no link' 'no link' "$(link_of site)"

make_repo managed examples/a.qmd
printf 'project:\n  pre-render: cp -R ../_extensions .\n' >"${ENTRY}/repo/examples/_quarto.yml"
render >/dev/null
check 'a project that copies _extensions gets no link' 'no link' "$(link_of examples)"

make_repo below templates/site/_quarto.yml
check 'a project below the root is rendered' 'project' "$(render templates/site)"
check 'a project below the root gets the extensions of the repository' \
	"${ENTRY}/repo/_extensions" "$(link_of templates/site)"

make_repo nearest sub/_extensions/other/_extension.yml sub/site/_quarto.yml
render sub/site >/dev/null
check 'the nearest _extensions wins' "${ENTRY}/repo/sub/_extensions" "$(link_of sub/site)"

make_repo outside site/_quarto.yml
rm -rf "${ENTRY}/repo/_extensions"
mkdir "${ENTRY}/_extensions"
render site >/dev/null
check 'the search stops at the repository' 'no link' "$(link_of site)"

make_repo below-managed site/a.qmd
printf 'project:\n  pre-render: cp -R ../_extensions .\n' >"${ENTRY}/repo/site/_quarto.yml"
render site >/dev/null
check 'a project below the root that copies _extensions gets no link' 'no link' "$(link_of site)"

finish
