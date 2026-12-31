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
	'../../_extensions' "$(link_of templates/site)"
mv "${ENTRY}" "${ENTRY}-moved"
check 'the link still works when the work directory is mounted elsewhere' \
	'yes' "$([[ -f "${ENTRY}-moved/repo/templates/site/_extensions/demo/_extension.yml" ]] && echo yes || echo no)"

make_repo nested examples/a/_quarto.yml example.qmd
render >/dev/null
check 'a nested project gets a relative link to the extensions' '../../_extensions' "$(link_of examples/a)"

make_repo nearest sub/_extensions/other/_extension.yml sub/site/_quarto.yml
render sub/site >/dev/null
check 'the nearest _extensions wins' '../_extensions' "$(link_of sub/site)"

make_repo outside site/_quarto.yml
rm -rf "${ENTRY}/repo/_extensions"
mkdir "${ENTRY}/_extensions"
render site >/dev/null
check 'the search stops at the repository' 'no link' "$(link_of site)"

make_repo below-managed site/a.qmd
printf 'project:\n  pre-render: cp -R ../_extensions .\n' >"${ENTRY}/repo/site/_quarto.yml"
render site >/dev/null
check 'a project below the root that copies _extensions gets no link' 'no link' "$(link_of site)"

# The cases below run Quarto 2. Quarto 1 only reports the formats and the
# documents, from the files FORMATS and INPUTS of the work directory. A line of
# INPUTS can also hold the "format" of the front matter, as JSON, then its
# "output-file". The file OUTPUT_NAMES gives the output name that a document
# takes in place of its own name. The channel "reference" renders with Quarto 1.
mkdir -p "${WORK}/q2-bin"
cat >"${WORK}/q2-bin/quarto" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" != "inspect" ]]; then
	echo "quarto $*" >>"${WORKDIR}/calls"
	[[ "${QUARTO_CHANNEL}" == "reference" ]] || exit 1
	STUB_EXITS="${STUB_Q1_EXITS:-0}" exec stub-render
fi
if [[ "$2" == "." ]]; then
	jq -Rn --arg root "${PWD}" '
		[inputs | capture("^(?<path>[^ ]+)( (?<format>[^ ]+))?( (?<output>.+))?$")] as $documents
		| {files: {input: [$documents[] | "\($root)/\(.path)"]},
			fileInformation: ([$documents[] | select(.format)
				| {(.path): {metadata: ({format: (.format | fromjson)}
					+ if .output then {"output-file": .output} else {} end)}}] | add // {})}
	' "${WORKDIR}/INPUTS"
else
	echo "${2#./}" >>"${WORKDIR}/inspected"
	name=$(sed -n "s|^${2#./} ||p" "${WORKDIR}/OUTPUT_NAMES")
	jq -Rn --arg file "${2#./}" --arg name "${name}" '
		{typst: "pdf", pdf: "pdf", docx: "docx"} as $extensions
		| {formats: ([inputs | split(" ") | select(.[0] == $file) | .[1:][]
			| ($extensions[.] // "html") as $extension
			| {(.): {
				pandoc: {"output-file": (if $name != "" then $name
					else ($file | split("/")[-1] | rtrimstr(".qmd")) + "." + $extension end)},
				render: {"output-ext": $extension}
			}}] | add // {})}
	' "${WORKDIR}/FORMATS"
fi
STUB
# Each call takes the next exit code of STUB_EXITS, and 0 after the last.
# The script comes from stdin in the container, so the stub also reads stdin.
cat >"${WORK}/q2-bin/q2" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${WORKDIR}/calls"
STUB_EXITS="${STUB_Q2_EXITS:-0}" exec stub-render
STUB
cat >"${WORK}/q2-bin/stub-render" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
call=$(($(wc -l <"${WORKDIR}/calls")))
read -r -a exits <<<"${STUB_EXITS}"
printf '%s' "${STUB_Q2_STDERR:-}" | sed "s/@/${call}/" >&2
# The new file must be newer than the marker on a file system with a coarse clock.
sleep 0.05
if [[ -n "${STUB_Q2_OUTPUT-out.html}" ]]; then
	mkdir -p "$(dirname "${STUB_Q2_OUTPUT-out.html}")"
	echo "${call}" >"${STUB_Q2_OUTPUT-out.html}"
fi
if [[ -n "${STUB_Q2_CACHE:-}" ]]; then
	mkdir -p .quarto
	echo "${call}" >.quarto/cache
fi
exit "${exits[call - 1]:-0}"
STUB
chmod +x "${WORK}/q2-bin/"*

# Run the script on the current entry with Quarto 2, from stdin as in the
# container. Sets STATUS to the exit code, and CALLS to the calls, with "|"
# between them.
# Arguments:
#   $1 - Render directory, relative to the repository (default: its root)
#   $2 - Channel (default: q2)
render_q2() {
	STATUS=0
	touch "${ENTRY}/INPUTS" "${ENTRY}/FORMATS" "${ENTRY}/OUTPUT_NAMES"
	(
		cd "${ENTRY}/repo/${1:-.}"
		PATH="${WORK}/q2-bin:${PATH}" EXT_TYPE=example EXT_ID=o/a WORKDIR="${ENTRY}" \
			LOG_DIR="${ENTRY}/logs" IMAGE_VENV="${WORK}/none" QUARTO_CHANNEL="${2-q2}" \
			RUN_TIMEOUT="${STUB_TIMEOUT:-300}" bash <"${HERE}/../render-inner.sh"
	) >&2 || STATUS=$?
	CALLS="$(paste -sd '|' - <"${ENTRY}/calls" 2>/dev/null)" || CALLS=""
}

make_repo q2-document a.qmd
echo 'a.qmd html typst' >"${ENTRY}/FORMATS"
render_q2
check 'Quarto 2 renders each format of a document' \
	'0 render ./a.qmd --to html -M latex-auto-install:true --json-errors|render ./a.qmd --to typst -M latex-auto-install:true --json-errors' "${STATUS} ${CALLS}"

make_repo q2-project _quarto.yml a.qmd b.qmd
printf '%s\n' a.qmd b.qmd >"${ENTRY}/INPUTS"
printf '%s\n' 'a.qmd html typst' 'b.qmd revealjs' >"${ENTRY}/FORMATS"
render_q2
check 'Quarto 2 renders a project, then the documents with several formats' \
	'0 render -M latex-auto-install:true --json-errors|render a.qmd --to html -M latex-auto-install:true --json-errors|render a.qmd --to typst -M latex-auto-install:true --json-errors' \
	"${STATUS} ${CALLS}"

# Print the documents that Quarto 1 inspected.
inspected() {
	paste -sd ' ' - <"${ENTRY}/inspected"
}

make_repo q2-project-shared _quarto.yml a.qmd b.qmd c.qmd e.qmd f.qmd sub/d.qmd
printf '%s\n' 'a.qmd null' 'b.qmd null' 'c.qmd {"html":{},"pdf":{}}' \
	'e.qmd {"html":{"toc":true},"pdf":{}}' 'f.qmd {"html":{},"pdf":false}' 'sub/d.qmd null' >"${ENTRY}/INPUTS"
printf '%s\n' 'a.qmd html typst' 'b.qmd html typst' 'c.qmd html pdf' 'e.qmd html pdf' 'f.qmd html' 'sub/d.qmd docx' >"${ENTRY}/FORMATS"
render_q2
check 'documents with the same directory and format share one inspection' \
	'a.qmd c.qmd f.qmd sub/d.qmd' "$(inspected)"
check 'a document that shares an inspection renders to each format' \
	'a.qmd html a.qmd typst b.qmd html b.qmd typst c.qmd html c.qmd pdf e.qmd html e.qmd pdf' \
	"$(sed -n 's/^render \([^ ]*\) --to \([^ ]*\) .*/\1 \2/p' "${ENTRY}/calls" | paste -sd ' ' -)"

make_repo q2-project-no-metadata _quarto.yml a.qmd b.qmd
printf '%s\n' a.qmd b.qmd >"${ENTRY}/INPUTS"
printf '%s\n' 'a.qmd html' 'b.qmd html' >"${ENTRY}/FORMATS"
render_q2
check 'documents with no reported front matter are inspected one by one' 'a.qmd b.qmd' "$(inspected)"

make_repo q2-empty-project _quarto.yml
render_q2
check 'a project with no document has nothing rendered' '66' "${STATUS}"

make_repo q2-project-no-format _quarto.yml a.qmd
echo a.qmd >"${ENTRY}/INPUTS"
render_q2
check 'a project document with no format has nothing rendered' '66' "${STATUS}"

make_repo q2-retry a.qmd
echo 'a.qmd html' >"${ENTRY}/FORMATS"
STUB_Q2_EXITS='1 0' STUB_Q2_STDERR='{"code":"Q-1-@"}' render_q2
check 'a second run that passes is a pass' '0 2' "${STATUS} $(wc -l <"${ENTRY}/calls" | tr -d ' ')"
check 'only the diagnostics of the last run count' '{"code":"Q-1-2"}' \
	"$(cat "${ENTRY}/logs/q2-diagnostics.jsonl")"

make_repo q2-failure a.qmd
echo 'a.qmd html typst' >"${ENTRY}/FORMATS"
STUB_Q2_EXITS='1 1' STUB_Q2_STDERR='{"code":"Q-1-@"}' render_q2
check 'two failures stop the entry' '1 2' "${STATUS} $(wc -l <"${ENTRY}/calls" | tr -d ' ')"
check 'a failure keeps its diagnostics' '{"code":"Q-1-2"}' "$(cat "${ENTRY}/logs/q2-diagnostics.jsonl")"

make_repo q2-no-time a.qmd
echo 'a.qmd html' >"${ENTRY}/FORMATS"
STUB_TIMEOUT=0 STUB_Q2_EXITS='1 0' STUB_Q2_STDERR='{"code":"Q-1-@"}' render_q2
check 'a failure is final when a second run does not fit in the time limit' '1 1' \
	"${STATUS} $(wc -l <"${ENTRY}/calls" | tr -d ' ')"
check 'a failure with no second run keeps its diagnostics' '{"code":"Q-1-1"}' \
	"$(cat "${ENTRY}/logs/q2-diagnostics.jsonl")"

make_repo q2-lines a.qmd
echo 'a.qmd html typst' >"${ENTRY}/FORMATS"
STUB_Q2_STDERR='{"code":"Q-1-@"}' render_q2
check 'the diagnostics of two renders are on two lines' '{"code":"Q-1-1"} {"code":"Q-1-2"}' \
	"$(paste -sd ' ' - <"${ENTRY}/logs/q2-diagnostics.jsonl")"

make_repo q2-log a.qmd
echo 'a.qmd html' >"${ENTRY}/FORMATS"
STUB_Q2_STDERR='{"title":"T1","rendered":"R1"}
{"title":"T2"}
{"code":"Q-1-1"}
42
plain text' render_q2
check 'the log holds the readable text of each diagnostic' 'R1|T2|{"code":"Q-1-1"}|42|plain text' \
	"$(paste -sd '|' - <"${ENTRY}/logs/stderr.log")"

make_repo q2-log-code a.qmd
echo 'a.qmd html' >"${ENTRY}/FORMATS"
STUB_Q2_STDERR='{"code":"Q-5-53","title":"T2"}' render_q2
check 'the log shows a code that has no rendered text' '[Q-5-53] T2' "$(tail -n 1 "${ENTRY}/logs/stderr.log")"

make_repo q2-no-document
render_q2
check 'no document has nothing rendered' '66 ' "${STATUS} ${CALLS}"

make_repo q2-no-format a.qmd
render_q2
check 'a document with no format has nothing rendered' '66 ' "${STATUS} ${CALLS}"

make_repo q2-no-output a.qmd
echo 'a.qmd html' >"${ENTRY}/FORMATS"
STUB_Q2_OUTPUT='' render_q2
check 'a render with no output file has nothing rendered' '66' "${STATUS}"

make_repo q2-cache-only a.qmd
echo 'a.qmd html' >"${ENTRY}/FORMATS"
STUB_Q2_OUTPUT='.quarto/cache' render_q2
check 'a file in .quarto/ is not an output' '66' "${STATUS}"

make_repo q2-output-above site/_quarto.yml site/a.qmd
echo a.qmd >"${ENTRY}/INPUTS"
echo 'a.qmd html' >"${ENTRY}/FORMATS"
STUB_Q2_OUTPUT='../public/a.html' render_q2 site
check 'an output directory above the project counts' '0' "${STATUS}"

for channel in release ''; do
	make_repo "q1-${channel:-unset}" a.qmd
	echo 'a.qmd html' >"${ENTRY}/FORMATS"
	render_q2 . "${channel}"
	check "Quarto 2 is not called for the channel '${channel}'" '0' \
		"$(grep -vc '^quarto render' "${ENTRY}/calls" || true)"
done

# Print the list of renders: number, document, format and outputs of each, with
# "|" between the renders.
plan() {
	jq -r '[.render, .document, .format, (.targets | map(.output) | join(","))] | join(" ")' \
		"${ENTRY}/render-plan.jsonl" | paste -sd '|' -
}

# Print the content of one saved file, for each render that has it.
# Arguments:
#   $1 - Path relative to the repository
saved() {
	local directory
	for directory in "${ENTRY}/outputs"/*/; do
		[[ ! -f "${directory}$1" ]] || cat "${directory}$1"
	done | paste -sd ' ' -
}

make_repo plan-document a.qmd
echo 'a.qmd html typst' >"${ENTRY}/FORMATS"
render_q2
check 'the list of renders of a document' '1 a.qmd html a.html|2 a.qmd typst a.pdf' "$(plan)"
check 'two formats that write one file are both saved' '1 2' "$(saved out.html)"

make_repo plan-project _quarto.yml a.qmd sub/b.qmd
printf '%s\n' a.qmd sub/b.qmd >"${ENTRY}/INPUTS"
printf '%s\n' 'a.qmd html typst' 'sub/b.qmd html' >"${ENTRY}/FORMATS"
render_q2
check 'the targets of a project render' '1   b.html|2 a.qmd html a.html|3 a.qmd typst a.pdf' "$(plan)"
check 'a target names its document and format' '[{"document":"sub/b.qmd","format":"html","output":"b.html"}]' \
	"$(head -n 1 "${ENTRY}/render-plan.jsonl" | jq -c .targets)"

make_repo plan-output-name a.qmd
echo 'a.qmd revealjs' >"${ENTRY}/FORMATS"
echo 'a.qmd slides' >"${ENTRY}/OUTPUT_NAMES"
render_q2
check 'an output name without an extension' '1 a.qmd revealjs slides.html' "$(plan)"

make_repo plan-shared _quarto.yml a.qmd b.qmd c.qmd
printf '%s\n' 'a.qmd null' 'b.qmd null' 'c.qmd null page' >"${ENTRY}/INPUTS"
printf '%s\n' 'a.qmd html' 'b.qmd html' 'c.qmd html' >"${ENTRY}/FORMATS"
echo 'c.qmd page' >"${ENTRY}/OUTPUT_NAMES"
render_q2
check 'a document with its own output name is inspected' 'a.qmd c.qmd' "$(inspected)"
check 'documents that share an inspection keep their own output names' '1   a.html,b.html,page.html' "$(plan)"

make_repo plan-shared-name _quarto.yml a.qmd b.qmd
printf '%s\n' 'a.qmd null' 'b.qmd null' >"${ENTRY}/INPUTS"
echo 'a.qmd html' >"${ENTRY}/FORMATS"
echo 'a.qmd page' >"${ENTRY}/OUTPUT_NAMES"
render_q2
check 'an output name of the project is the name for each document' '1   page.html,page.html' "$(plan)"

make_repo save-retry a.qmd
echo 'a.qmd html' >"${ENTRY}/FORMATS"
STUB_Q2_EXITS='1 0' render_q2
check 'only the last attempt is saved' '2' "$(saved out.html)"

make_repo save-cache a.qmd
echo 'a.qmd html typst' >"${ENTRY}/FORMATS"
STUB_Q2_OUTPUT='sub/_freeze/x' render_q2
check 'the files of _freeze are not saved' '0 ' "${STATUS} $(saved sub/_freeze/x)"

make_repo save-quarto-cache a.qmd
echo 'a.qmd html' >"${ENTRY}/FORMATS"
STUB_Q2_CACHE=1 render_q2
check 'the files of .quarto are not saved' '' "$(saved .quarto/cache)"
check 'the output next to .quarto is saved' '1' "$(saved out.html)"

make_repo save-old a.qmd old.html
touch -t 202001010000 "${ENTRY}/repo/old.html"
echo 'a.qmd html' >"${ENTRY}/FORMATS"
render_q2
check 'a file from before the render is not saved' 'no' "$([[ -e "${ENTRY}/outputs/1/old.html" ]] && echo yes || echo no)"

make_repo save-refused a.qmd
echo 'a.qmd html' >"${ENTRY}/FORMATS"
echo 'not a directory' >"${ENTRY}/outputs"
render_q2
check 'outputs that cannot be saved do not change the result' '0' "${STATUS}"
check 'outputs that cannot be saved leave no list of renders' 'no' \
	"$([[ -e "${ENTRY}/render-plan.jsonl" ]] && echo yes || echo no)"

# Write the list of renders of the current entry, in the wrong order.
write_plan() {
	printf '%s\n' '{"render":2,"document":"a.qmd","format":"html","targets":[]}' \
		'{"render":1,"document":"","format":"","targets":[]}' >"${ENTRY}/render-plan.jsonl"
}

make_repo reference _quarto.yml a.qmd
write_plan
STUB_Q2_STDERR='WARN x' render_q2 . reference
check 'Quarto 1 runs the same list' \
	'0 quarto render -M latex-auto-install:true|quarto render a.qmd --to html -M latex-auto-install:true' \
	"${STATUS} ${CALLS}"
check 'the outputs of Quarto 1 are saved' '1 2' "$(saved out.html)"
check 'the messages of Quarto 1 have their own log' 'WARN xWARN x' "$(cat "${ENTRY}/logs/reference.log")"

make_repo reference-retry a.qmd
write_plan
STUB_Q1_EXITS='1 0' render_q2 . reference
check 'a reference that fails one time is rendered again' '0 2 3' "${STATUS} $(saved out.html)"

make_repo reference-failure a.qmd
write_plan
STUB_Q1_EXITS='1 1' render_q2 . reference
check 'a reference that fails two times' '1' "${STATUS}"

make_repo reference-no-output a.qmd
write_plan
STUB_Q2_OUTPUT='' render_q2 . reference
check 'a reference that writes no file is not a failure' '0' "${STATUS}"

make_repo reference-no-list a.qmd
render_q2 . reference
check 'a reference without a list' '1' "${STATUS}"

make_repo reference-empty-list a.qmd
touch "${ENTRY}/render-plan.jsonl"
render_q2 . reference
check 'a reference with an empty list' '1' "${STATUS}"

finish
