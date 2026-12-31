#!/usr/bin/env bash
# Tests for quarto-required.sh. Run directly: tests/quarto-required.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"
# shellcheck source=SCRIPTDIR/../quarto-required.sh
source "${HERE}/../quarto-required.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Write a manifest with one quarto-required line.
# Arguments:
#   $1 - Directory of the extension
#   $2 - Text after "quarto-required:"
manifest() {
	mkdir -p "$1"
	printf 'title: Demo\nquarto-required:%s\ncontributes:\n  filters: [a.lua]\n' "$2" >"$1/_extension.yml"
}

# Print the version read from a repository with one manifest.
required_from() {
	rm -rf "${WORK}/one"
	manifest "${WORK}/one/_extensions/demo" "$1"
	required_quarto_version "${WORK}/one"
}

check 'double quotes' '1.12.1' "$(required_from ' ">=1.12.1"')"
check 'single quotes and a space' '1.8.0' "$(required_from " '>= 1.8.0'")"
check 'no quotes and two numbers' '1.11' "$(required_from ' >=1.11')"
check 'a comment after the value' '1.9.0' "$(required_from ' ">=1.9.0" # note')"
check 'a Windows line end' '1.9.0' "$(required_from $' ">=1.9.0"\r')"
check 'another operator is ignored' '' "$(required_from ' "^1.4.0"')"
check 'a range is ignored' '' "$(required_from ' ">=1.4.0 <2.0.0"')"
check 'a repository without extensions' '' "$(required_quarto_version "${WORK}/none")"

repo="${WORK}/several"
manifest "${repo}/_extensions/a" ' ">=1.9.38"'
manifest "${repo}/_extensions/owner/b" ' ">=1.11.2"'
manifest "${repo}/_extensions/a/_extensions/owner/c" ' ">=1.99.0"'
check 'the highest version wins, and a bundled extension is not read' \
	'1.11.2' "$(required_quarto_version "${repo}")"

repo="${WORK}/alternative"
manifest "${repo}/_extensions/a" ' ">=1.9.38"'
mv "${repo}/_extensions/a/_extension.yml" "${repo}/_extensions/a/_extension.yaml"
check 'the .yaml name is read' '1.9.38' "$(required_quarto_version "${repo}")"

manifest "${WORK}/target/demo" ' ">=1.99.0"'
mkdir -p "${WORK}/link-root" "${WORK}/link-dir/_extensions" "${WORK}/link-owner/_extensions" \
	"${WORK}/link-file/_extensions/demo"
ln -s "${WORK}/target" "${WORK}/link-root/_extensions"
ln -s "${WORK}/target/demo" "${WORK}/link-dir/_extensions/demo"
ln -s "${WORK}/target" "${WORK}/link-owner/_extensions/owner"
ln -s "${WORK}/target/demo/_extension.yml" "${WORK}/link-file/_extensions/demo/_extension.yml"
for name in link-root link-dir link-owner link-file; do
	check "a symbolic link is refused (${name})" '' "$(required_quarto_version "${WORK}/${name}")"
done

too_old() {
	if quarto_too_old "$1" "$2"; then echo "yes"; else echo "no"; fi
}
check 'an older release is too old' 'yes' "$(too_old 1.11.10 1.12.1)"
check 'the same version is not too old' 'no' "$(too_old 1.12.1 1.12.1)"
check 'numbers are compared, not text' 'no' "$(too_old 1.11.10 1.9.38)"
check 'two numbers match the first patch' 'no' "$(too_old 1.12.0 1.12)"
check 'no requirement is never too old' 'no' "$(too_old 1.11.10 '')"
check 'an unknown Quarto version is never too old' 'no' "$(too_old unknown 1.12.1)"

finish
