#!/usr/bin/env bash
# Tests for the comparison of the outputs of two Quarto versions. Run directly:
# tests/compare-outputs.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

mkdir -p "${WORK}/bin"
for tool in pdftotext pandoc; do
	printf '#!/usr/bin/env bash\ncat\n' >"${WORK}/bin/${tool}"
	chmod +x "${WORK}/bin/${tool}"
done
export PATH="${WORK}/bin:${PATH}"

# Start a case with two empty trees.
# Arguments:
#   $@ - Targets of the first render, each as "document format output"
trees() {
	rm -rf "${WORK}/q1" "${WORK}/q2"
	mkdir -p "${WORK}/q1/repo" "${WORK}/q1/outputs" "${WORK}/q1/logs" \
		"${WORK}/q2/repo" "${WORK}/q2/outputs" "${WORK}/q2/logs"
	render 1 "$@"
}

# Add a render to the list.
# Arguments:
#   $1 - Number of the render
#   $@ - Targets, each as "document format output"
render() {
	local number="$1"
	shift
	jq -nc --argjson render "${number}" '{render: $render, document: "", format: "",
		targets: [$ARGS.positional[] | split(" ") | {document: .[0], format: .[1], output: .[2]}]}' \
		--args -- "$@" >>"${WORK}/q2/render-plan.jsonl"
}

# Write a file of a tree from stdin.
# Arguments:
#   $1 - Path below the temporary directory
put() {
	mkdir -p "$(dirname "${WORK}/$1")"
	cat >"${WORK}/$1"
}

# Write the same file in both trees from stdin.
# Arguments:
#   $1 - Path below each tree
both() {
	put "q1/$1"
	mkdir -p "$(dirname "${WORK}/q2/$1")"
	cp "${WORK}/q1/$1" "${WORK}/q2/$1"
}

# Write a page with a main element.
# Arguments:
#   $1 - Path below the temporary directory
#   $2 - Content of the main element
#   $3 - Content of the head element
page() {
	put "$1" <<<"<!DOCTYPE html><html><head><title>t</title>${3:-}</head><body><main>$2</main></body></html>"
}

# Make a file that is one byte larger than a limit, without its blocks.
# Arguments:
#   $1 - Path below the temporary directory
#   $2 - Limit in bytes
oversized() {
	dd if=/dev/zero of="${WORK}/$1" bs=1 count=1 seek="$2" 2>/dev/null
}

render_dir='repo'
compare() {
	(cd / && python3 -I - "${WORK}/q2" "${WORK}/q1" "${render_dir}" <"${HERE}/../compare-outputs.py") \
		>"${WORK}/json" 2>"${WORK}/report" || printf 'exit %s\n' "$?" >>"${WORK}/report"
}

# Compare the trees and print a part of the result.
# Arguments:
#   $1 - jq filter
field() {
	compare
	jq -rc "$1" "${WORK}/json" 2>&1
}

# Print how many lines of a file of the last comparison hold a text.
# Arguments:
#   $1 - json or report
#   $2 - Text
lines_with() {
	grep -c -- "$2" "${WORK}/$1" || true
}

text='<p>One two three four five six seven.</p><p>Eight nine ten eleven twelve.</p>'

trees 'a.qmd html a.html'
page q1/outputs/1/a.html "${text}"
page q2/outputs/1/a.html "${text}"
check 'equal pages' 'done 1 0 1' "$(field '"\(.state) \(.outputs.expected) \(.outputs.missing) \(.text.html.similarity)"')"
check 'the output is one line' '1' "$(wc -l <"${WORK}/json" | tr -d ' ')"

page q2/outputs/1/a.html '<p>One two three four five six seven.</p>'
check 'a lost paragraph lowers the similarity' 'true' "$(field '.text.html.similarity < 0.9')"

page q2/outputs/1/a.html "${text/three/other}"
check 'one different word' '1' "$(field '.text.html.different')"
check 'the number of words' '12' "$(field '.text.html.words')"

page q1/outputs/1/a.html '<p>alpha beta</p>'
page q2/outputs/1/a.html '<p>beta alpha</p>'
check 'the order counts in a short text' '0.5' "$(field '.text.html.similarity')"

page q1/outputs/1/a.html '<p>Took 12 s on 2026-12-31.</p>'
page q2/outputs/1/a.html '<p>Took 7 s on 2027-1-2.</p>'
check 'different numbers are equal' '1' "$(field '.text.html.similarity')"

page q1/outputs/1/a.html '<p>one</p> <p>t<b>w</b>o</p>'
page q2/outputs/1/a.html '<p>one</p><p>two</p>'
check 'blocks separate words and inline elements do not' '1' "$(field '.text.html.similarity')"

page q1/outputs/1/a.html ''
page q2/outputs/1/a.html '<script>let a;</script>'
check 'two pages without text are equal' '1 0' "$(field '"\(.text.html.similarity) \(.text.html.words)"')"

put q1/outputs/1/a.html <<<"<body><nav>Menu</nav><main>${text}</main><footer>Foot</footer></body>"
put q2/outputs/1/a.html <<<"<body><main>${text}<style>p{}</style><script>let a;</script></main><p>Other</p></body>"
check 'text outside main does not count' '1' "$(field '.text.html.similarity')"

put q1/outputs/1/a.html <<<'<head><title>x</title></head><body><p>Body text</p></body>'
put q2/outputs/1/a.html <<<'<head><title>y</title></head><body><p>Body text</p></body>'
check 'the body counts without main' '1 2' "$(field '"\(.text.html.similarity) \(.text.html.words)"')"

trees 'a.qmd revealjs a.html'
put q1/outputs/1/a.html <<<"<body><div class=\"reveal\"><div class=\"slides\"><section>${text}</section></div><p>Menu</p></div></body>"
put q2/outputs/1/a.html <<<"<body><div class=\"reveal\"><div class=\"slides\"><section>${text}</section></div></div></body>"
check 'a Reveal.js page has its own family' '["revealjs"]' "$(field '.text | keys')"
check 'only the slides count' '1' "$(field '.text.revealjs.similarity')"

trees 'a.qmd html a.html'
page q1/outputs/1/a.html "${text}"
check 'an output that Quarto 2 does not write' '1 1' "$(field '"\(.outputs.expected) \(.outputs.missing)"')"

trees 'a.qmd html a.html' 'b.qmd html b.html'
page q1/outputs/1/a.html "${text}"
page q2/outputs/1/a.html "${text}"
page q2/outputs/1/b.html "${text}"
check 'an output that only Quarto 2 writes' '0' "$(field '.outputs.missing')"

trees 'a.qmd html a.html'
page q2/outputs/1/a.html "${text}"
check 'no Quarto 1 output' '{"state":"no-reference"}' "$(field .)"

rm "${WORK}/q2/render-plan.jsonl"
check 'no list of renders' '{"state":"not-comparable"}' "$(field .)"
put q2/render-plan.jsonl <<<'{"render": "../1", "targets": []}'
check 'a list of renders with a false number' '{"state":"not-comparable"}' "$(field .)"

trees 'a/index.qmd html index.html' 'b/index.qmd html index.html'
for tree in q1 q2; do
	page "${tree}/outputs/1/docs/_site/a/index.html" '<p>First page</p>'
	page "${tree}/outputs/1/docs/_site/b/index.html" '<p>Second document</p>'
done
check 'the same name in two directories' '2 0 1' "$(field '"\(.outputs.expected) \(.outputs.missing) \(.text.html.similarity)"')"

trees 'index.qmd html index.html'
for tree in q1 q2; do
	page "${tree}/outputs/1/_site/index.html" '<p>Home</p>'
done
page q1/outputs/1/_site/a/index.html '<p>Another</p>'
page q1/outputs/1/_site/a-index.html '<p>Another</p>'
check 'the shortest path wins' '1' "$(field '.text.html.similarity')"

trees 'index.qmd html index.html'
page q1/outputs/1/my-index.html '<p>Another</p>'
check 'a name matches as a whole' 'no-reference' "$(field .state)"

script='function hello() { return "a long enough extension script"; }'
load='<script src="a_files/libs/x/x.js"></script>'
extension_case() {
	trees 'a.qmd html a.html'
	both repo/_extensions/x/x.js <<<"${script}"
	put q1/outputs/1/a_files/libs/x/x.js <<<"${script}"
	page q1/outputs/1/a.html "${text}" "${load}"
}
files='"\(.files.expected) \(.files.missing)"'

extension_case
page q2/outputs/1/a.html "${text}"
check 'a lost extension script' '1 1' "$(field "${files}")"
check 'the report names the lost script' '1' "$(lines_with report '_extensions/x/x.js')"

page q2/outputs/1/a.html "${text}" '<script src="other/y.js?v=1"></script>'
put q2/outputs/1/other/y.js <<<"${script/ { /  {
	}"
check 'an extension script with another name and other white space' '1 0' "$(field "${files}")"

page q2/outputs/1/a.html "${text}" "<script>before(); ${script} after();</script>"
check 'an extension script in the page' '1 0' "$(field "${files}")"

page q2/outputs/1/a.html "${text}" "<script src=\"data:application/javascript;base64,$(base64 <<<"${script}" | tr -d '\n')\"></script>"
check 'an extension script in a data URI' '1 0' "$(field "${files}")"

page q2/outputs/1/a.html "${text}" "<script src=\"data:text/javascript,$(jq -rR @uri <<<"${script}")\"></script>"
check 'an extension script in a data URI without base64' '1 0' "$(field "${files}")"

page q2/outputs/1/a.html "${text}" '<link href="x.css" rel="stylesheet">'
put q2/outputs/1/x.css <<<"p { color: red; }"
put q1/repo/_extensions/x/x.css <<<"p { color: red; }"
put q1/outputs/1/x.css <<<"p { color: red; }"
page q1/outputs/1/a.html "${text}" '<link href="x.css" rel="stylesheet">'
check 'an extension style' '1 0' "$(field "${files}")"

extension_case
render 2 'b.qmd html b.html'
page q2/outputs/1/a.html "${text}" "${load}"
put q2/outputs/1/a_files/libs/x/x.js <<<"${script}"
rm "${WORK}/q1/outputs/1/a.html"
page q1/outputs/2/b.html "${text}" "${load}"
page q2/outputs/2/b.html "${text}" "${load}"
check 'a script from an earlier render' '1 0' "$(field "${files}")"

extension_case
page q1/outputs/1/a.html "${text}" '<script src="_extensions/x/x.js"></script>'
page q2/outputs/1/a.html "${text}" '<script src="_extensions/x/x.js"></script>'
check 'a script from the repository' '1 0' "$(field "${files}")"

trees 'a.qmd html a.html'
put q1/outputs/1/a_files/libs/x/x.js <<<"${script}"
page q1/outputs/1/a.html "${text}" "${load}"
page q2/outputs/1/a.html "${text}"
check 'a core script of Quarto does not count' '0' "$(field '.files.expected')"

put q1/repo/_extensions/x/x.js <<<' '
put q1/outputs/1/a_files/libs/x/x.js <<<' '
check 'an empty extension script does not count' '0' "$(field '.files.expected')"

trees 'a.qmd html a.html'
page q1/outputs/1/a.html "${text}<img src=\"a.png\">"
page q2/outputs/1/a.html "${text}"
check 'a lost image is counted' '1 0' "$(field '"\(.elements.quarto_1.img) \(.elements.quarto_2.img // 0)"')"

trees 'a.qmd pdf a.pdf' 'a.qmd docx a.docx' 'a.qmd gfm a.md'
for output in a.pdf a.docx a.md; do
	both "outputs/1/${output}" <<<'Some text'
done
check 'PDF, Word and text families' '["docx","pdf","text"]' "$(field '.text | keys')"

printf '#!/usr/bin/env bash\nexit 1\n' >"${WORK}/bin/pdftotext"
check 'a document that the tool refuses keeps the other values' 'not-comparable ["docx","text"]' \
	"$(field '"\(.state) \(.text | keys)"')"

trees 'a.qmd html a.html' 'a.qmd odd a.odd'
both outputs/1/a.odd <<<'x'
page q1/outputs/1/a.html "${text}"
page q2/outputs/1/a.html "${text}"
check 'an unknown type keeps the other values' 'not-comparable 1' "$(field '"\(.state) \(.text.html.similarity)"')"

trees 'a.qmd html a.html'
printf '<main>caf\351 noir</main>' | both outputs/1/a.html
check 'a page that is not UTF-8' 'done' "$(field .state)"

# Print the counts of the outputs: expected, missing and left out.
counts() {
	field '"\(.outputs.expected) \(.outputs.missing) \(.outputs.left_out)"'
}

trees 'a.qmd html slides.html'
page q1/outputs/1/_site/slides.html "${text}"
page q2/outputs/1/_site/a.html "${text/three/other}"
check 'an output under the name of its document' '1 0 0' "$(counts)"
check 'an output under the name of its document is compared' '1' "$(jq '.text.html.different' "${WORK}/json")"

page q2/outputs/1/b/a.html "${text}"
check 'two outputs with the name of the document' '1 1 0' "$(counts)"

rm -r "${WORK}/q2/outputs/1/b"
page q1/outputs/1/_site/a.html "${text}"
check 'a page that Quarto 1 also writes is not the output of the document' '1 1 0' "$(counts)"

trees 'a.qmd html slides.html'
page q1/outputs/1/slides.html "${text}"
page q2/repo/a.html "${text}"
page q2/repo/slides.html "${text}"
render 2 'b.qmd html b.html'
page q2/outputs/2/a.html "${text}"
check 'a page of the repository or of another render is not the output' '1 1 0' "$(counts)"

trees 'a.qmd html slides.html'
page q1/outputs/1/slides.html "${text}"
put q2/outputs/1/a.md <<<'x'
check 'a file of another type is not the output' '1 1 0' "$(counts)"

trees 'sub/a.qmd html slides.html'
page q1/outputs/1/sub/slides.html "${text}"
page q2/outputs/1/a.html "${text}"
check 'a page of another directory is not the output' '1 1 0' "$(counts)"

extension_case
mv "${WORK}/q1/outputs/1/a.html" "${WORK}/q1/outputs/1/slides.html"
rm "${WORK}/q2/render-plan.jsonl"
render 1 'a.qmd html slides.html'
page q2/outputs/1/out/a.html "${text}" '<script src="x.js"></script>'
put q2/outputs/1/out/x.js <<<"${script}"
check 'the scripts are read from the directory of the other output' '1 0' "$(field "${files}")"

render_dir='repo/docs'
trees 'a.qmd pdf a.pdf'
put q1/outputs/1/docs/out/a.pdf <<<'Some text'
put q2/outputs/1/docs/a.pdf <<<'Some text'
printf '#!/usr/bin/env bash\ncat\n' >"${WORK}/bin/pdftotext"
check 'an output in the directory of its document' '1 0 0' "$(counts)"
render_dir='repo'

# Print the counts of a project where Quarto 2 writes no output for a document.
# Arguments:
#   $1 - Document
#   $2 - Content of the project file
absent() {
	trees "$1 html $(basename "${1%.*}").html"
	page "q1/outputs/1/${1%.*}.html" "${text}"
	put q2/repo/_quarto.yml <<<"$2"
	[[ -z "${nested:-}" ]] || put "q2/repo/${nested}" <<<'project: {}'
	counts
}

while IFS='|' read -r description document render expected nested; do
	check "${description}" "${expected}" "$(absent "${document}" "project: {render: ${render}}")"
done <<'CASES'
a document that the render list names is missing|a.qmd|["*.qmd"]|1 1 0|
a pattern covers one directory level|sub/a.qmd|["*.qmd"]|1 0 1|
a pattern with a directory|sub/a.qmd|["*/*.qmd"]|1 1 0|
a pattern for all levels|sub/b/a.qmd|["**/*.qmd"]|1 1 0|
a pattern for all levels covers the first level|a.qmd|["**/*.qmd"]|1 1 0|
a directory covers its documents|sub/b/a.qmd|["sub/"]|1 1 0|
a directory does not cover other types|sub/a.md|["sub"]|1 0 1|
a pattern from the current directory|sub/a.qmd|["./sub/a.qmd"]|1 1 0|
a pattern without a list has no effect|sub/a.qmd|"*.qmd"|1 1 0|
a pattern from the root of the project|sub/a.qmd|["/sub/*.qmd"]|1 1 0|
a pattern that excludes the document|sub/a.qmd|["**/*.qmd", "!sub"]|1 0 1|
only patterns that exclude other documents|a.qmd|["!sub"]|1 1 0|
an empty list covers all documents|sub/a.qmd|[]|1 1 0|
a document that is not a .qmd file needs a pattern|a.ipynb|[]|1 0 1|
a nested project|sub/b/a.qmd|[]|1 0 1|sub/_quarto.yml
a nested project with the other file name|sub/a.qmd|["**/*.qmd"]|1 0 1|sub/_quarto.yaml
a nested project that a pattern names|sub/b/a.qmd|["sub/**/*.qmd"]|1 1 0|sub/_quarto.yml
a nested project that a pattern names as a directory|sub/a.qmd|["sub"]|1 1 0|sub/_quarto.yml
a pattern for the parent of a nested project|sub/b/a.qmd|["sub/**/*.qmd"]|1 0 1|sub/b/_quarto.yml
the project file itself is not a nested project|a.qmd|[]|1 1 0|_quarto.yaml
CASES
nested=''

check 'a project file with tags' '1 0 1' "$(absent sub/a.qmd $'x: !expr a\nproject: {render: ["*.qmd"]}')"
check 'a project file that is not valid' '1 1 0' "$(absent sub/a.qmd 'project: {render: [')"
check 'a project file that is not a mapping' '1 1 0' "$(absent sub/a.qmd '[1]')"

nested=sub/_quarto.yml
check 'a document that Quarto 2 left out' '1 0 1' "$(absent sub/a.qmd 'project: {}')"
page q2/outputs/1/sub/a.html "${text}"
check 'a document of a nested project with an output is compared' '1 0 0 1' "$(counts) $(jq '.text.html.similarity' "${WORK}/json")"
absent sub/a.qmd 'project: {}' >/dev/null
page q2/outputs/1/other/sub/a.html "${text}"
page q1/outputs/1/sub/a.html "${text}"
check 'a document that is left out has no other output' '1 0 1' "$(counts)"
rm "${WORK}/q2/render-plan.jsonl"
render 1 'sub/a.qmd html a.html'
jq -c '.document = "sub/a.qmd"' "${WORK}/q2/render-plan.jsonl" >"${WORK}/plan"
mv "${WORK}/plan" "${WORK}/q2/render-plan.jsonl"
rm -r "${WORK}/q2/outputs/1"
check 'a document that is rendered by itself is not left out' '1 1 0' "$(counts)"
nested=''

# Print two words, each many times.
# Arguments:
#   $1 - First word
#   $2 - Second word
long_text() {
	awk -v first="$1" -v second="$2" 'BEGIN {
		for (i = 0; i < 11000; i++) print first
		for (i = 0; i < 11000; i++) print second
	}'
}
trees 'a.qmd html a.html'
page q1/outputs/1/a.html "$(long_text alpha beta)"
page q2/outputs/1/a.html "$(long_text beta alpha)"
check 'a long text is compared without its order' '1' "$(field '.text.html.similarity')"

# Compare two equal pages with diagnostics and print the warnings.
# Arguments:
#   $1 - jq filter
#   $@ - Lines of the diagnostics
warnings() {
	local filter="$1"
	shift
	trees 'a.qmd html a.html'
	page q1/outputs/1/a.html "${text}"
	page q2/outputs/1/a.html "${text}"
	printf '%s\n' "$@" >"${WORK}/q2/logs/q2-diagnostics.jsonl"
	printf '%s\n' "${reference:-}" >"${WORK}/q1/logs/reference.log"
	field "${filter}"
}
codes='"\(.warnings.codes) \(.warnings.uncoded)"'
new='"\(.warnings.codes) \(.warnings.new_codes) \(.warnings.new_uncoded)"'

check 'warnings, with and without a code' '["Q-2-9"] 1' "$(warnings "${codes}" \
	'{"kind":"warning","code":"Q-2-9","title":"x"}' '{"kind":"error","code":"Q-2-9"}' \
	'{"kind":"warning","title":"y"}' 'text' '[]' '42')"
check 'a code of another shape is a warning without a code' '[] 2' \
	"$(warnings "${codes}" '{"code":"Q-2-9\n"}' '{"code":"Q-1-1234567890123456789"}')"

message='{"kind":"warning","code":"Q-11-1","title":"Short","problem":"Unable to resolve link target"}'
reference=$'\e[33mWARN: Unable to\n  resolve\e[39m link target: x.qmd'
check 'a warning of Quarto 1 too is not new' '["Q-11-1"] [] 0' "$(warnings "${new}" "${message}")"
check 'the problem can be an object' '["Q-11-1"] [] 0' \
	"$(warnings "${new}" "$(jq -c '.problem = {type: "markdown", content: .problem}' <<<"${message}")")"
check 'a title counts without a problem' '[] [] 0' \
	"$(warnings "${new}" '{"kind":"warning","title":"Unable to resolve link"}')"
check 'a short message is always new' '[] [] 1' "$(warnings "${new}" '{"kind":"warning","title":"Unable to"}')"
check 'a warning that Quarto 1 does not give is new' '["Q-11-1"] ["Q-11-1"] 0' \
	"$(warnings "${new}" "${message}" "${message/link target/other target}")"
reference='LaTeX warning. typst compile diagnostic.'
check 'messages of the compilers do not count' '[] 0' "$(warnings "${codes}" \
	'{"kind":"warning","title":"LaTeX warning","problem":"x"}' '{"kind":"warning","title":"typst compile diagnostic"}')"
check 'a compiler message with a code counts' '["Q-11-1"] 0' \
	"$(warnings "${codes}" '{"kind":"warning","code":"Q-11-1","title":"LaTeX warning"}')"
check 'a longer title counts' '[] 1' "$(warnings "${codes}" '{"kind":"warning","title":"LaTeX warning of a filter"}')"
check 'messages of Pandoc do not count' '[] 0' \
	"$(warnings "${codes}" '{"kind":"warning","code":"Q-11-1","title":"Lua","problem":"[WARNING] Could not fetch"}')"
check 'the mark of Pandoc counts only at the start' '["Q-11-1"] 0' \
	"$(warnings "${codes}" '{"kind":"warning","code":"Q-11-1","problem":"A filter: [WARNING] x"}')"
check 'the warning of an extension counts' '["Q-11-1"] ["Q-11-1"] 0' \
	"$(warnings "${new}" '{"kind":"warning","code":"Q-11-1","problem":"This format is not supported"}')"
reference='WARN: This format is not supported (/work/a b/filter.lua:7)'
check 'a position in the message does not count' '["Q-11-1"] [] 0' \
	"$(warnings "${new}" '{"kind":"warning","code":"Q-11-1","problem":"This format is not supported (_extensions/x/filter.lua:12)"}')"
check 'other brackets in the message count' '["Q-11-1"] ["Q-11-1"] 0' \
	"$(warnings "${new}" '{"kind":"warning","code":"Q-11-1","problem":"This format is not supported (html)"}')"
reference=''

check 'information does not count' '[] 0' "$(warnings "${codes}" '{"kind":"info","code":"Q-1-1","title":"x"}')"
check 'a diagnostic without a kind counts' '["Q-1-1"]' "$(warnings '.warnings.codes' '{"code":"Q-1-1"}')"

many=()
for ((n = 100; n < 153; n++)); do
	many+=("{\"code\":\"Q-99-${n}\"}")
done
check 'at most 50 codes' '50 3 50 3' "$(warnings \
	'.warnings | "\(.codes | length) \(.uncoded) \(.new_codes | length) \(.new_uncoded)"' "${many[@]}")"

oversized q2/logs/q2-diagnostics.jsonl 10485760
check 'diagnostics above the limit' '{"state":"not-comparable"}' "$(field .)"

rm "${WORK}/q2/logs/q2-diagnostics.jsonl"
oversized q2/outputs/1/a.html 52428800
check 'an output above the limit' '{"state":"not-comparable"}' "$(field .)"

put secret/a.html <<<'<main>secret</main>'
rm "${WORK}/q2/outputs/1/a.html"
ln -s "${WORK}/secret/a.html" "${WORK}/q2/outputs/1/a.html"
check 'a linked output is missing' '1' "$(field '.outputs.missing')"
check 'a linked output is not read' '0' "$(cat "${WORK}/json" "${WORK}/report" | grep -c secret || true)"

rm -r "${WORK}/q2/outputs/1"
ln -s "${WORK}/secret" "${WORK}/q2/outputs/1"
check 'an output in a linked directory is missing' '1' "$(field '.outputs.missing')"

rm "${WORK}/q2/outputs/1"
mkdir "${WORK}/q2/outputs/1"
mkfifo "${WORK}/q2/outputs/1/a.html"
check 'a pipe is not an output' '1' "$(field '.outputs.missing')"

rm "${WORK}/q2/outputs/1/a.html"
page q2/outputs/1/a.html "${text/three/forged}"
check 'the text of a page is not in the result' '1 0' "$(field '.outputs.expected') $(lines_with json forged)"
check 'the text of a page is in the report' '1' "$(lines_with report forged)"

finish
