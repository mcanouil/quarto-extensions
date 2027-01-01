#!/usr/bin/env bash
set -euo pipefail

# Build the test matrix for the test-extensions workflow.
# Inputs (env): DEBUG, FAILING_ONLY, UNTESTED_ONLY, BATCH_SIZE, GH_TOKEN (for gh api calls)
# Inputs (env, untested-only): MAX_UNTESTED (extensions per run, default 25),
#               UNTESTED_WINDOW_DAYS (how recently the extension was listed,
#               default 7, 0 for no window), GITHUB_REPOSITORY
# Inputs (env, debug only): REPO_OWNER (filters to same-owner extensions)
# Inputs (env, optional): CHANNELS (release, prerelease or q2, separated by
#               spaces, default "release prerelease"), RESULTS_FILE (default
#               test-results.json), QUARTO_1_RESULTS_FILE (Quarto 1 results
#               for the q2 verdict, default test-results.json)
# Inputs (files, failing-only and untested-only): RESULTS_FILE, written and
#               checked by fetch-results.sh
# Inputs (files, failing-only with q2): QUARTO_1_RESULTS_FILE, written and
#               checked by fetch-results.sh
# Outputs (to GITHUB_OUTPUT): matrix, skipped, render_count

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/retry.sh
source "${SCRIPT_DIR}/retry.sh"
# shellcheck source=SCRIPTDIR/classify-extension.sh
source "${SCRIPT_DIR}/classify-extension.sh"

if [[ ! "${DEBUG}" =~ ^(true|false)$ ]]; then
  echo "::error::Invalid debug value: '${DEBUG}'. Expected 'true' or 'false'."
  exit 1
fi

FAILING_ONLY="${FAILING_ONLY:-false}"
if [[ ! "${FAILING_ONLY}" =~ ^(true|false)$ ]]; then
  echo "::error::Invalid failing_only value: '${FAILING_ONLY}'. Expected 'true' or 'false'."
  exit 1
fi

UNTESTED_ONLY="${UNTESTED_ONLY:-false}"
if [[ ! "${UNTESTED_ONLY}" =~ ^(true|false)$ ]]; then
  echo "::error::Invalid untested_only value: '${UNTESTED_ONLY}'. Expected 'true' or 'false'."
  exit 1
fi

if [[ ! "${BATCH_SIZE}" =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::Invalid batch_size value: '${BATCH_SIZE}'. Expected a positive integer."
  exit 1
fi

MAX_UNTESTED="${MAX_UNTESTED:-25}"
if [[ ! "${MAX_UNTESTED}" =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::Invalid max_untested value: '${MAX_UNTESTED}'. Expected a positive integer."
  exit 1
fi

UNTESTED_WINDOW_DAYS="${UNTESTED_WINDOW_DAYS:-7}"
if [[ ! "${UNTESTED_WINDOW_DAYS}" =~ ^[0-9]+$ ]]; then
  echo "::error::Invalid untested_window_days value: '${UNTESTED_WINDOW_DAYS}'. Expected a non-negative integer."
  exit 1
fi

if [[ "${UNTESTED_ONLY}" == "true" ]] && [[ "${UNTESTED_WINDOW_DAYS}" -gt 0 ]] && [[ -z "${GITHUB_REPOSITORY:-}" ]]; then
  echo "::error::GITHUB_REPOSITORY is not set. It names the repository whose extension list holds the recent additions."
  exit 1
fi

RESULTS_FILE="${RESULTS_FILE:-test-results.json}"
QUARTO_1_RESULTS_FILE="${QUARTO_1_RESULTS_FILE:-test-results.json}"

read -r -a channels <<<"${CHANNELS:-release prerelease}"
if [[ "${#channels[@]}" -eq 0 ]]; then
  echo "::error::CHANNELS holds no channel. Expected 'release', 'prerelease' or 'q2'."
  exit 1
fi
for channel in "${channels[@]}"; do
  if [[ ! "${channel}" =~ ^(release|prerelease|q2)$ ]]; then
    echo "::error::Invalid channel: '${channel}'. Expected 'release', 'prerelease' or 'q2'."
    exit 1
  fi
done
channels_json=$(jq -nc '$ARGS.positional' --args "${channels[@]}")

# Entries added to the extension list in the last window, one per line. An
# extension that cannot be rendered never gets a stored result, so without this
# window it would be selected by every run for ever.
recent_csv_entries() {
  local repo="$1" days="$2" csv="extensions/quarto-extensions.csv"
  local since shas commit_file
  since=$(jq -rn --argjson t "$(($(date -u +%s) - days * 86400))" '$t | todate')
  if ! shas=$(retry 3 2 gh api \
    "repos/${repo}/commits?path=${csv}&since=${since}&per_page=100" --jq '.[].sha' 2>/dev/null); then
    return 1
  fi
  [[ -z "${shas}" ]] && return 0
  commit_file=$(mktemp)
  while read -r sha; do
    if ! retry 3 2 gh api "repos/${repo}/commits/${sha}" >"${commit_file}" 2>/dev/null; then
      rm -f "${commit_file}"
      return 1
    fi
    jq -r --arg f "${csv}" '.files[]? | select(.filename == $f) | .patch // ""' "${commit_file}"
  done <<<"${shas}" | grep '^+[^+]' | sed 's/^+//' | tr -d '\r' | sort -u
  rm -f "${commit_file}"
}

extensions_json=$(cat quarto-extensions.json)
if [[ "${UNTESTED_ONLY}" == "true" ]]; then
  # Filtering here, before the repository trees are fetched, keeps the tree
  # requests to the extensions that need a first result.
  # --slurpfile keeps the stored results off the jq command line, hence $tr[0].
  extensions_json=$(jq -c --slurpfile tr "${RESULTS_FILE}" '
    with_entries(.key as $id | select($tr[0] | has($id) | not))
  ' <<<"${extensions_json}")
  untested_total=$(jq 'length' <<<"${extensions_json}")
  echo "Untested-only mode: ${untested_total} extension(s) with no stored result."

  if [[ "${UNTESTED_WINDOW_DAYS}" -gt 0 ]] && [[ "${untested_total}" -gt 0 ]]; then
    recent_file=$(mktemp)
    if recent_csv_entries "${GITHUB_REPOSITORY}" "${UNTESTED_WINDOW_DAYS}" >"${recent_file}"; then
      extensions_json=$(jq -c --rawfile recent "${recent_file}" '
        ($recent | split("\n") | map(select(length > 0))) as $added
        | with_entries(.key as $id | select($added | index($id)))
      ' <<<"${extensions_json}")
      echo "Listed in the last ${UNTESTED_WINDOW_DAYS} day(s): $(jq 'length' <<<"${extensions_json}") of ${untested_total}."
    else
      echo "::warning::Could not read the recent additions to the extension list. Selecting nothing; the next run tries again."
      extensions_json='{}'
    fi
    rm -f "${recent_file}"
    untested_total=$(jq 'length' <<<"${extensions_json}")
  fi

  # A reset results file makes every extension untested. The cap keeps that
  # from launching a full run on a path that reuses the images as they stand; the
  # rest are taken by the following runs.
  if [[ "${untested_total}" -gt "${MAX_UNTESTED}" ]]; then
    echo "::warning::Testing ${MAX_UNTESTED} of ${untested_total} untested extensions. The rest are deferred to the next run."
    extensions_json=$(jq -c --argjson n "${MAX_UNTESTED}" '
      to_entries | sort_by(.key) | .[0:$n] | from_entries
    ' <<<"${extensions_json}")
  fi
fi

if [[ "${DEBUG}" == "true" ]]; then
  if [[ -z "${REPO_OWNER:-}" ]]; then
    echo "::error::REPO_OWNER is not set."
    exit 1
  fi
  owner_prefix="${REPO_OWNER}/"
  echo "Debug mode: filtering extensions to owner '${REPO_OWNER}'."
  extensions_json=$(echo "${extensions_json}" | jq -c --arg pfx "${owner_prefix}" '
    with_entries(select(.key | startswith($pfx)))
  ')
fi
entries_phase_a=$(echo "${extensions_json}" | jq -c '
  to_entries
  | map(
      if .value.template == true then {id: .key, type: "template"}
      elif .value.example == true then {id: .key, type: "example"}
      else empty
      end
    )
')
# A template or example is never classified, so give it the mode explicitly.
entries_phase_a=$(echo "${entries_phase_a}" | stamp_default_test_mode)

phase_b_entries_file=$(mktemp)
skipped_file=$(mktemp)
trees_dir=$(mktemp -d)
trap 'rm -rf "${trees_dir}"; rm -f "${phase_b_entries_file}" "${skipped_file}"' EXIT
: >"${phase_b_entries_file}"
: >"${skipped_file}"

phase_b_candidates=$(echo "${extensions_json}" | jq -c '
  to_entries
  | map(select(.value.example == false and .value.template == false) | {id: .key, default_branch: .value.defaultBranchRef})
')
if [[ "${DEBUG}" == "true" ]]; then
  phase_b_candidates=$(echo "${phase_b_candidates}" | jq -c '.[0:50]')
fi

# Phase B: fetch repository trees in parallel batches

candidate_count=$(echo "${phase_b_candidates}" | jq 'length')

fetch_tree() {
  local idx="$1" id="$2" default_branch="$3" output_dir="$4"
  local owner repo
  owner=$(echo "${id}" | cut -d'/' -f1)
  repo=$(echo "${id}" | cut -d'/' -f2)

  if [[ ! "${owner}" =~ ^[A-Za-z0-9_.-]+$ ]] || [[ ! "${repo}" =~ ^[A-Za-z0-9_.-]+$ ]] \
    || [[ ! "${default_branch}" =~ ^[A-Za-z0-9_./-]+$ ]]; then
    touch "${output_dir}/${idx}.failed"
    return
  fi

  if full_tree=$(retry 3 2 gh api "repos/${owner}/${repo}/git/trees/${default_branch}?recursive=1" \
    --jq '.tree[]? | .path' 2>/dev/null); then
    if [[ -n "${full_tree}" ]]; then
      printf '%s\n' "${full_tree}" >"${output_dir}/${idx}.tree"
    else
      touch "${output_dir}/${idx}.empty"
    fi
  else
    touch "${output_dir}/${idx}.failed"
  fi
}
while IFS=$'\x1f' read -r idx id branch; do
  fetch_tree "${idx}" "${id}" "${branch}" "${trees_dir}" &
  # Limit to 20 concurrent jobs
  if (($(jobs -r | wc -l) >= 20)); then
    wait -n
  fi
done < <(echo "${phase_b_candidates}" | jq -r -L "${SCRIPT_DIR}" 'include "row"; to_entries[] | [.key, .value.id, .value.default_branch] | row')
wait

mapfile -t candidate_ids < <(echo "${phase_b_candidates}" | jq -r '.[].id')

for ((idx = 0; idx < candidate_count; idx++)); do
  id="${candidate_ids[idx]}"

  if [[ -f "${trees_dir}/${idx}.failed" ]] || [[ -f "${trees_dir}/${idx}.empty" ]]; then
    if [[ -f "${trees_dir}/${idx}.failed" ]]; then
      echo "::warning::Failed to fetch repository tree for ${id}. Marking as skipped."
    fi
    jq -cn --arg id "${id}" '$id' >>"${skipped_file}"
    continue
  fi

  if [[ ! -f "${trees_dir}/${idx}.tree" ]]; then
    jq -cn --arg id "${id}" '$id' >>"${skipped_file}"
    continue
  fi

  tree=$(cat "${trees_dir}/${idx}.tree")
  if entry_json=$(printf '%s\n' "${tree}" | classify_extension_tree ""); then
    # Reuse the tree already read above rather than fetching it again.
    mode=$(printf '%s\n' "${tree}" | detect_test_mode)
    entry_json=$(printf '%s' "${entry_json}" | jq -c --arg m "${mode}" '. + {test_mode: $m}')
    jq -cn --arg id "${id}" --argjson e "${entry_json}" '{id: $id} + $e' >>"${phase_b_entries_file}"
    continue
  fi

  jq -cn --arg id "${id}" '$id' >>"${skipped_file}"
done

phase_b_entries='[]'
if [[ -s "${phase_b_entries_file}" ]]; then
  phase_b_entries=$(jq -sc '.' "${phase_b_entries_file}")
fi
skipped='[]'
if [[ -s "${skipped_file}" ]]; then
  skipped=$(jq -sc '.' "${skipped_file}")
  # The publication job reports this list too, but it does not run when nothing
  # is rendered, which is the usual outcome of an untested-only run.
  echo "Skipped (no renderable content found): $(jq -r 'join(", ")' <<<"${skipped}")"
fi
entries=$(jq -nc --argjson a "${entries_phase_a}" --argjson b "${phase_b_entries}" '$a + $b')

image_meta_map=$(jq -nc '{}')
for channel in "${channels[@]}"; do
  # Quarto 2 has no image. Its batches add the binary to the release image.
  image_tag="ghcr.io/mcanouil/quarto-extensions:${channel/#q2/release}"

  # Read the digest from the registry manifest. The render jobs pull the image
  # themselves, so downloading it here to inspect it would move gigabytes for
  # a string.
  inspect_error_file=$(mktemp)
  image_digest=$(retry 3 5 docker buildx imagetools inspect "${image_tag}" \
    --format '{{.Manifest.Digest}}' 2>"${inspect_error_file}" || true)
  if [[ -z "${image_digest}" ]]; then
    echo "::error::Failed to resolve digest for image '${image_tag}', which usually means the tag is gone or the image has never been built: $(tr '\n' ' ' <"${inspect_error_file}")"
    rm -f "${inspect_error_file}"
    exit 1
  fi
  rm -f "${inspect_error_file}"
  image_ref="${image_tag%:*}@${image_digest}"
  if [[ ! "${image_ref}" =~ @sha256:[0-9a-f]{64}$ ]]; then
    echo "::error::Resolved image reference '${image_ref}' is not a valid digest-pinned reference."
    exit 1
  fi
  image_meta_map=$(echo "${image_meta_map}" | jq \
    --arg ch "${channel}" \
    --arg ref "${image_ref}" \
    '. + {($ch): {image_ref: $ref}}')
done

if ! echo "${image_meta_map}" | jq -e --argjson channels "${channels_json}" '
  . as $meta | $channels | all($meta[.].image_ref | type == "string")
' >/dev/null 2>&1; then
  echo "::error::Image metadata is incomplete."
  exit 1
fi

# In debug mode, take up to 5 per type for a representative sample
if [[ "${DEBUG}" == "true" ]]; then
  entries=$(echo "${entries}" | jq '
    [sort_by(.type) | group_by(.type)[] | .[0:5]] | flatten
  ')
fi

total=$(echo "${entries}" | jq 'length')
echo "Total extensions to test: ${total}"

# Map entries to channels. Default: every extension in each channel.
# Failing-only: per channel, keep extensions whose latest tested version failed,
# or that have no stored result for that channel (never tested). For Quarto 2,
# keep every extension that the site does not show as compatible.
# Quarto 2 only renders. The other test modes need features of Quarto 1.
entries_by_channel=$(jq -c --argjson channels "${channels_json}" '
  . as $entries
  | $channels
  | map({(.): (if . == "q2" then ($entries | map(.test_mode = "render-only")) else $entries end)})
  | add
' <<<"${entries}")
# Untested-only leaves nothing for failing-only to select: every survivor has no
# stored result, so the per-channel filter would keep them all and the log line
# would claim a selection that did not happen.
if [[ "${FAILING_ONLY}" == "true" ]] && [[ "${UNTESTED_ONLY}" != "true" ]]; then
  by_channel_file=$(mktemp)
  printf '%s' "${entries_by_channel}" >"${by_channel_file}"
  # Pass large JSON via files (--slurpfile) rather than --argjson so the entry
  # list and test history do not overflow ARG_MAX on the jq command line.
  # --slurpfile wraps each file's content in an array, hence $e[0] and $tr[0].
  # Only the Quarto 2 verdict reads the Quarto 1 results.
  quarto_1_file=/dev/null
  if [[ " ${channels[*]} " == *" q2 "* ]]; then
    quarto_1_file="${QUARTO_1_RESULTS_FILE}"
  fi
  entries_by_channel=$(jq -nc -L "${SCRIPT_DIR}" --slurpfile e "${by_channel_file}" --slurpfile tr "${RESULTS_FILE}" \
    --slurpfile x quarto-extensions.json --slurpfile q1 "${quarto_1_file}" '
    include "q2-verdict";
    def core(v): (v // "" | split("+")[0] | split("-")[0]
      | split(".") | map((tonumber? // 0)) | . + [0, 0, 0, 0] | .[0:4]);
    def suffix(v): (v // "" | split("+")[0] | split("-")[1:] | join("-"));
    # newer(a; b): version a ranks ahead of b (mirror of compareVersionsDesc < 0).
    def newer(a; b):
      (core(a) as $ca | core(b) as $cb
       | if $ca != $cb then $ca > $cb
         else (suffix(a) as $sa | suffix(b) as $sb
               | if $sa == $sb then false
                 elif $sa == "" then true
                 elif $sb == "" then false
                 else $sa > $sb end) end);
    def selected($results; $id; $ch):
      (($results[$id].results // []) | map(select(.quarto_channel == $ch))) as $cr
      | if ($cr | length) == 0 then true
        else (reduce $cr[] as $r (null;
                if . == null or newer($r.quarto_version; .quarto_version)
                then $r else . end) | .status == "fail")
        end;
    def not_compatible($results; $id):
      (($results[$id].results // []) | map(select(.quarto_channel == "q2")) | latest) as $q2
      | $q2 == null
        or ($q2 | q2_verdict($x[0][$id].contributes // []; $q1[0][$id].results // []) | .[0]) != "compatible";
    $tr[0] as $results
    | $e[0]
    | with_entries(.key as $ch | .value |= map(select(
        if $ch == "q2" then not_compatible($results; .id) else selected($results; .id; $ch) end)))
  ')
  rm -f "${by_channel_file}"
  echo "Failing-only selection: $(jq -r 'to_entries | map("\(.key)=\(.value | length)") | join(", ")' <<<"${entries_by_channel}")"
fi
count=$(jq 'map(length) | add' <<<"${entries_by_channel}")

# Renders to run across the channels. The workflow skips the render and
# publication jobs when this is zero.
echo "Renders to run: ${count}"

matrix=$(echo "${entries_by_channel}" | jq -c --argjson n "${BATCH_SIZE}" --argjson meta "${image_meta_map}" \
  --argjson channels "${channels_json}" '
  def pad3: tostring | if length < 3 then ("000" + .)[-3:] else . end;
  . as $byc
  | {
      include: (
        $channels
        | map(
            . as $ch
            | ($byc[$ch] // []) as $list
            | $meta[$ch].image_ref as $img
            | if ($list | length) == 0 then
                [{batch_index: (0 | pad3), quarto_channel: $ch, image_ref: $img, extensions: []}]
              else
                [range(0; ($list | length); $n)]
                | to_entries
                | map(
                    .value as $s
                    | .key as $bi
                    | {batch_index: ($bi | pad3), quarto_channel: $ch, image_ref: $img, extensions: $list[$s:($s + $n)]}
                  )
              end
          )
        | add
      )
    }
')

job_count=$(echo "${matrix}" | jq '.include | length')
echo "Matrix jobs: ${job_count}"

{
  echo "matrix=${matrix}"
  echo "skipped=${skipped}"
  echo "render_count=${count}"
} >>"${GITHUB_OUTPUT}"
