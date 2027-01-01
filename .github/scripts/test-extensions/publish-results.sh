#!/usr/bin/env bash
set -euo pipefail

# Merge test results, generate summary, and publish to quarto-tests branch.
# Inputs (env): SKIPPED, GITHUB_STEP_SUMMARY, GITHUB_REPOSITORY,
# CHANNELS (default "release prerelease"), RESULTS_FILE (default
# test-results.json)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/retry.sh
source "${SCRIPT_DIR}/retry.sh"

read -r -a channels <<<"${CHANNELS:-release prerelease}"
channels_json=$(jq -nc '$ARGS.positional' --args "${channels[@]}")

# --- Merge results ---

skipped_json="${SKIPPED:-[]}"
if ! echo "${skipped_json}" | jq -e 'type == "array" and all(.[]; type == "string")' >/dev/null 2>&1; then
  echo "::warning::Invalid skipped payload from build-matrix. Falling back to empty list."
  skipped_json='[]'
fi

today=$(date -u +%Y-%m-%d)

existing_file="${RESULTS_FILE:-test-results.json}"
if [[ ! -f "${existing_file}" ]]; then
  echo '{}' >"${existing_file}"
fi
if ! jq -e 'type == "object"' "${existing_file}" >/dev/null 2>&1; then
  echo "::warning::Invalid existing ${existing_file} payload. Reinitialising to empty object."
  echo '{}' >"${existing_file}"
fi

shopt -s nullglob
result_files=(artefacts/results-batch-*/results.json)
# If only one artefact matches, download-artifact adds no folder for it.
if [[ -f artefacts/results.json ]]; then
  result_files+=(artefacts/results.json)
fi
if ((${#result_files[@]} > 0)); then
  raw_current_run=$(jq -sc 'add // []' "${result_files[@]}")
else
  raw_current_run='[]'
fi

current_run_file=$(mktemp)
trap 'rm -f "${current_run_file}"' EXIT

echo "${raw_current_run}" | jq -c '
  [ .[] |
    select(
      (.id | type == "string")
      and (.type | type == "string")
      and (.status | type == "string")
      and (.log | type == "string")
      and (.quarto_version | type == "string")
      and (.quarto_channel | type == "string")
    )
  ]
' >"${current_run_file}"
invalid_count=$(echo "${raw_current_run}" | jq '[.[] | select(
  (.id | type != "string")
  or (.type | type != "string")
  or (.status | type != "string")
  or (.log | type != "string")
  or (.quarto_version | type != "string")
  or (.quarto_channel | type != "string")
)] | length')
if [[ "${invalid_count}" -gt 0 ]]; then
  echo "::warning::Dropped ${invalid_count} malformed result entries from artefacts."
fi

jq -c -L "${SCRIPT_DIR}" --arg d "${today}" --slurpfile cur "${current_run_file}" '
  include "comparison";
  reduce $cur[0][] as $e (.;
    .[$e.id] = (
      .[$e.id] // {type: $e.type, results: []}
      | .type = $e.type
      | .results = (
          (.results | map(select(.quarto_version != $e.quarto_version or .quarto_channel != $e.quarto_channel)))
          + [{
              quarto_version: $e.quarto_version,
              quarto_channel: $e.quarto_channel,
              status: $e.status,
              log: $e.log,
              date: $d,
              stage: (($e.stage // "") | tostring),
              failure_reason: (($e.failure_reason // "") | tostring),
              test_mode: ($e.test_mode // "render-only"),
              cases: ($e.cases // {total: 0, pass: 0, fail: 0, skip: 0})
            } + (if $e | has("comparison") then {comparison: ($e.comparison | checked_comparison)} else {} end)]
        )
    )
  )
' "${existing_file}" >"${existing_file}.tmp" && mv "${existing_file}.tmp" "${existing_file}"

skipped_count=$(echo "${skipped_json}" | jq 'length')

read -r run_total run_pass run_fail run_skip run_skip_version run_fail_deps run_fail_render run_fail_extension_test run_fail_other < <(
  jq -r '
    . as $all
    | ($all | [.[].id] | unique | length) as $run_total
    | ($all | sort_by(.id) | group_by(.id)) as $groups
    | ([$groups[] | select(all(.status != "fail") and any(.status == "pass"))] | length) as $run_pass
    | ([$groups[] | select(any(.status == "fail"))] | length) as $run_fail
    | [$groups[] | select(all(.status == "skip"))] as $skips
    | ([$skips[] | select(all(.stage == "quarto-version"))] | length) as $run_skip_version
    | (($skips | length) - $run_skip_version) as $run_skip
    | ([$groups[] | select(any(.status == "fail"))
        | [.[] | select(.status == "fail") | .stage // ""]
        | if any(. == "deps") then "deps"
          elif any(. == "render") then "render"
          elif any(. == "extension-test") then "extension-test"
          else "other" end]) as $fail_stages
    | ($fail_stages | map(select(. == "deps")) | length) as $run_fail_deps
    | ($fail_stages | map(select(. == "render")) | length) as $run_fail_render
    | ($fail_stages | map(select(. == "extension-test")) | length) as $run_fail_extension_test
    | ($fail_stages | map(select(. == "other")) | length) as $run_fail_other
    | [$run_total, $run_pass, $run_fail, $run_skip, $run_skip_version, $run_fail_deps, $run_fail_render, $run_fail_extension_test, $run_fail_other] | @tsv
  ' "${current_run_file}"
)

if [[ "${run_total}" -eq 0 ]]; then
  echo "::warning::No test results found. All test jobs may have failed before uploading artefacts."
fi

# --- Generate summary ---

repo_url="https://github.com/${GITHUB_REPOSITORY}/tree/quarto-tests"
results_table=$(jq -r --arg repo_url "${repo_url}" --argjson channels "${channels_json}" '
  def note: if . != null and . != "" then " (\(.))" else "" end;
  def cell($channel):
    [.[] | select(.quarto_channel == $channel)] | first
    | if . == null then "—"
      elif .status == "skip" then "⏭️\(if .stage == "quarto-version" then .failure_reason | note else "" end)"
      elif .status == "pass" or .status == "fail" then
        "\($repo_url)/logs/\(.id)/\($channel)/\(.quarto_version)" as $log
        | if .status == "pass" then "[✅](\($log))" else "[❌](\($log))\(.stage | note)" end
      else "—" end;
  sort_by(.id) | group_by(.id) | .[]
  | . as $results
  | "| \(.[0].id) | \([$channels[] as $channel | $results | cell($channel)] | join(" | ")) |"
' "${current_run_file}")
table_header=$(jq -r --argjson channels "${channels_json}" '
  . as $results
  | {release: "Release", prerelease: "Pre-release", q2: "Quarto 2"} as $titles
  | [$channels[] as $channel
      | ([$results[] | select(.quarto_channel == $channel) | .quarto_version] | first // "n/a") as $version
      | "\($titles[$channel] // $channel) (\($version))"] as $columns
  | "| Extension | \($columns | join(" | ")) |",
    "|-----------|\($columns | map(":---:|") | add)"
' "${current_run_file}")
# The codes come from a container, so only the shape of a code gets through.
codes_list=$(jq -r '
  [ .[] | .codes | arrays | .[] | strings | select(test("\\AQ-[0-9]+-[0-9]+\\z")) ]
  | group_by(.) | .[]
  | "- `\(.[0])`: \(length)"
' "${current_run_file}")
states_list=$(jq -r -L "${SCRIPT_DIR}" '
  include "comparison";
  [ .[] | select(has("comparison")) | .comparison | checked_comparison | .state ]
  | group_by(.) | .[]
  | "- `\(.[0])`: \(length)"
' "${current_run_file}")
skipped_list=$(echo "${skipped_json}" | jq -r '.[] | "- \(.)"')

{
  echo "## Test Extensions Summary"
  echo ""
  echo "- **Extensions tested:** ${run_total}"
  echo "- **Pass:** ${run_pass}"
  echo "- **Fail:** ${run_fail} (dependencies: ${run_fail_deps}, render: ${run_fail_render}, extension test: ${run_fail_extension_test}, other: ${run_fail_other})"
  echo "- **Skipped (repository not publicly accessible):** ${run_skip}"
  echo "- **Skipped (needs a newer Quarto on every channel):** ${run_skip_version}"
  echo "- **Skipped (no renderable content found):** ${skipped_count}"
  echo ""

  if [[ -n "${results_table}" ]]; then
    echo "### Results"
    echo ""
    echo "<details><summary>Show results</summary>"
    echo ""
    echo "${table_header}"
    echo "${results_table}"
    echo ""
    echo "</details>"
    echo ""
  fi

  if [[ -n "${states_list}" ]]; then
    echo "### Comparison with Quarto 1"
    echo ""
    echo "${states_list}"
    echo ""
  fi

  if [[ -n "${codes_list}" ]]; then
    echo "### Quarto 2 codes that do not block"
    echo ""
    echo "${codes_list}"
    echo ""
  fi

  if [[ "${skipped_count}" -gt 0 ]]; then
    echo "### Skipped Extensions (${skipped_count})"
    echo ""
    echo "<details><summary>Show skipped extensions</summary>"
    echo ""
    echo "${skipped_list}"
    echo ""
    echo "</details>"
    echo ""
  fi
} >>"${GITHUB_STEP_SUMMARY}"

# --- Stage files ---

while IFS= read -r log_entry; do
  log_channel=$(echo "${log_entry}" | jq -r '.channel')
  log_version=$(echo "${log_entry}" | jq -r '.version')
  if [[ " ${channels[*]} " != *" ${log_channel} "* ]]; then
    echo "::warning::Skipping invalid log channel '${log_channel}'."
    continue
  fi
  if [[ ! "${log_version}" =~ ^[0-9A-Za-z._-]+$ ]]; then
    echo "::warning::Skipping invalid log version '${log_version}'."
    continue
  fi
  git ls-files "logs/*/*/${log_channel}/${log_version}/*" \
    | xargs -r git rm -f -- >/dev/null 2>&1 || true
done < <(jq -c '[.[] | {channel: .quarto_channel, version: .quarto_version}] | unique | .[]' "${current_run_file}")

if [[ -d downloaded-logs ]]; then
  cp -a downloaded-logs/. logs/
fi

if [[ -d logs ]]; then
  git add logs/
fi
git add "${existing_file}"

# --- Commit and push ---

# Another workflow publishes to the same branch, so a refused push takes the
# new commits and reports a failure for the retry.
push_results() {
  git push origin quarto-tests && return 0
  git pull --rebase origin quarto-tests
  return 1
}

if git diff --cached --quiet; then
  echo "No changes to commit."
else
  git commit -m "ci: update test results (${today})"
  retry 3 5 push_results
fi
