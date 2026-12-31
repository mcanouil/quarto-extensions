#!/usr/bin/env bash
set -euo pipefail

# Render an extension inside the render container.
# Executed via stdin by render-extensions.sh (docker run ... bash < render-inner.sh).
# Inputs (env): EXT_TYPE, EXT_ID, WORKDIR, LOG_DIR, QUARTO_CHANNEL,
# RUN_TIMEOUT (time limit of the container in seconds)
# Inputs (cwd): render_dir contents; ${WORKDIR}/ext-meta.json
# Outputs (q2 channel only): ${LOG_DIR}/q2-diagnostics.jsonl,
# ${WORKDIR}/render-plan.jsonl (the list of renders), ${WORKDIR}/outputs/N/ (the
# new files of render N), and exit code 66 when nothing was rendered
#
# The channel "reference" repeats the renders of render-plan.jsonl with
# Quarto 1. It fills ${WORKDIR}/outputs/N/ and ${LOG_DIR}/reference.log.

# Activate local venv if created during dependency install.
# Preserve access to the image-level venv site-packages so pre-installed
# packages (jupyter, shinylive, pyyaml, etc.) remain importable. The share is
# a .pth file rather than PYTHONPATH: site.py appends the paths it reads from
# a .pth file after the local site-packages, so the versions the repository
# locked keep priority and the image venv only fills genuine gaps. It is also
# limited to an image venv built on the same Python minor version: compiled
# extension modules carry an interpreter-specific suffix, so sharing across
# versions hides the local copy behind one the interpreter cannot import.
IMAGE_VENV="${IMAGE_VENV:-/home/vscode/.venv}"
if [[ -f .venv/bin/activate ]]; then
	# shellcheck disable=SC1091 # created at runtime by uv venv
	source .venv/bin/activate
	if ! read -r venv_tag venv_sitedir < <(
		python3 -c 'import site, sys; print("python%d.%d" % sys.version_info[:2], site.getsitepackages()[0])'
	); then
		echo "Could not inspect the project venv Python for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
		exit 1
	fi
	image_sp="${IMAGE_VENV}/lib/${venv_tag}/site-packages"
	if [[ -d "${image_sp}" ]]; then
		printf '%s\n' "${image_sp}" >"${venv_sitedir}/zz-image-venv.pth"
	else
		image_tags=""
		for lib in "${IMAGE_VENV}"/lib/python*/; do
			[[ -d "${lib}" ]] || continue
			image_tags="${image_tags:+${image_tags}, }$(basename "${lib}")"
		done
		# Also on the job log: this decides which packages the render can
		# import, so it must be readable without opening the extension log.
		mismatch="Image venv (${image_tags:-none}) does not match the project venv (${venv_tag}) for ${EXT_ID}; its packages are not shared."
		echo "${mismatch}"
		echo "${mismatch}" >>"${LOG_DIR}/stdout.log"
	fi
fi

# reticulate: prefer its own uv-managed ephemeral environment over the image
# venv (VIRTUAL_ENV, discovery step 5) so Python packages declared via
# py_require() are installed and used to execute the Python cells.
export RETICULATE_USE_MANAGED_VENV=yes

quarto_render() {
	local log_name="$1"
	shift
	if ! quarto render "$@" --log "${WORKDIR}/${log_name}.log" --log-level info \
		>>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log"; then
		echo "Render failed, retrying once..." >>"${LOG_DIR}/stderr.log"
		quarto render "$@" --log "${WORKDIR}/${log_name}.log" --log-level info \
			>>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log" || return 1
	fi
}

readonly NOTHING_RENDERED=66
q2_rendered=false
# Number of the last render, and whether the outputs of all renders are saved.
render_number=0
outputs_saved=true

# Copy the files that the last attempt of a render wrote, with their path
# relative to the repository. A later render can thus not overwrite them.
# Arguments:
#   $1 - Number of the render
#   $2 - File as old as the start of the attempt
save_outputs() {
	local target="${WORKDIR}/outputs/$1"
	rm -rf "${target}" && mkdir -p "${target}" && (
		cd "${repo_root}" &&
			find . \( -name .quarto -o -name .git -o -name .venv -o -name _freeze \) -prune \
				-o -type f -newer "$2" -print0 |
			tar -cf - --null -T - | tar -xof - -C "${target}"
	)
}

# Add the last render to the list of renders. Without all outputs there is no
# list, because a file that was not saved would look like a missing output.
# Arguments:
#   $1 - Document, empty for a whole project
#   $2 - Format, empty for a whole project
#   $3 - Targets: document, format and output name, one target for each line
plan_render() {
	local plan="${WORKDIR}/render-plan.jsonl"
	if [[ "${outputs_saved}" == false ]]; then
		rm -f "${plan}"
		return 0
	fi
	jq -Rnc --argjson render "${render_number}" --arg document "${1#./}" --arg format "$2" '
		{$render, $document, $format, targets: [inputs | select(. != "") | split("\u001f")
			| {document: (.[0] | ltrimstr("./")), format: .[1], output: .[2]}]}
	' <<<"$3" >>"${plan}"
}

# Render with Quarto 2, and try a failure one more time. There is no second run
# when it would not fit in the time limit of the container, because a timeout
# hides the reason of the failure. Only the diagnostics of the last run count.
# Exits when the render fails or writes no file.
# Arguments:
#   $@ - Arguments of q2 render
q2_render() {
	local diagnostics="${WORKDIR}/q2-stderr" marker="${WORKDIR}/q2-marker"
	local attempt status start
	for attempt in 1 2; do
		if [[ "${attempt}" -eq 2 ]]; then
			echo "Render failed, retrying once..." >>"${LOG_DIR}/stderr.log"
		fi
		status=0
		start="${SECONDS}"
		touch "${marker}"
		# This script comes from stdin, so the command must not read it.
		q2 render "$@" -M latex-auto-install:true --json-errors </dev/null \
			>>"${LOG_DIR}/stdout.log" 2>"${diagnostics}" || status=$?
		[[ "${status}" -ne 0 ]] || break
		# The second run probably takes as long as the first.
		((SECONDS + SECONDS - start < RUN_TIMEOUT)) || break
	done
	q2_rendered=true

	# awk ends the last line, so that the next render starts on a new one.
	awk 1 "${diagnostics}" >>"${LOG_DIR}/q2-diagnostics.jsonl"
	jq -Rr '. as $line
		| [fromjson? | objects
			| .rendered, ((.code | strings | "[\(.)] ") // "") + (.title | strings)
			| strings][0] // $line
	' "${diagnostics}" >>"${LOG_DIR}/stderr.log"

	[[ "${status}" -eq 0 ]] || exit 1
	# An output directory can be above the project, so search the repository.
	if [[ -z "$(find "${repo_root}" -newer "${marker}" -type f -not -path '*/.quarto/*' -print -quit)" ]]; then
		echo "Quarto 2 wrote no output file: q2 render $*" >>"${LOG_DIR}/stderr.log"
		exit "${NOTHING_RENDERED}"
	fi

	render_number=$((render_number + 1))
	if ! save_outputs "${render_number}" "${marker}" 2>>"${LOG_DIR}/stderr.log"; then
		echo "Could not save the outputs of render ${render_number}." >>"${LOG_DIR}/stderr.log"
		outputs_saved=false
	fi
}

# Print the formats of a document, one for each line.
# Arguments:
#   $1 - Document
document_formats() {
	quarto inspect "$1" 2>/dev/null </dev/null | jq -r '.formats | keys[]' 2>/dev/null
}

# Print the formats of a document for Quarto 2, one for each line, each with the
# name of its output. Quarto 2 has no inspect command, so Quarto 1 answers.
# Exits when there is none.
# Arguments:
#   $1 - Document
q2_document_formats() {
	local formats
	formats=$(quarto inspect "$1" 2>/dev/null </dev/null | jq -r --arg stem "$(basename "$1" .qmd)" '
		.formats
		| keys[] as $format
		| .[$format]
		| (.pandoc["output-file"] // $stem | tostring | gsub("[[:cntrl:]]"; "")) as $name
		| (.render["output-ext"] // "" | tostring | if . == "" then . else ".\(.)" end) as $extension
		| [$format, $name + (if $name | endswith($extension) then "" else $extension end)]
		| join("\u001f")
	' 2>/dev/null) || formats=""
	if [[ -z "${formats}" ]]; then
		echo "Quarto 1 reports no format for $1." >>"${LOG_DIR}/stderr.log"
		return "${NOTHING_RENDERED}"
	fi
	printf '%s\n' "${formats}"
}

# Render a document with Quarto 2, one time for each format.
# Arguments:
#   $1 - Document
#   $2 - Formats and output names, one format for each line
q2_render_formats() {
	local document="$1" fmt output
	while IFS=$'\x1f' read -r fmt output; do
		q2_render "${document}" --to "${fmt}"
		plan_render "${document}" "${fmt}" "${document}"$'\x1f'"${fmt}"$'\x1f'"${output}"
	done <<<"$2"
}

# Render a project with Quarto 2. This takes one format for each document, and
# nothing tells which one, so a document with several formats is then rendered
# to each of them.
#
# Quarto 1 takes the formats of a document from its front matter, its directory
# and the project. Documents with the same directory and the same names in
# "format" thus have the same formats, and one inspection is enough for all of
# them. Only the name of the document in the output names is then different.
q2_render_project() {
	local root documents document group formats stem targets=""
	local -A formats_of=() stem_of=()
	local -a several=() several_formats=()
	root="$(pwd)"
	q2_render
	# Each line is a group and a document. A document is its own group when
	# Quarto 1 does not report its front matter, or when it names its output.
	documents=$(quarto inspect . 2>/dev/null </dev/null | jq -r --arg root "${root}/" '
		.fileInformation as $information
		| .files.input[]
		| ltrimstr($root) as $document
		| $information[$document].metadata as $metadata
		| any($metadata | .. | objects; has("output-file") or has("output-ext")) as $named
		# A null or false value turns a format off, so it is not an option.
		| ($metadata.format | if type == "object" then map_values(. != null and . != false) else . end) as $names
		| [(if $metadata and ($named | not) then [($document | split("/")[:-1]), $names] else $document end | tojson),
			$document]
		| join("\u001f")
	' 2>/dev/null) || documents=""
	if [[ -z "${documents}" ]]; then
		echo "Quarto 1 reports no document for the project." >>"${LOG_DIR}/stderr.log"
		exit "${NOTHING_RENDERED}"
	fi
	while IFS=$'\x1f' read -r group document; do
		stem="$(basename "${document}" .qmd)"
		if [[ -z "${formats_of["${group}"]:-}" ]]; then
			formats_of["${group}"]=$(q2_document_formats "${document}") || exit "${NOTHING_RENDERED}"
			stem_of["${group}"]="${stem}"
		fi
		formats="${formats_of["${group}"]//$'\x1f'"${stem_of["${group}"]}."/$'\x1f'"${stem}."}"
		if [[ "${formats}" == *$'\n'* ]]; then
			several+=("${document}")
			several_formats+=("${formats}")
		else
			targets+="${document}"$'\x1f'"${formats}"$'\n'
		fi
	done <<<"${documents}"
	plan_render "" "" "${targets}"

	local i
	for i in "${!several[@]}"; do
		q2_render_formats "${several[i]}" "${several_formats[i]}"
	done
}

# Repeat the renders of Quarto 2 with Quarto 1, in the same order. Exits when a
# render fails two times, or when there is no list of renders.
render_reference() {
	local log="${LOG_DIR}/reference.log" marker="${WORKDIR}/reference-marker"
	local renders number document fmt attempt status
	local -a arguments
	renders=$(jq -rs 'sort_by(.render)[] | [(.render | floor), .document, .format] | join("\u001f")' \
		"${WORKDIR}/render-plan.jsonl" 2>>"${log}") || renders=""
	if [[ -z "${renders}" ]]; then
		echo "There is no list of renders to repeat." >>"${log}"
		exit 1
	fi
	while IFS=$'\x1f' read -r number document fmt; do
		arguments=()
		[[ -z "${document}" ]] || arguments=("${document}" --to "${fmt}")
		for attempt in 1 2; do
			if [[ "${attempt}" -eq 2 ]]; then
				echo "Render failed, retrying once..." >>"${log}"
			fi
			status=0
			touch "${marker}"
			quarto render "${arguments[@]}" -M latex-auto-install:true </dev/null >>"${log}" 2>&1 || status=$?
			[[ "${status}" -ne 0 ]] || break
		done
		[[ "${status}" -eq 0 ]] || exit 1
		if ! save_outputs "${number}" "${marker}" 2>>"${log}"; then
			echo "Could not save the outputs of render ${number}." >>"${log}"
			exit 1
		fi
	done <<<"${renders}"
}

render_single_qmd() {
	local qmd="$1"
	local base
	base="$(basename "${qmd}" .qmd)"
	local formats
	if [[ "${QUARTO_CHANNEL:-}" == "q2" ]]; then
		formats=$(q2_document_formats "${qmd}") || exit "${NOTHING_RENDERED}"
		q2_render_formats "${qmd}" "${formats}"
		return 0
	fi
	formats=$(document_formats "${qmd}") || formats=""
	if [[ -z "${formats}" ]]; then
		quarto_render "${base}" "${qmd}" || exit 1
	else
		while IFS= read -r fmt; do
			quarto_render "${base}-${fmt}" "${qmd}" --to "${fmt}" || exit 1
		done <<<"${formats}"
	fi
}

# Whether a project puts _extensions in place itself, for example with a
# pre-render copy. A link would collide with that copy. A comment counts too: a
# script can make the copy, and the comment is then the only sign of it.
# Arguments:
#   $@ - Project files, which can be missing
manages_extensions() {
	grep -qs '_extensions' "$@"
}

# Print the path from a directory up to one of its ancestors, with a final slash.
# Arguments:
#   $1 - Directory
#   $2 - Ancestor, as a prefix of the directory
up_to() {
	local directory="$1" up=""
	while [[ "${directory}" != "$2" ]]; do
		directory="$(dirname "${directory}")"
		up+="../"
	done
	echo "${up}"
}

# A project below the root of the repository does not see the _extensions of the
# repository. Link the nearest one above it.
repo_root="$(cd "${WORKDIR}/repo" && pwd -P)"
if [[ ! -e _extensions ]] && [[ "$(pwd -P)" == "${repo_root}/"* ]] &&
	! manages_extensions _quarto.yml _quarto.yaml; then
	ancestor="$(pwd -P)"
	while [[ "${ancestor}" != "${repo_root}" ]]; do
		ancestor="$(dirname "${ancestor}")"
		if [[ -d "${ancestor}/_extensions" ]]; then
			ln -s "$(up_to "$(pwd -P)" "${ancestor}")_extensions" _extensions
			break
		fi
	done
fi

# Extension dev repos keep _extensions at the repo root and symlink it into
# example/test subprojects, where the link is typically gitignored. Recreate
# those links so nested _quarto.yml projects resolve the extension when their
# documents are rendered individually. docs/ is skipped because a documentation
# website there is never rendered as part of a repository that has other
# content; see the discovery below.
root_ext="$(pwd)/_extensions"
if [[ -d "${root_ext}" ]]; then
	while IFS= read -r -d '' qy; do
		proj_dir="$(dirname "${qy}")"
		[[ "${proj_dir}" == "." ]] && continue
		[[ -e "${proj_dir}/_extensions" ]] && continue
		manages_extensions "${qy}" && continue
		ln -s "$(up_to "${proj_dir}" .)_extensions" "${proj_dir}/_extensions"
	done < <(find . \( -name _quarto.yml -o -name _quarto.yaml \) -not -path './_extensions/*' -not -path './docs/*' -print0)
fi

# List the documents outside the extension, separated by a null character.
# Arguments:
#   $@ - Extra conditions for find
find_documents() {
	find . -name '*.qmd' -not -path './_extensions/*' "$@" -print0
}

if [[ "${QUARTO_CHANNEL:-}" == "reference" ]]; then
	render_reference
elif [[ -f _quarto.yml ]] || [[ -f _quarto.yaml ]]; then
	if [[ "${QUARTO_CHANNEL:-}" == "q2" ]]; then
		q2_render_project
	else
		quarto_render "project" || exit 1
	fi
elif [[ "${EXT_TYPE}" == "document" ]]; then
	qmd_files=$(jq -r '.qmd_files[]?' "${WORKDIR}/ext-meta.json")
	while IFS= read -r qmd; do
		if [[ "${qmd}" == /* ]] || [[ "${qmd}" == *".."* ]]; then continue; fi
		if [[ -f "${qmd}" ]]; then
			render_single_qmd "${qmd}"
		fi
	done <<<"${qmd_files}"
else
	# A documentation website under docs/ is a separate project that documents
	# the extension rather than exercising it, and it often stages the extension
	# with a script the harness knows nothing about, so rendering it reports a
	# failure the extension does not have. Keep it out of the discovery, unless
	# the repository holds nothing else: rendering the site is still better than
	# rendering nothing, which the loop below would report as a pass.
	#
	# tests/ at the root is left out too. Its documents are written for a test
	# runner: some must fail, and others need files that the runner puts in place.
	mapfile -d '' qmd_found < <(find_documents -not -path './docs/*' -not -path './tests/*')
	if [[ "${#qmd_found[@]}" -eq 0 ]]; then
		mapfile -d '' qmd_found < <(find_documents -not -path './docs/*')
	fi
	if [[ "${#qmd_found[@]}" -eq 0 ]]; then
		mapfile -d '' qmd_found < <(find_documents)
	fi
	for qmd in "${qmd_found[@]}"; do
		render_single_qmd "${qmd}"
	done
fi

if [[ "${QUARTO_CHANNEL:-}" == "q2" ]] && [[ "${q2_rendered}" == false ]]; then
	echo "No document to render." >>"${LOG_DIR}/stderr.log"
	exit "${NOTHING_RENDERED}"
fi
