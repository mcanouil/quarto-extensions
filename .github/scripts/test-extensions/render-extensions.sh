#!/usr/bin/env bash
set -euo pipefail

# Render extensions for the test-extensions workflow.
# Inputs (env): QUARTO_CHANNEL, RENDER_CONCURRENCY (default 2)
# Inputs (files): clone-manifest.json, quarto-version.txt
# Outputs (files): results.json

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=docker-config.sh
source "${SCRIPT_DIR}/docker-config.sh"
# shellcheck source=quarto-required.sh
source "${SCRIPT_DIR}/quarto-required.sh"
# shellcheck source=q2-verdict.sh
source "${SCRIPT_DIR}/q2-verdict.sh"

RENDER_CONCURRENCY="${RENDER_CONCURRENCY:-2}"
if [[ ! "${RENDER_CONCURRENCY}" =~ ^[1-9][0-9]*$ ]]; then
	echo "::error::Invalid RENDER_CONCURRENCY value '${RENDER_CONCURRENCY}'. Expected a positive integer."
	exit 1
fi

results_dir=$(mktemp -d)
trap 'rm -rf "${results_dir}"' EXIT
quarto_version=$(cat quarto-version.txt)
echo "Quarto version: ${quarto_version} (${QUARTO_CHANNEL})"

# The image of the q2 channel also holds the Quarto 1 of the comparison.
quarto_1_version=""
if [[ "${QUARTO_CHANNEL}" == "q2" ]]; then
	quarto_1_version=$(docker run --rm --user vscode \
		--cap-drop=ALL --read-only --network=none \
		render-image quarto --version | head -n 1 | tr -d '\r') || true
	if [[ ! "${quarto_1_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		echo "::warning::Unexpected Quarto 1 version format. The comparisons have no version."
		quarto_1_version=""
	fi
fi

ext_count=$(jq 'length' clone-manifest.json)

# The source policy and the dependency step must read the same allowlist.
export DEP_POLICY_ALLOWLIST_FILE="${DEP_POLICY_ALLOWLIST_FILE:-${GITHUB_WORKSPACE}/.github/scripts/test-extensions/dependency-policy-allowlist.txt}"

# Limits of the comparison with Quarto 1, in bytes.
readonly COMPARISON_LIMIT=65536
readonly COMPARISON_LOG_LIMIT=1048576
readonly RENDER_PLAN_LIMIT=1048576

# Make a new, empty directory in a work directory that a container could
# change. Fails if the old path is still there, so that the caller never
# writes through a link.
# Arguments:
#   $1 - Path, directly below the work directory
fresh_dir() {
	local path="$1"
	chmod u+rwx "${path%/*}" || true
	remove_tree "${path}"
	mkdir -m 700 "${path}"
}

# Copy the start of stdin to stdout. Reads the rest too, because a container
# that cannot write would fail.
# Arguments:
#   $1 - Limit in bytes
limit_stream() {
	head -c "$1"
	cat >/dev/null
}

# Copy the logs of a finished container to the published logs. Takes four
# files by name, and only regular files: the container chose what is there.
# Arguments:
#   $1 - Work directory
#   $2 - Directory of the published logs
collect_logs() {
	local source_dir="$1/logs" log_dir="$2" name
	if [[ -L "${source_dir}" ]] || [[ ! -d "${source_dir}" ]]; then
		return 0
	fi
	for name in stdout.log stderr.log reference.log extension-test.json; do
		if [[ -L "${source_dir}/${name}" ]] || [[ ! -f "${source_dir}/${name}" ]]; then
			continue
		fi
		if [[ "${name}" == "reference.log" ]]; then
			# A failure is at the end. A file above the limit of a log would
			# fail the whole batch.
			tail -c "${COMPARISON_LOG_LIMIT}" "${source_dir}/${name}" >"${log_dir}/${name}"
		elif [[ "${name}" == *.log ]]; then
			cat "${source_dir}/${name}" >>"${log_dir}/${name}"
		else
			cp -P "${source_dir}/${name}" "${log_dir}/${name}"
		fi || echo "::warning::Could not collect ${source_dir}/${name}."
	done
}

# Run a script from stdin in a container for one entry. The container writes
# its logs to LOG_DIR in the work directory, and never sees the published logs.
# RENDER_SOURCE is the directory that the container sees as the work directory
# (default: the work directory).
docker_run_render() {
	local run_timeout="$1" workdir="$2" log_dir="$3" render_dir="$4"
	local source_dir="${RENDER_SOURCE:-$2}"
	shift 4
	fresh_dir "${source_dir}/logs" || return 1
	local run_status=0
	run_container "render-$(basename "${workdir}")" "${run_timeout}" -i \
		--user "${DOCKER_USER}" \
		"${DOCKER_SECURITY_OPTS[@]}" \
		-v "${source_dir}:${workdir}" \
		"$@" \
		-e RUN_TIMEOUT="${run_timeout}" \
		-e NO_COLOR=1 \
		-e QUARTO_CHROMIUM="/usr/bin/google-chrome-stable" \
		-e LOG_DIR="${workdir}/logs" \
		-e HOME="${workdir}" \
		-e XDG_CACHE_HOME="${workdir}/.cache" \
		-e TEXMFVAR="/tmp/texmf-var" \
		-e TEXMFCONFIG="/tmp/texmf-config" \
		-e UV_CACHE_DIR="${workdir}/cache/uv" \
		-e JULIA_DEPOT_PATH="${workdir}/cache/julia:" \
		-e R_LIBS_USER="${workdir}/cache/r-lib" \
		-e RIG_CACHE_DIR="${workdir}/cache/rig" \
		-e RIG_CONCURRENT_INSTALLS=2 \
		-w "${render_dir}" \
		render-image \
		bash || run_status=$?
	collect_logs "${source_dir}" "${log_dir}"
	return "${run_status}"
}

# Copy a work directory for Quarto 1, without the package cache and the logs.
# An incomplete copy is removed.
# Arguments:
#   $1 - Work directory
#   $2 - Path of the copy
copy_for_reference() (
	shopt -s dotglob nullglob
	mkdir -m 700 "$2" || exit 1
	# Docker would make a missing mount point as root.
	mkdir -m 700 "$2/cache" || exit 1
	for path in "$1"/*; do
		case "${path##*/}" in
		cache | logs) continue ;;
		esac
		if ! cp -a "${path}" "$2/" 2>/dev/null; then
			remove_tree "$2"
			exit 1
		fi
	done
)

# Add the Quarto 2 version key to the project files of an entry. A failure is
# only a line in the log.
# Arguments:
#   $1 - Work directory
#   $2 - Directory of the published logs
declare_quarto_2() {
	local workdir="$1" log_dir="$2"
	# bash reads one line, and Python reads the rest.
	{
		printf 'exec python3 -I - %q\n' "${workdir}/repo"
		cat "${SCRIPT_DIR}/declare-quarto-2.py"
	} | docker_run_render 60 "${workdir}" "${log_dir}" "${workdir}" \
		-e HARNESS_STEP=declare 2>&1 |
		limit_stream "${COMPARISON_LOG_LIMIT}" >>"${log_dir}/stdout.log" ||
		echo "Could not declare Quarto 2 in the project files." >>"${log_dir}/stderr.log"
}

# Repeat the renders of Quarto 2 with Quarto 1, in the copy of the work
# directory. Fails when there is nothing to compare with.
# Arguments:
#   $1 - Work directory
#   $2 - Copy of the work directory
#   $3 - Directory of the published logs
#   $4 - Render directory
render_reference() {
	local workdir="$1" reference="$2" log_dir="$3" render_dir="$4"
	local plan="${workdir}/render-plan.jsonl" size
	[[ -d "${reference}" ]] || return 1
	# The containers of the entry could replace these with links. Docker would
	# follow the link of a mount.
	[[ -d "${workdir}/cache" ]] && [[ ! -L "${workdir}/cache" ]] || return 1
	[[ -f "${plan}" ]] && [[ ! -L "${plan}" ]] || return 1
	size=$(wc -c <"${plan}") || return 1
	((size <= RENDER_PLAN_LIMIT)) || return 1
	remove_tree "${reference}/render-plan.jsonl"
	cp -P "${plan}" "${reference}/render-plan.jsonl" || return 1

	RENDER_SOURCE="${reference}" docker_run_render 300 "${workdir}" "${log_dir}" "${render_dir}" \
		-v "${workdir}/cache:${workdir}/cache" \
		-e EXT_TYPE="${ext_type}" \
		-e EXT_ID="${id}" \
		-e WORKDIR="${workdir}" \
		-e QUARTO_CHANNEL=reference \
		<"${SCRIPT_DIR}/render-inner.sh"
}

# Compare the outputs of the two versions in a container that runs no code of
# the repository. Fails when the container fails.
# Arguments:
#   $1 - Work directory
#   $2 - Copy of the work directory
#   $3 - Directory of the published logs
#   $4 - Render directory
#   $5 - File for the answer of the container
run_comparison() {
	local workdir="$1" reference="$2" log_dir="$3" render_dir="$4" answer="$5"
	{
		run_container "compare-$(basename "${workdir}")" 120 -i \
			--user "${DOCKER_USER}" \
			"${DOCKER_SECURITY_OPTS[@]}" \
			--network none \
			--read-only \
			-v "${workdir}:/quarto-2:ro" \
			-v "${reference}:/quarto-1:ro" \
			-w / \
			render-image \
			python3 -I - /quarto-2 /quarto-1 "${render_dir#"${workdir}/"}" \
			<"${SCRIPT_DIR}/compare-outputs.py" 2>&3 |
			limit_stream "${COMPARISON_LIMIT}" >"${answer}"
	} 3>&1 | limit_stream "${COMPARISON_LOG_LIMIT}" >"${log_dir}/comparison.log"
}

# Print the checked comparison of an entry that Quarto 2 rendered.
# Arguments:
#   $1 - Work directory
#   $2 - Copy of the work directory
#   $3 - Directory of the published logs
#   $4 - Render directory
#   $5 - File for the answer of the container
compare_with_quarto_1() {
	local workdir="$1" reference="$2" log_dir="$3" render_dir="$4" answer="$5"
	if ! render_reference "${workdir}" "${reference}" "${log_dir}" "${render_dir}" >&2; then
		echo '{"state":"no-reference"}' >"${answer}"
	elif ! run_comparison "${workdir}" "${reference}" "${log_dir}" "${render_dir}" "${answer}"; then
		echo '{"state":"not-comparable"}' >"${answer}"
	fi
	jq -Rsc -L "${SCRIPT_DIR}" --arg version "${quarto_1_version}" '
		include "comparison";
		((fromjson? | objects) // {state: "not-comparable"})
		| .quarto_1_version = $version
		| checked_comparison
	' "${answer}"
}

readonly FRAMEWORK_DIR="${GITHUB_WORKSPACE}/extension-test"
readonly FRAMEWORK_RUNNER="${FRAMEWORK_DIR}/_extensions/extension-test/run.lua"
# A catalogue sweep must finish, and a generated document per shortcode per
# format grows with the extension rather than with the catalogue.
readonly FRAMEWORK_MAX_GENERATED=40
readonly FRAMEWORK_TIMEOUT=600

# Whether any entry in this batch will call the framework at all.
framework_required() {
	local manifest="$1"
	if jq -e '[.[] | .ext.test_mode // "render-only"] | any(. != "render-only")' \
		"${manifest}" >/dev/null 2>&1; then
		echo "yes"
	else
		echo "no"
	fi
}

# docker_run_render's caller swallows a non-zero exit with `|| true`, so a
# layout change at a future framework tag that moves or renames the runner
# would otherwise be silent: every framework run would quietly fail closed
# and every entry would fall back to the render. Fail loudly instead, once,
# before any extension is processed.
#
# Only for a batch that needs it. check-extensions/preflight-render.sh runs
# this script for a pull request, its workflow does not check the framework
# out, and it turns a non-zero exit into a warning. An unconditional guard
# there aborts before the first entry renders, leaves results.json unwritten,
# and lets a blocking preflight report no failure at all.
if [[ "$(framework_required clone-manifest.json)" == "yes" ]] && [[ ! -f "${FRAMEWORK_RUNNER}" ]]; then
	echo "::error::Framework runner not found at ${FRAMEWORK_RUNNER}."
	exit 1
fi

# Whether the framework runs for this entry at all.
#
# Only where its verdict can be used. override_applies discards the verdict of
# an entry that already failed, so running the framework there would execute
# the code of a repository the dependency source policy refused to execute,
# spend a container timeout on a clone that may not exist, and publish case
# counts from a probe whose result was thrown away.
framework_runs() {
	local mode="$1" pre_status="$2"
	if [[ "${mode}" == "render-only" ]] || [[ "${pre_status}" != "pass" ]]; then
		echo "no"
		return 0
	fi
	echo "yes"
}

# Run the pinned framework against one clone. Its JSON is collected with the
# logs of the container, so it travels with the logs the entry publishes.
#
# The root is the clone root, not the render directory. detect_test_mode reads
# repository-root paths, and for a project entry the render directory is the
# project path below it, holding neither _extensions/ nor tests/. Rooting here
# keeps the framework looking where the mode was decided.
run_framework() {
	local mode="$1" workdir="$2" log_dir="$3"
	local repo_root="${workdir}/repo"
	local tests_dir layers

	case "${mode}" in
	suite)
		tests_dir="${repo_root}/tests"
		layers=(--layer conformance --layer render --layer smoke)
		;;
	schema | conformance)
		# The catalogue supplies the project, so the repository's own
		# tests/_quarto.yml is never read and none of its render scripts run.
		tests_dir="${workdir}/framework-tests"
		fresh_dir "${tests_dir}" || return 0
		printf 'project:\n  type: default\n  output-dir: _output\n' >"${tests_dir}/_quarto.yml"
		if [[ "${mode}" == "schema" ]]; then
			layers=(--layer conformance --layer smoke)
		else
			layers=(--layer conformance)
		fi
		;;
	*)
		return 0
		;;
	esac

	docker_run_render "${FRAMEWORK_TIMEOUT}" "${workdir}" "${log_dir}" "${repo_root}" \
		-v "${FRAMEWORK_DIR}:${FRAMEWORK_DIR}:ro" \
		<<-EOF || true
			set -uo pipefail
			quarto pandoc lua "${FRAMEWORK_RUNNER}" \
				--root "${repo_root}" \
				--tests "${tests_dir}" \
				--json "${workdir}/logs/extension-test.json" \
				--tap /dev/null \
				--quiet \
				--max-generated ${FRAMEWORK_MAX_GENERATED} \
				${layers[*]}
		EOF
}

# Read the framework's own verdict out of its JSON.
#
# The exit code is not consulted on purpose: an all-skip run exits 0 and is
# otherwise indistinguishable from a clean one, and this is the difference the
# caller needs in order to decide whether to fall back to the render.
#
# `rendered` counts the cases the rendering layers actually decided, which is
# not the same as the run passing. An extension contributing only a project
# type passes conformance and skips its one smoke case, because generate.lua
# names a contributed project type as a gap rather than half-generating it. It
# would otherwise be recorded as a pass having rendered nothing.
#
# Prints: status<TAB>total<TAB>pass<TAB>fail<TAB>skip<TAB>rendered, where
# status is `none` when there is nothing readable. Unlike the other harness
# rows, this one is tab-joined, which is safe only because no field can be
# empty: a tab-split read merges empty fields. A field that can be empty must
# move this row to row.jq.
framework_verdict() {
	local json="$1"
	if [[ ! -s "${json}" ]]; then
		printf 'none\t0\t0\t0\t0\t0\n'
		return 0
	fi
	# Only a bounded enum and four integers may reach the published catalogue.
	# The JSON is written inside the container by the repository's own
	# extension, so a repository can put anything there. `count` coerces a
	# string, a boolean or an array down to the default, and rounds what is
	# left into a whole number within range: `numbers` alone still admits a
	# fraction, a negative and a huge exponent, all of which would travel
	# through @tsv and later --argjson into a field the design describes as a
	# bounded integer. The ceiling is far above any real run, which
	# --max-generated caps at a few dozen cases.
	jq -r '
		def count: (numbers // 0) | floor
			| if . < 0 then 0 elif . > 1000000 then 1000000 else . end;
		[(.status | if IN("pass", "fail", "skip") then . else "none" end),
		 (.summary.total | count), (.summary.pass | count),
		 (.summary.fail | count), (.summary.skip | count),
		 ([(.layers.render // {}), (.layers.smoke // {})]
		  | map((.pass | count) + (.fail | count)) | add)]
		| @tsv
	' "${json}" 2>/dev/null || printf 'none\t0\t0\t0\t0\t0\n'
}

# Whether the framework's verdict replaces the render's.
#
# Replacing the render must never mean checking less, so three things must all
# hold: the mode is one where the framework renders, it reached a verdict, and
# it actually decided at least one rendering case. The third is not implied by
# the second. An extension contributing only a project type passes conformance
# and skips its only smoke case, so the run reports pass while having rendered
# nothing; taking that verdict would mark the entry green and drop the render
# it gets today.
#
# The rendered-case test is unconditional, so it drops a framework failure as
# well as a framework pass. A schema-mode entry whose conformance layer fails
# while its smoke layer only skips reports no rendered case, and the entry
# publishes green. That is a deliberate limit on what the sweep asserts rather
# than an oversight. Schema mode is imposed by the catalogue rather than adopted
# by the author, so accepting the failure alone would fail an extension on
# checks its author never chose.
framework_decides() {
	local mode="$1" verdict="$2" fail_count="$3" rendered="$4"
	case "${mode}" in
	suite | schema) ;;
	*)
		echo "no"
		return 0
		;;
	esac
	if [[ "${rendered}" -lt 1 ]]; then
		echo "no"
		return 0
	fi
	if [[ "${verdict}" == "pass" ]] || { [[ "${verdict}" == "fail" ]] && [[ "${fail_count}" -gt 0 ]]; }; then
		echo "yes"
	else
		echo "no"
	fi
}

# Whether the framework's verdict overrides the render's status.
#
# The framework may add a failure the render missed, but must never erase one
# the render already found: a clone, policy, dependency or render failure is a
# fact about the entry that a later, decoupled probe cannot disprove. So the
# override only ever applies when the render itself was clean going in.
override_applies() {
	local pre_status="$1" mode="$2" verdict="$3" fail_count="$4" rendered="$5"
	if [[ "${pre_status}" != "pass" ]]; then
		echo "no"
		return 0
	fi
	framework_decides "${mode}" "${verdict}" "${fail_count}" "${rendered}"
}

render_extension() {
	local i="$1"

	local id ext_type status workdir render_dir log_dir log_path ext
	IFS=$'\x1f' read -r id ext_type status workdir render_dir log_dir log_path < <(
		jq -r -L "${SCRIPT_DIR}" "include \"row\"; .[${i}] | [.id, .type, .clone_status, .workdir, .render_dir, .log_dir, .log_path] | row" clone-manifest.json
	)
	ext=$(jq -c ".[${i}].ext" clone-manifest.json)

	if [[ -z "${id}" ]] || [[ -z "${ext_type}" ]] || [[ -z "${status}" ]] || [[ -z "${workdir}" ]] || [[ -z "${render_dir}" ]] || [[ -z "${log_dir}" ]] || [[ -z "${log_path}" ]]; then
		echo "::warning::Skipping malformed clone-manifest entry at index ${i}."
		return
	fi

	# Stage of a failure or a skip: clone|quarto-version|policy|deps|render|
	# extension-test (empty on pass)
	local stage="" failure_reason="" q2_other_codes="[]" comparison="null"
	local reference="${GITHUB_WORKSPACE}/reference-${i}"
	if [[ "${status}" == "fail" ]]; then
		stage="clone"
		failure_reason="clone failed"
	elif [[ "${status}" == "skip" ]]; then
		stage="clone"
		failure_reason="repository-inaccessible"
	else
		# Quarto refuses to load an extension that needs a newer version, so a
		# render on this channel says nothing about the extension.
		local required
		required=$(required_quarto_version "${workdir}/repo")
		if quarto_too_old "${quarto_version}" "${required}"; then
			status="skip"
			stage="quarto-version"
			failure_reason="requires Quarto >=${required}"
			echo "Skipped ${id}: ${failure_reason}, and this channel has ${quarto_version}." >>"${log_dir}/stdout.log"
		fi
	fi

	if [[ "${status}" == "pass" ]]; then
		printf '%s\n' "${ext}" >"${workdir}/ext-meta.json"

		# Dependency source policy check
		if [[ -f "${render_dir}/renv.lock" ]] || [[ -f "${render_dir}/uv.lock" ]] || [[ -f "${render_dir}/requirements.txt" ]] || [[ -f "${render_dir}/Project.toml" ]] || [[ -f "${render_dir}/JuliaProject.toml" ]]; then
			if ! (cd "${render_dir}" && EXT_ID="${id}" bash "${SCRIPT_DIR}/dependency-policy.sh") \
				>>"${log_dir}/stdout.log" 2>>"${log_dir}/stderr.log"; then
				echo "::warning::Dependency policy check failed for ${id}."
				status="fail"
				stage="policy"
				failure_reason="dependency source policy violation"
			fi
		fi

		# Phase A: Install dependencies (network allowed)
		if [[ "${status}" == "pass" ]]; then
			dep_sources=()
			[[ -f "${render_dir}/renv.lock" ]] && dep_sources+=("renv.lock")
			[[ -f "${render_dir}/uv.lock" ]] && dep_sources+=("uv.lock")
			[[ -f "${render_dir}/requirements.txt" ]] && dep_sources+=("requirements.txt")
			[[ -f "${render_dir}/Project.toml" ]] && dep_sources+=("Project.toml")
			[[ -f "${render_dir}/JuliaProject.toml" ]] && dep_sources+=("JuliaProject.toml")
			if [[ ${#dep_sources[@]} -eq 0 ]]; then
				dep_sources+=("auto-detect")
			fi
			echo "Dependency install phase for ${id}: ${dep_sources[*]}" >>"${log_dir}/stdout.log"
			local allowlisted=false
			if grep -Fxq -e "${id}" "${DEP_POLICY_ALLOWLIST_FILE}" 2>/dev/null; then
				allowlisted=true
			fi
			run_dep_install() {
				docker_run_render 600 "${workdir}" "${log_dir}" "${render_dir}" \
					-e EXT_ID="${id}" \
					-e ALLOWLISTED="${allowlisted}" \
					<"${SCRIPT_DIR}/deps-install.sh"
			}
			dep_rc=0
			run_dep_install || dep_rc=$?
			# Retry once to absorb network flakes; a timeout already ate 600s, do not re-run it.
			if [[ "${dep_rc}" -ne 0 ]] && [[ "${dep_rc}" -ne 124 ]]; then
				echo "Dependency install failed (exit ${dep_rc}) for ${id}; retrying once." >>"${log_dir}/stderr.log"
				dep_rc=0
				run_dep_install || dep_rc=$?
			fi
			if [[ "${dep_rc}" -eq 124 ]]; then
				echo "Dependency install timed out (exit 124) for ${id}." >>"${log_dir}/stderr.log"
				echo "::warning::Dependency install timed out for ${id}."
				status="fail"
				stage="deps"
				failure_reason="timeout"
			elif [[ "${dep_rc}" -ne 0 ]]; then
				echo "Dependency install failed (exit ${dep_rc}) for ${id}." >>"${log_dir}/stderr.log"
				echo "::warning::Dependency install failed (exit ${dep_rc}) for ${id}."
				status="fail"
				stage="deps"
				failure_reason="exit ${dep_rc}"
			fi
		fi

		# Phase B: Render
		if [[ "${status}" == "pass" ]]; then
			if [[ "${QUARTO_CHANNEL}" == "q2" ]]; then
				if ! copy_for_reference "${workdir}" "${reference}"; then
					echo "Could not copy the files for the render with Quarto 1." >>"${log_dir}/stderr.log"
				fi
				declare_quarto_2 "${workdir}" "${log_dir}"
			fi
			render_rc=0
			docker_run_render 300 "${workdir}" "${log_dir}" "${render_dir}" \
				-e EXT_TYPE="${ext_type}" \
				-e EXT_ID="${id}" \
				-e WORKDIR="${workdir}" \
				-e QUARTO_CHANNEL="${QUARTO_CHANNEL}" \
				<"${SCRIPT_DIR}/render-inner.sh" || render_rc=$?
			if [[ "${QUARTO_CHANNEL}" == "q2" ]]; then
				# Quarto 2 exits with 0 when an extension does not load, so its
				# diagnostics decide too. The container can replace the log
				# directory with a link, which must not be followed.
				local diagnostics="${workdir}/logs/q2-diagnostics.jsonl"
				[[ ! -L "${workdir}/logs" ]] || diagnostics=""
				failure_reason=$(q2_reason "${diagnostics}" "${render_rc}")
				q2_other_codes=$(q2_codes "${diagnostics}")
				if [[ -n "${failure_reason}" ]]; then
					status="fail"
					stage="render"
				else
					comparison=$(compare_with_quarto_1 "${workdir}" "${reference}" "${log_dir}" \
						"${render_dir}" "${results_dir}/${i}.answer")
				fi
				remove_tree "${reference}"
			elif [[ "${render_rc}" -ne 0 ]]; then
				status="fail"
				stage="render"
				if [[ "${render_rc}" -eq 124 ]]; then
					failure_reason="timeout"
				else
					failure_reason="exit ${render_rc}"
				fi
			fi
		fi
	fi

	local pre_framework_status="${status}"
	local test_mode fw_status fw_total fw_pass fw_fail fw_skip fw_rendered
	test_mode=$(jq -r ".[${i}].ext.test_mode // \"render-only\"" clone-manifest.json)

	fw_status="none"
	fw_total=0
	fw_pass=0
	fw_fail=0
	fw_skip=0
	fw_rendered=0
	if [[ "$(framework_runs "${test_mode}" "${pre_framework_status}")" == "yes" ]]; then
		run_framework "${test_mode}" "${workdir}" "${log_dir}"
		# The fallback branches of framework_verdict always emit a trailing
		# newline, but `|| true` keeps this shard alive even if a future change
		# to that contract lets a delimiter-less read hit EOF again.
		IFS=$'\t' read -r fw_status fw_total fw_pass fw_fail fw_skip fw_rendered < <(
			framework_verdict "${log_dir}/extension-test.json"
		) || true
	fi

	if [[ "$(override_applies "${pre_framework_status}" "${test_mode}" "${fw_status}" "${fw_fail}" "${fw_rendered}")" == "yes" ]]; then
		if [[ "${fw_status}" == "fail" ]]; then
			status="fail"
			stage="extension-test"
			# Bounded on purpose: the detail is repository-derived text and
			# stays in the log rather than entering the published catalogue.
			failure_reason="cases-failed"
		else
			status="pass"
			stage=""
			failure_reason=""
		fi
	fi

	# Copy render logs to log directory
	find "${workdir}" -maxdepth 1 -name '*.log' -not -name 'stdout.log' -not -name 'stderr.log' -type f -exec cp -P {} "${log_dir}/" \; 2>/dev/null || true

	if [[ "${status}" == "pass" ]]; then
		echo "Result: ${id} PASSED"
	elif [[ "${status}" == "skip" ]]; then
		echo "::notice::Result: ${id} SKIPPED (${failure_reason})"
	else
		echo "::warning::Result: ${id} FAILED"
	fi

	jq -cn \
		--arg id "${id}" \
		--arg t "${ext_type}" \
		--arg s "${status}" \
		--arg l "${log_path}" \
		--arg qv "${quarto_version}" \
		--arg qc "${QUARTO_CHANNEL}" \
		--arg st "${stage}" \
		--arg fr "${failure_reason}" \
		--arg test_mode "${test_mode}" \
		--argjson fw_total "${fw_total}" \
		--argjson fw_pass "${fw_pass}" \
		--argjson fw_fail "${fw_fail}" \
		--argjson fw_skip "${fw_skip}" \
		--argjson codes "${q2_other_codes}" \
		--argjson comparison "${comparison}" \
		'{id: $id, type: $t, status: $s, log: $l, quarto_version: $qv, quarto_channel: $qc, stage: $st, failure_reason: $fr, test_mode: $test_mode, cases: {total: $fw_total, pass: $fw_pass, fail: $fw_fail, skip: $fw_skip}}
			+ (if $qc == "q2" then {codes: $codes} else {} end)
			+ (if $comparison != null and $s == "pass" then {comparison: $comparison} else {} end)' \
		>"${results_dir}/${i}.json"

	echo "Package cache for ${id}: $(du -sh "${workdir}/cache" 2>/dev/null | awk '{print $1}')"
	remove_tree "${workdir}"
}

# Static interleaved sharding: shard w renders indices i where
# i % RENDER_CONCURRENCY == w. Results are per-index files because subshell
# variable updates do not propagate to the parent.
render_shard() {
	local shard="$1"
	local i
	for ((i = shard; i < ext_count; i += RENDER_CONCURRENCY)); do
		render_extension "${i}"
	done
}

shard_pids=()
for ((w = 0; w < RENDER_CONCURRENCY; w++)); do
	render_shard "${w}" &
	shard_pids+=("$!")
done
for ((w = 0; w < RENDER_CONCURRENCY; w++)); do
	if ! wait "${shard_pids[w]}"; then
		echo "::warning::Render shard ${w} exited non-zero; its remaining extensions were not rendered."
	fi
done

shopt -s nullglob
result_files=("${results_dir}"/*.json)
shopt -u nullglob
if ((${#result_files[@]} > 0)); then
	jq -sc '.' "${result_files[@]}" >results.json
else
	echo '[]' >results.json
fi
# Count entries for which a render was executed: a pass, a failure at the
# render stage, or a failure at the extension-test stage (earlier stages
# never reach quarto render; an extension-test failure means the framework
# decided the entry after render_extension had already run the render).
count_renders() {
	jq '[.[] | select(.status == "pass" or .stage == "render" or .stage == "extension-test")] | length' "$1"
}

render_count=$(count_renders results.json)
# An entry that needs a newer Quarto has no render to run. An inaccessible
# repository still counts, because a network failure looks the same.
version_skip_count=$(jq '[.[] | select(.stage == "quarto-version")] | length' results.json)

if [[ "${ext_count}" -gt "${version_skip_count}" ]] && [[ "${render_count}" -eq 0 ]]; then
	echo "::error::No quarto render was executed for ${ext_count} extensions."
	exit 1
fi

echo "Rendered ${render_count}/${ext_count} extensions."
df -h /
echo "Results:"
jq '.' results.json
