#!/usr/bin/env bash
# shellcheck shell=bash
# Extension processing functions for quarto-wizard

# Locates this module's siblings, the prefetch helper and the shared jq filter.
# main.sh exports it; the default keeps the module usable on its own, since the
# scripts do not run under `set -u` and an unset value would silently resolve
# those helpers against the filesystem root.
LIB_DIR="${LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"

# Fetch the full recursive tree for a ref, once per extension.
#
# Everything the run needs from the repository contents (template.qmd,
# example.qmd, and the extension manifests) is derived from this one response.
# Fetching it per question cost three identical round trips per extension.
#
# Arguments:
#   $1 - repo: Repository in owner/repo format
#   $2 - repo_branch: Branch or tag to query
# Returns:
#   Compact JSON array of {path, url} entries via stdout; fails when the
#   request fails, and stdout then holds no usable value
fetch_repo_tree() {
  local repo="$1"
  local repo_branch="$2"

  gh api -X GET "repos/${repo}/git/trees/${repo_branch}?recursive=1" \
    --jq '[.tree[] | {path: .path, url: .url}]'
}

# Report whether a path exists at the extension's root.
# Arguments:
#   $1 - tree: JSON array from fetch_repo_tree
#   $2 - path: Path relative to the repository root
tree_has_path() {
  local tree="$1"
  local path="$2"

  [[ $(echo "${tree}" | jq --arg p "${path}" 'map(select(.path == $p)) | length') -gt 0 ]]
}

# Extract contributes, base formats, and quarto-required from _extension.yml files
# Arguments:
#   $1 - tree: JSON array from fetch_repo_tree
#   $2 - repo: Repository in owner/repo format, for diagnostics
#   $3 - repo_branch: Branch or tag queried, for diagnostics
#   $4 - repo_subdirectory: Optional subdirectory path (with trailing /)
# Returns:
#   JSON object with contributes and formats arrays and quartoRequired string via
#   stdout; fails when a manifest cannot be fetched
extract_extension_manifest() {
  local tree="$1"
  local repo="$2"
  local repo_branch="$3"
  local repo_subdirectory="${4:-}"

  local extension_files
  extension_files=$(echo "${tree}" |
    jq -r --arg pattern "^${repo_subdirectory}_extensions/.*/_extension\\.ya?ml$" \
      '.[] | select(.path | test($pattern)) | .url')

  if [[ -z "${extension_files}" ]]; then
    echo '{"contributes": null, "formats": null, "quartoRequired": null}'
    return
  fi

  # Extract the fields with yq per file; skip unparseable manifests with a warning
  # so one malformed _extension.yml does not abort the whole run.
  local url content yaml_content parsed
  local manifests=""
  while IFS= read -r url; do
    content=$(gh api "${url}" --jq '.content') || return 1
    yaml_content=$(base64 --decode <<< "${content}")
    if ! parsed=$(printf '%s' "${yaml_content}" | yq -o json '{
      "contributes": (.contributes | keys // []),
      "formats": ((.contributes.formats // .contributes.format | select(tag == "!!map") | keys) // []),
      "quartoRequired": (."quarto-required" // null)
    }' 2>/dev/null); then
      echo "::warning title=Invalid Extension Manifest::${repo}@${repo_branch} ${url}" >&2
      continue
    fi
    manifests+="${parsed}"$'\n'
  done <<< "${extension_files}"

  jq -s '{
    contributes: ([.[].contributes // empty] | add // [] | map(select(. != null)) | map(if type=="string" then sub("s$"; "") else . end) | unique),
    formats: ([.[].formats // empty] | add // [] | map(select(type == "string")) | map(sub("\\+.*$"; "")) | map(select(. != "common")) | unique),
    quartoRequired: (map(.quartoRequired) | map(select(. != null)) | if length > 0 then first else null end)
  }' <<< "${manifests}"
}

# Keep the entries that match an optional filter.
#
# A forced run of every entry outlasts the one-hour App token, so it is split
# into batches, for example "^[a-l]" and then "^[m-z]".
# Arguments:
#   $1 - CSV entries, one per line
#   $2 - Extended regular expression, matched without regard to case; empty keeps all
# Returns:
#   The kept entries via stdout; fails when a filter is invalid or matches nothing
select_entries() {
  local csv_entries="$1"
  local filter="$2"

  if [[ -z "${filter}" ]]; then
    printf '%s\n' "${csv_entries}"
    return
  fi

  local status=0
  grep -Ei -- "${filter}" <<< "${csv_entries}" || status=$?
  if [[ "${status}" -eq 1 ]]; then
    echo "::error title=No Matching Entries::The filter \"${filter}\" matches no entry." >&2
  elif [[ "${status}" -gt 1 ]]; then
    echo "::error title=Invalid Entries Filter::\"${filter}\" is not a valid extended regular expression." >&2
  fi
  return "${status}"
}

# Fetch every repository's metadata up front, batched into few GraphQL queries.
#
# The main loop is serial because it mutates git state, but the metadata each
# iteration opens with is read-only and independent, and dominates a nightly run
# where most extensions turn out to be unchanged.
#
# Entries sharing a repository (an extension living in a subdirectory) collapse
# to one query alias, and the phase prints per batch rather than only at the
# end: wrapped in a log group it looked like a stalled run for its whole
# duration.
#
# Arguments:
#   $1 - CSV entries, one per line
#   $2 - Cache directory
prefetch_repo_info() {
  local csv_entries="$1"
  local cache_dir="$2"

  echo "Prefetching repository metadata"
  mkdir -p "${cache_dir}"

  echo "${csv_entries}" |
    grep -v '^[[:space:]]*$' |
    cut -d'/' -f1,2 |
    sort -fu |
    bash "${LIB_DIR}/prefetch-repo-info.sh" "${cache_dir}"
}

# Read a prefetched record, fetching the repository again on its own when the
# prefetch missed it (a transient API failure, or an entry added since) or wrote
# something unparseable. The cache is an optimisation, so a bad entry costs one
# extra request rather than aborting the run at the first jq that reads it. The
# retry goes through the same query, because `gh repo view` cannot list the
# tags that the latest tag is picked from. A repository that GitHub cannot find
# is not fetched again.
# Arguments:
#   $1 - repo: Repository in owner/repo format
#   $2 - Cache directory
# Returns:
#   The record as compact JSON via stdout. Without a record, 2 when GitHub
#   cannot find the repository, and 1 for every other failure.
read_repo_info() {
  local repo="$1"
  local cache_dir="$2"
  local base="${cache_dir}/${repo//\//__}"
  local cached="${base}.json"

  if [[ -s "${cached}" ]] && jq -c . "${cached}" 2>/dev/null; then
    return
  fi
  if [[ ! -e "${base}.missing" ]]; then
    printf '%s\n' "${repo}" | bash "${LIB_DIR}/prefetch-repo-info.sh" "${cache_dir}" >/dev/null
    if [[ -s "${cached}" ]] && jq -c . "${cached}" 2>/dev/null; then
      return
    fi
  fi

  if [[ -e "${base}.missing" ]]; then
    return 2
  fi
  return 1
}

# Report whether a stored record still matches the repository, so that the
# extension can be skipped.
#
# updatedAt alone misses new tags: a push changes pushedAt but not always
# updatedAt. The latest tag and its release URL are compared too, because a
# release can be created or flagged as a prerelease on a tag that already
# exists, with no push. A record stored without the archived state counts as
# not archived.
# Arguments:
#   $1 - record_file: Stored extension.json
#   $2 - key: Lower-cased entry the record is stored under
#   $3 - repo_info: Current repository record as JSON
record_is_current() {
  local record_file="$1"
  local key="$2"
  local repo_info="$3"
  local fields='[.author, .updatedAt, .pushedAt, .latestRelease, .latestReleaseUrl, (.isArchived // false)]'

  local stored current
  stored=$(jq -c --arg key "${key}" ".[\$key] // {} | ${fields}" "${record_file}" 2>/dev/null) || return 1
  current=$(echo "${repo_info}" | jq -c "${fields}")
  [[ "${stored}" == "${current}" ]]
}

# Print the card URL of a stored record, or nothing without one.
# Arguments:
#   $1 - record_file: Stored extension.json
#   $2 - key: Lower-cased entry the record is stored under
stored_card_url() {
  jq -r --arg key "$2" '.[$key].openGraphImageUrl // empty' "$1" 2>/dev/null || true
}

# Leave an entry as it is stored, and count it as failed.
#
# The stored directory is marked as valid, so that the cleanup keeps it.
# Modifies global arrays: failed_extensions, valid_dirs
# Arguments:
#   $1 - Entry
#   $2 - Directory that holds the stored record
keep_stored_entry() {
  failed_extensions+=("$1")
  valid_dirs+=("$2")
  echo "::endgroup::"
}

# Leave an entry as it is stored after a failed request, and report it.
#
# A record built from an error response would replace good data. If the
# repository changed, the stored dates still differ, so the next run tries again.
# Modifies global arrays: failed_extensions, valid_dirs
# Arguments:
#   $1 - Entry
#   $2 - What could not be fetched
#   $3 - Directory that holds the stored record
skip_failed_entry() {
  local entry="$1"
  local what="$2"
  local stored_dir="$3"

  echo "::warning title=Extension Not Refreshed::${entry}: could not fetch the ${what}, keeping the stored record" >&2
  keep_stored_entry "${entry}" "${stored_dir}"
}

# Leave an entry as it is stored when GitHub cannot find its repository.
#
# The entry is not removed: a private repository gives the same answer as a
# deleted one, so a person must decide.
# Modifies global arrays: failed_extensions, valid_dirs
# Arguments:
#   $1 - Entry
#   $2 - Directory that holds the stored record
skip_missing_entry() {
  local entry="$1"
  local stored_dir="$2"

  echo "::warning title=Repository Not Found::${entry}: GitHub cannot find this repository, check its line in ${CSV_FILE}" >&2
  keep_stored_entry "${entry}" "${stored_dir}"
}

# Count the record of an entry as published.
#
# A rename counts only here, when the record under the new name is stored.
# Modifies global arrays: valid_dirs, renamed_extensions
# Arguments:
#   $1 - Directory that holds the record
#   $2 - Rename as "old -> new", or empty
accept_entry() {
  valid_dirs+=("$1")
  if [[ -n "$2" ]]; then
    renamed_extensions+=("$2")
  fi
  echo "::endgroup::"
}

# Main function to process extensions from CSV
# Uses global variables: CSV_ENTRIES, CSV_FILE, EXTENSIONS_DIR, COMMIT, DEBUG_MODE, BRANCH, FORCE_UPDATE
# Modifies global arrays: updated_extensions, skipped_extensions, failed_extensions, renamed_extensions, valid_dirs
# Modifies global variables: readable_count
process_extensions() {
  local CSV_ENTRIES="$1"
  local cache_dir
  cache_dir="$(mktemp -d)"
  # shellcheck disable=SC2064 # expand cache_dir now, while it is still in scope
  trap "rm -rf '${cache_dir}'" RETURN
  prefetch_repo_info "${CSV_ENTRIES}" "${cache_dir}"

  while IFS=, read -r entry; do
    if [[ -z "${entry//[[:space:]]/}" ]]; then
      continue
    fi

    echo "::group::Processing entry: ${entry}"
    local repo stored_dir
    repo=$(echo "${entry}" | cut -d'/' -f1,2)
    stored_dir="${EXTENSIONS_DIR}/${repo,,}"

    local repo_info read_status=0
    repo_info=$(read_repo_info "${repo}" "${cache_dir}") || read_status=$?
    if [[ "${read_status}" -ne 0 ]]; then
      if [[ "${read_status}" -eq 2 ]]; then
        skip_missing_entry "${entry}" "${stored_dir}"
      else
        skip_failed_entry "${entry}" "repository metadata" "${stored_dir}"
      fi
      continue
    fi
    readable_count=$((readable_count + 1))

    local nameWithOwner rename=""
    nameWithOwner=$(echo "${repo_info}" | jq -r ".nameWithOwner")

    if [[ "${repo,,}" != "${nameWithOwner}" ]]; then
      # Build the new entry, preserving subdirectory if present
      local subdirectory_suffix
      subdirectory_suffix=$(echo "${entry}" | cut -d'/' -f3-)
      local new_entry="${nameWithOwner}"
      if [[ -n "${subdirectory_suffix}" ]]; then
        new_entry="${nameWithOwner}/${subdirectory_suffix}"
      fi

      echo "::warning title=Renamed Repository::\"${entry}\" -> \"${new_entry}\""

      rename="${entry} -> ${new_entry}"

      # The line with the new name is processed as its own entry.
      if grep -qixF -- "${new_entry}" "data/${CSV_FILE}"; then
        renamed_extensions+=("${rename}")
        echo "Skipping ${entry}: ${new_entry} is already listed"
        echo "::endgroup::"
        continue
      fi
      entry="${new_entry}"
    fi

    # Until the new record of a rename is stored, the record under the old name
    # is the one to keep.
    local extension_dir="${EXTENSIONS_DIR}/${nameWithOwner}"
    local extension_json_file="${extension_dir}/extension.json"
    local extension_card_file="${extension_dir}/extension.webp"

    # An earlier run can store the new record and then fail to update the CSV.
    if [[ -f "${extension_json_file}" ]]; then
      stored_dir="${extension_dir}"
    fi

    # The URL holds a hash that changes with the card. The image host limits the
    # request rate, so one needless download can cost minutes of waiting. The hash
    # also depends on who asks: compare only URLs that the workflow token fetched.
    local card_url previous_card_url card_current=false
    card_url=$(echo "${repo_info}" | jq -r '.openGraphImageUrl')
    previous_card_url=$(stored_card_url "${extension_json_file}" "${entry,,}")
    if [[ -f "${extension_card_file}" && "${previous_card_url}" == "${card_url}" ]]; then
      card_current=true
    fi

    if [[ -f "${extension_json_file}" ]]; then
      if [[ "${FORCE_UPDATE}" != "true" ]]; then
        if [[ "${card_current}" == true ]] && record_is_current "${extension_json_file}" "${entry,,}" "${repo_info}"; then
          echo "Skipping ${entry}: author, updatedAt, pushedAt and latest release match the existing record"
          skipped_extensions+=("${entry}")
          accept_entry "${extension_dir}" "${rename}"
          continue
        elif [[ "${card_current}" == false ]]; then
          echo "Processing ${entry}: social card missing or changed"
        fi
      else
        echo "Force update enabled: processing ${entry} regardless of timestamps."
      fi
    else
      echo "Processing ${entry}: JSON file does not exist, will create new record"
    fi

    local repo_subdirectory
    repo_subdirectory=$(echo "${entry}" | cut -d'/' -f3-)
    if [[ -n "${repo_subdirectory}" ]]; then
      repo_subdirectory="${repo_subdirectory}/"
    fi

    local default_branch repo_tag repo_branch
    default_branch=$(echo "${repo_info}" | jq -r '.defaultBranchRef')
    repo_tag=$(echo "${repo_info}" | jq -r ".latestRelease")
    if [[ "${repo_tag}" != "none" ]]; then
      repo_branch="${repo_tag}"
    else
      repo_branch="${default_branch}"
    fi

    local repo_tree
    if ! repo_tree=$(fetch_repo_tree "${repo}" "${repo_branch}"); then
      skip_failed_entry "${entry}" "file tree" "${stored_dir}"
      continue
    fi

    # Presence of template.qmd and example.qmd at the extension root. The tree
    # already answers this, so no blob needs to be downloaded to find out.
    if tree_has_path "${repo_tree}" "${repo_subdirectory}template.qmd"; then
      repo_info=$(echo "${repo_info}" | jq '. + {template: true} | .repositoryTopics += ["template"]')
    else
      repo_info=$(echo "${repo_info}" | jq '. + {template: false}')
    fi

    if tree_has_path "${repo_tree}" "${repo_subdirectory}example.qmd"; then
      repo_info=$(echo "${repo_info}" | jq '. + {example: true} | .repositoryTopics += ["example"]')
    else
      repo_info=$(echo "${repo_info}" | jq '. + {example: false}')
    fi

    # Fetch latest commit
    local latest_commit
    if ! latest_commit=$(gh api "repos/${repo}/commits/${default_branch}" --jq '.sha'); then
      skip_failed_entry "${entry}" "latest commit" "${stored_dir}"
      continue
    fi
    repo_info=$(echo "${repo_info}" | jq --arg latestCommit "${latest_commit}" '. + {latestCommit: $latestCommit}')

    # Extract contributes, formats, and quarto-required in single pass
    local manifest_data repo_quarto_required
    if ! manifest_data=$(extract_extension_manifest "${repo_tree}" "${repo}" "${repo_branch}" "${repo_subdirectory}"); then
      skip_failed_entry "${entry}" "extension manifest" "${stored_dir}"
      continue
    fi
    repo_quarto_required=$(echo "${manifest_data}" | jq -r '.quartoRequired')

    repo_info=$(echo "${repo_info}" | jq --argjson manifest "${manifest_data}" \
      '. + {contributes: $manifest.contributes, formats: $manifest.formats}')

    if [[ -n "${repo_quarto_required}" && "${repo_quarto_required}" != "null" ]]; then
      repo_info=$(echo "${repo_info}" | jq --arg quartoRequired "${repo_quarto_required}" '. + {quartoRequired: $quartoRequired}')
    else
      repo_info=$(echo "${repo_info}" | jq '. + {quartoRequired: null}')
    fi

    mkdir -p "${extension_dir}"

    # Download and store the social card. The website derives every display
    # field from extension.json, so this is the only per-extension artefact
    # beyond the record itself.
    if [[ "${card_current}" == false ]] && ! extension_image_file "${card_url}" "${extension_card_file}"; then
      if [[ -n "${previous_card_url}" ]]; then
        repo_info=$(echo "${repo_info}" | jq --arg url "${previous_card_url}" '. + {openGraphImageUrl: $url}')
      fi
    fi

    echo "${repo_info}" | jq --arg entry "${entry,,}" '{($entry): .}' >"${extension_json_file}"

    git_stage_and_commit "${extension_json_file}" "${extension_card_file}"
    updated_extensions+=("${entry}")
    accept_entry "${extension_dir}" "${rename}"
  done < <(echo "$CSV_ENTRIES" | sort -f)
}
