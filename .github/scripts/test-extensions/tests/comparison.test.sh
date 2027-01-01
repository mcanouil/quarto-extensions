#!/usr/bin/env bash
# Tests for comparison.jq. Run directly:
# tests/comparison.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

EXAMPLE='{"state":"done","quarto_1_version":"1.11.10","outputs":{"expected":2,"missing":0,"left_out":0},"files":{"expected":1,"missing":0},"text":{"html":{"similarity":0.987,"words":300,"different":4}},"elements":{"quarto_1":{"img":1},"quarto_2":{"img":1}},"warnings":{"codes":["Q-2-9"],"uncoded":0,"new_codes":["Q-2-9"],"new_uncoded":0}}'
REFUSED='{"state":"not-comparable"}'

checked() {
	jq -c -L "${HERE}/.." 'include "comparison"; checked_comparison' <<<"$1"
}

# Change the example with a jq filter, check it, and print it.
changed() {
	checked "$(jq -c "$1" <<<"${EXAMPLE}")"
}

# Print the example after a jq filter, which gives the expected value.
expected() {
	jq -c "$1" <<<"${EXAMPLE}"
}

check 'a valid comparison does not change' "${EXAMPLE}" "$(checked "${EXAMPLE}")"

for value in null '[]' '"x"' 1 '{}' '{"state":"<b>"}' '{"state":["done"]}'; do
	check "${value} is not a comparison" "${REFUSED}" "$(checked "${value}")"
done

check 'a comparison without a reference has no values' \
	'{"state":"no-reference","quarto_1_version":"1.11.10"}' "$(changed '.state = "no-reference"')"
check 'a comparison that is not complete keeps its values' \
	"$(expected '.state = "not-comparable"')" "$(changed '.state = "not-comparable"')"

# Each line is a change that adds a bad part, and a change that gives the result.
while IFS='|' read -r description bad good; do
	check "${description}" "$(expected "${good}")" "$(changed "${bad}")"
done <<'CASES'
an extra field is removed|.extra = "<b>"|.
an extra field of a group is removed|.outputs.extra = 1 # .text.html.extra = 1|.
an unknown family is removed|.text["<b>"] = .text.html|.
an unknown element is removed|.elements.quarto_1.script = 1|.
an unknown version of the elements is removed|.elements.quarto_3 = {img: 1}|.
a forged code is removed|.warnings.codes += ["<b>", "Q-1-1\n<b>", "Q-1-12345678901234567890", 1]|.
a similarity above 1 is removed|.text.html.similarity = 2|del(.text.html.similarity)
a similarity below 0 is removed|.text.html.similarity = -0.1|del(.text.html.similarity)
a negative count is removed|.outputs.missing = -1|del(.outputs.missing)
a negative count of documents is removed|.outputs.left_out = -1|del(.outputs.left_out)
the files have no count of documents|.files.left_out = 1|.
a huge count is removed|.text.html.words = 1e300|del(.text.html.words)
a fraction is not a count|.files.missing = 0.5|del(.files.missing)
a text is not a count|.warnings.uncoded = "<b>"|del(.warnings.uncoded)
a group of the wrong type is removed|.outputs = "<b>"|del(.outputs)
a list of codes of the wrong type is removed|.warnings.codes = "Q-1-1"|del(.warnings.codes)
a forged version is removed|.quarto_1_version = "1.11.10\n<b>"|del(.quarto_1_version)
only 50 codes are kept|.warnings.codes = ["Q-1-\(range(51))"]|.warnings.codes = ["Q-1-\(range(50))"]
the limit of a count is included|.text.html.words = 1000000|.text.html.words = 1000000
CASES

check 'a number does not keep its extra digits' "$(expected .)" \
	"$(checked "${EXAMPLE/0.987/0.98700000000000000000000000000000001}")"

finish
