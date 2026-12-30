#!/usr/bin/env bash
# shellcheck shell=bash
# Git operations for quarto-wizard

# Stage files and commit them locally.
#
# Deliberately does not push: the caller pushes once at the end of the run via
# git_push_branch. Pushing here ran once per extension, which is how the branch
# accumulated thousands of commits and hundreds of megabytes of history.
#
# Uses global variables: COMMIT
# Arguments:
#   $@ - Files to stage and commit
git_stage_and_commit() {
  local files=("$@")

  for file in "${files[@]}"; do
    if [[ -f "${file}" ]]; then
      git add "${file}" || echo "Could not stage ${file}, skipping"
    fi
  done

  # Only commit real changes; an unchanged extension must not leave a commit
  # behind just because it was re-examined.
  if git diff --cached --quiet; then
    return
  fi

  git commit -m "${COMMIT}"
}

# Push every commit made during the run.
# Uses global variables: DEBUG_MODE, BRANCH
git_push_branch() {
  if [[ "${DEBUG_MODE}" == "true" ]]; then
    echo "Debug mode is enabled, skipping push"
    return
  fi

  if git diff --quiet "origin/${BRANCH}" HEAD 2>/dev/null; then
    echo "::notice title=No Changes::${BRANCH} is already up to date."
    return
  fi

  git push origin "${BRANCH}"
}

# Remove the directories of stale entries, and each tracked file that is not a
# record or a card.
# Arguments:
#   $1 - Extensions directory path
#   $@ - Valid directory paths to keep
github_cleanup_extensions_dir() {
  echo "::group::Cleaning up extensions directory"
  local extensions_dir="${1}"
  shift
  local valid_dirs=("$@")

  # Remove outdated extension directories
  find "${extensions_dir}" -mindepth 2 -maxdepth 2 -type d | while read -r dir; do
    local keep=false
    for valid in "${valid_dirs[@]}"; do
      if [[ "${dir}" == "${valid}" ]]; then
        keep=true
        break
      fi
    done
    if [[ "${keep}" == false ]]; then
      echo "::notice title=Cleanup::Removing ${dir}"
      git rm -rf --ignore-unmatch "${dir}"
      rm -rf "${dir}"
    fi
  done

  # Only the record and the card are read from the data branch.
  local unused=() file
  while IFS= read -r -d '' file; do
    case "${file##*/}" in
      extension.json | extension.webp) ;;
      *) unused+=("${file}") ;;
    esac
  done < <(git ls-files -z -- "${extensions_dir}")
  if [[ ${#unused[@]} -gt 0 ]]; then
    echo "::notice title=Cleanup::Removing unused files: ${#unused[@]}"
    git rm -qf -- "${unused[@]}"
  fi

  # Remove empty owner directories
  find "${extensions_dir}" -mindepth 1 -maxdepth 1 -type d | while read -r owner_dir; do
    if [[ -z $(find "${owner_dir}" -mindepth 1 -type d) ]]; then
      echo "::notice title=Cleanup::Removing empty owner directory ${owner_dir}"
      git rm -rf --ignore-unmatch "${owner_dir}"
      rm -rf "${owner_dir}"
    fi
  done

  if ! git diff --cached --quiet; then
    git commit -m "ci: cleanup outdated extensions directories"
  fi
  echo "::endgroup::"
}

# Replace the old names in a list of entries.
#
# An old name matches a whole line, exactly. When the new name is already
# listed, ignoring case, the old line is removed. The other lines do not change.
# Arguments:
#   $@ - Renames, each as "old -> new"
# Input:
#   Entries on stdin, one per line
# Output:
#   The entries with their new names via stdout
apply_csv_renames() {
  # The names go through the environment, because awk -v interprets backslashes.
  RENAMES="$(printf '%s\n' "$@")" awk '
    BEGIN {
      count = split(ENVIRON["RENAMES"], renames, "\n")
      for (i = 1; i <= count; i++) {
        at = index(renames[i], " -> ")
        if (at > 0) new_names[substr(renames[i], 1, at - 1)] = substr(renames[i], at + 4)
      }
    }
    {
      lines[NR] = $0
      if (!($0 in new_names)) listed[tolower($0)] = 1
    }
    END {
      for (i = 1; i <= NR; i++) {
        line = lines[i]
        if (line in new_names) {
          line = new_names[line]
          if (tolower(line) in listed) continue
          listed[tolower(line)] = 1
        }
        print line
      }
    }
  '
}

# Change the renamed entries in the CSV on main, through the Contents API.
#
# The CSV on main can change during a run, so each attempt starts from its
# current content, and the sha makes GitHub refuse a write over a newer commit.
# Commands are checked one by one, because the caller tests the result and
# set -e has no effect there.
# Uses global variables: DEBUG_MODE, GITHUB_REPOSITORY
# Arguments:
#   $1 - csv_file: Path relative to repo root (e.g., "extensions/quarto-extensions.csv")
#   $@ - Renames, each as "old -> new"
# Returns:
#   Fails when the CSV on main still holds an old name
push_csv_renames_to_main() {
  local csv_file="$1"
  shift
  local endpoint="repos/${GITHUB_REPOSITORY}/contents/${csv_file}"

  if [[ "${DEBUG_MODE}" == "true" ]]; then
    echo "Debug mode: skipping CSV push to main for renames: $*"
    return 0
  fi

  local attempt response sha content new_content encoded_content
  for attempt in 1 2 3; do
    if [[ "${attempt}" -gt 1 ]]; then
      sleep "${attempt}"
    fi

    # The content and the sha come from one response, so they always match.
    if ! response=$(gh api "${endpoint}?ref=main"); then
      echo "Attempt ${attempt}: could not read ${csv_file} on main" >&2
      continue
    fi
    if ! sha=$(jq -er '.sha' <<<"${response}") ||
      ! content=$(jq -er '.content' <<<"${response}" | base64 --decode) ||
      [[ -z "${content}" ]]; then
      echo "::error title=Auto-Fix Failed::GitHub returned no content for ${csv_file} on main" >&2
      return 1
    fi

    if ! new_content=$(apply_csv_renames "$@" <<<"${content}") || [[ -z "${new_content}" ]]; then
      echo "::error title=Auto-Fix Failed::Could not apply the renames to ${csv_file}" >&2
      return 1
    fi
    if [[ "${new_content}" == "${content}" ]]; then
      echo "${csv_file} on main already holds the new names"
      return 0
    fi

    if ! encoded_content=$(printf '%s\n' "${new_content}" | base64 | tr -d '\n') || [[ -z "${encoded_content}" ]]; then
      echo "::error title=Auto-Fix Failed::Could not encode ${csv_file}" >&2
      return 1
    fi
    if gh api -X PUT "${endpoint}" \
      -f message="chore: auto-fix renamed repositories in CSV" \
      -f content="${encoded_content}" \
      -f sha="${sha}" \
      -f branch="main" >/dev/null; then
      echo "::notice title=Auto-Fix Success::CSV updated on main with renames: $*"
      return 0
    fi
    echo "Attempt ${attempt}: could not write ${csv_file} on main" >&2
  done

  echo "::error title=Auto-Fix Failed::Could not update ${csv_file} on main" >&2
  return 1
}
