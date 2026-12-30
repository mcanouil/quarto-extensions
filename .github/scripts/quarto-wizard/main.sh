#!/usr/bin/env bash
# shellcheck shell=bash
# Main entry point for quarto-wizard extension processing
set -e

# Determine script directory for sourcing modules
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Modules locate their siblings (the prefetch helper, the shared jq filter)
# through this rather than re-deriving it each time.
LIB_DIR="${SCRIPT_DIR}/lib"

# Source all library modules
# shellcheck source=lib/constants.sh
source "${SCRIPT_DIR}/lib/constants.sh"
# shellcheck source=lib/utils.sh
source "${SCRIPT_DIR}/lib/utils.sh"
# shellcheck source=lib/image.sh
source "${SCRIPT_DIR}/lib/image.sh"
# shellcheck source=lib/git.sh
source "${SCRIPT_DIR}/lib/git.sh"
# shellcheck source=lib/extension.sh
source "${SCRIPT_DIR}/lib/extension.sh"

# Apply defaults from constants if environment variables are not set
DEBUG_MODE="${DEBUG_MODE:-${DEFAULT_DEBUG_MODE}}"
FORCE_UPDATE="${FORCE_UPDATE:-${DEFAULT_FORCE_UPDATE}}"
EXTENSIONS_DIR="${EXTENSIONS_DIR:-${DEFAULT_EXTENSIONS_DIR}}"
JSON_FILE="${JSON_FILE:-${DEFAULT_JSON_FILE}}"
BRANCH="${BRANCH:-${DEFAULT_BRANCH}}"
COMMIT="${COMMIT:-${DEFAULT_COMMIT}}"
CSV_FILE="${CSV_FILE:-${DEFAULT_CSV_FILE}}"
ENTRIES_FILTER="${ENTRIES_FILTER:-}"

# Initialise directories
mkdir -p "${EXTENSIONS_DIR}"

# Initialise tracking arrays (used by process_extensions)
updated_extensions=()
skipped_extensions=()
outdated_extensions=()
failed_extensions=()
renamed_extensions=()
valid_dirs=()

# Load CSV entries, filter them, then keep a small sample in debug mode
CSV_ENTRIES=$(select_entries "$(cat "data/${CSV_FILE}")" "${ENTRIES_FILTER}")
if [[ "${DEBUG_MODE}" == "true" ]]; then
  CSV_ENTRIES=$(head -n 5 <<< "${CSV_ENTRIES}")
fi

# Process all extensions
process_extensions "${CSV_ENTRIES}"

# Merge all extension.json files into single quarto-extensions.json
find "${EXTENSIONS_DIR}" -type f -path "${EXTENSIONS_DIR}/*/*/extension.json" -print0 | xargs -0 cat | jq -s 'add' > "${JSON_FILE}"
git_stage_and_commit "${JSON_FILE}"

# Clean up outdated directories. The cleanup removes every directory that was
# not processed, and a filtered or debug run cannot tell a stale record from
# one it skipped, so only a full run does it. Until then, records of removed or
# renamed entries stay in the merged file; the nightly full run drops them.
if [[ -z "${ENTRIES_FILTER}" && "${DEBUG_MODE}" != "true" ]]; then
  github_cleanup_extensions_dir "${EXTENSIONS_DIR}" "${valid_dirs[@]}"
else
  echo "::notice title=Cleanup Skipped::This run processed only part of the entries."
fi

# Publish every commit made above in a single push
git_push_branch

# Push renamed entries to main branch CSV
if [[ ${#renamed_extensions[@]} -gt 0 ]]; then
  renamed_list=$(printf '%s,' "${renamed_extensions[@]}" | sed 's/,$//')
  push_csv_renames_to_main "${CSV_FILE}" "${renamed_list}" || true
fi

# Output results to GitHub Actions
{
  echo "updated-count=${#updated_extensions[@]}"
  echo "skipped-count=${#skipped_extensions[@]}"
  echo "outdated-count=${#outdated_extensions[@]}"
  echo "failed-count=${#failed_extensions[@]}"
  echo "renamed-count=${#renamed_extensions[@]}"
  echo "updated-extensions=$(printf '%s,' "${updated_extensions[@]}" | sed 's/,$//')"
  echo "skipped-extensions=$(printf '%s,' "${skipped_extensions[@]}" | sed 's/,$//')"
  echo "outdated-extensions=$(printf '%s,' "${outdated_extensions[@]}" | sed 's/,$//')"
  echo "failed-extensions=$(printf '%s,' "${failed_extensions[@]}" | sed 's/,$//')"
  echo "renamed-extensions=$(printf '%s,' "${renamed_extensions[@]}" | sed 's/,$//')"
} >> "${GITHUB_OUTPUT}"

echo "::notice title=Updated Extensions::Count: ${#updated_extensions[@]}"
if [[ ${#renamed_extensions[@]} -gt 0 ]]; then
  echo "::notice title=Renamed Extensions (Auto-Fixed)::Count: ${#renamed_extensions[@]}"
fi
# A failed entry keeps its stored record, so it does not fail the run: that
# would also hold back the tests and the deployment of every other entry.
if [[ ${#failed_extensions[@]} -gt 0 ]]; then
  echo "::warning title=Extensions Not Refreshed::Count: ${#failed_extensions[@]}"
fi
if [[ ${#outdated_extensions[@]} -gt 0 ]]; then
  echo "::error title=Outdated Extensions::Count: ${#outdated_extensions[@]}"
  exit 1
fi
