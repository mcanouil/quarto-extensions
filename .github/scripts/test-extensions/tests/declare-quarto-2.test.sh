#!/usr/bin/env bash
# Tests for the Quarto 2 declaration in the project files. Run directly:
# tests/declare-quarto-2.test.sh
# Needs PyYAML.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../declare-quarto-2.py"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

ROOT="${WORK}/root"
KEY='quarto-required: "^2"'

# Start a case with an empty root.
fresh() {
	rm -rf "${ROOT}"
	mkdir -p "${ROOT}"
}

# Run the script on the root, and print its messages.
declare_2() {
	python3 -I - "${ROOT}" <"${SCRIPT}"
}

# Print a file of the root, then a dot, which keeps the last newlines.
# Arguments:
#   $1 - Path below the root
content() {
	cat "${ROOT}/$1"
	printf .
}

# Run the script on one _quarto.yml, and print the file as content does.
# Arguments:
#   $1 - Content of the file
after() {
	fresh
	printf '%s' "$1" >"${ROOT}/_quarto.yml"
	declare_2 >/dev/null
	content _quarto.yml
}

# Count the files below the root that got the key.
declared_count() {
	declare_2 | grep -c '^Declared ' || true
}

# Put a project file without the key at each path.
# Arguments:
#   $@ - Paths below the root
projects() {
	local path
	for path in "$@"; do
		mkdir -p "$(dirname "${ROOT}/${path}")"
		printf 'project: {}\n' >"${ROOT}/${path}"
	done
}

check 'no key' $'project:\n  type: default\n'"${KEY}"$'\n.' "$(after $'project:\n  type: default\n')"
check 'no last newline' $'project: {}\n'"${KEY}"$'\n.' "$(after 'project: {}')"
check 'an empty file' "${KEY}"$'\n.' "$(after '')"
check 'only a comment' $'# nothing\n'"${KEY}"$'\n.' "$(after $'# nothing\n')"
check 'CRLF line ends stay' $'project: {}\r\n'"${KEY}"$'\r\n.' "$(after $'project: {}\r\n')"

for kept in 'quarto-required: ">=1.11"' '"quarto-required": ">=1.11"' 'quarto-required : ">=1.11"' \
	$'  project: {}\n  quarto-required: ">=1.11"' '{project: {}, quarto-required: ">=1.11"}'; do
	check "a key already there: ${kept}" "${kept}." "$(after "${kept}")"
done
for kept in '{project: {}}' $'  project: {}' $'project: {}\n...' '- a' 'a: [' 'a: !x 1' 'date: 2026-13-45'; do
	check "a file that cannot take the key: ${kept}" "${kept}." "$(after "${kept}")"
done

check 'a nested key does not count' $'project:\n  '"${KEY}"$'\n'"${KEY}"$'\n.' \
	"$(after $'project:\n  quarto-required: "^2"\n')"

fresh
projects _quarto.yml
declare_2 >/dev/null
once="$(content _quarto.yml)"
declare_2 >/dev/null
check 'a second run changes nothing' "${once}" "$(content _quarto.yml)"

fresh
projects _quarto.yml sub/_quarto.yaml sub/nested/_quarto.yml docs/_quarto.yml tests/_quarto.yml
check 'both spellings, nested, docs/ and tests/' '5' "$(declared_count)"

fresh
projects a/_quarto.yml
mkdir -p "${ROOT}/b"
printf '%s\n' '- a' >"${ROOT}/b/_quarto.yml"
check 'the messages name each file' \
	'Could not declare Quarto 2 in b/_quarto.yml.|Declared Quarto 2 in a/_quarto.yml.' \
	"$(declare_2 | sort | paste -sd'|' -)"

fresh
printf 'project: {}\n' >"${WORK}/target.yml"
ln -s "${WORK}/target.yml" "${ROOT}/_quarto.yml"
declare_2 >/dev/null
check 'a link and its target are left alone' 'project: {}' "$(cat "${WORK}/target.yml")"
check 'the link stays a link' 'yes' "$([[ -L "${ROOT}/_quarto.yml" ]] && echo yes)"

fresh
projects .git/_quarto.yml .venv/lib/_quarto.yml _extensions/x/_quarto.yml sub/_extensions/x/_quarto.yml
check 'the files below .git, .venv and _extensions are left alone' '0' "$(declared_count)"

finish
