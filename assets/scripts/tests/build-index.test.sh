#!/usr/bin/env bash
# Tests for build-index.sh. Run directly: assets/scripts/tests/build-index.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../../.github/scripts/quarto-wizard/tests/helpers.sh
source "${HERE}/../../../.github/scripts/quarto-wizard/tests/helpers.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/extensions"
printf '{}' >"${work}/results.json"

# Build the index of one extension, and print the value of one field.
# Arguments:
#   $1 - Field of the index record
#   $2 - Description, as JSON
#   $3 - Repository topics, as JSON
#   $4 - Archived state, as JSON; null when left out
field_of() {
	jq -n --argjson description "$2" --argjson topics "$3" --argjson archived "${4:-null}" '{
		"owner/demo": {
			nameWithOwner: "owner/demo",
			title: "DEMO",
			owner: "owner",
			description: $description,
			repositoryTopics: $topics,
			isArchived: $archived
		}
	}' >"${work}/extensions.json"
	EXTENSIONS_FILE="${work}/extensions.json" RESULTS_FILE="${work}/results.json" \
		OUTPUT_FILE="${work}/index.json" EXTENSIONS_DIR="${work}/extensions" \
		bash "${HERE}/../build-index.sh" >/dev/null
	jq -c --arg field "$1" '.[0][$field]' "${work}/index.json"
}

check 'a description counts' 'true' "$(field_of hasDescription '"A demo."' '[]')"
check 'the stored text for a missing description does not count' 'false' \
	"$(field_of hasDescription '"No description available."' '[]')"
check 'an empty description does not count' 'false' "$(field_of hasDescription '""' '[]')"
check 'a null description does not count' 'false' "$(field_of hasDescription 'null' '[]')"

check 'a topic counts' 'true' "$(field_of hasTopics '""' '["html"]')"
check 'no topics do not count' 'false' "$(field_of hasTopics '""' '[]')"
check 'null topics do not count' 'false' "$(field_of hasTopics '""' 'null')"
check 'the topics that the harvester adds do not count' 'false' \
	"$(field_of hasTopics '""' '["template","example"]')"
check 'a topic beside one that the harvester adds counts' 'true' \
	"$(field_of hasTopics '""' '["html","example"]')"

check 'an archived repository gets the archived category' '["html","archived"]' \
	"$(field_of categories '""' '["html"]' true)"
check 'the archived category is not added twice' '["archived","html"]' \
	"$(field_of categories '""' '["archived","html"]' true)"
check 'a repository that is not archived keeps its topics' '["html"]' \
	"$(field_of categories '""' '["html"]' false)"
check 'a missing archived state adds no category' '[]' "$(field_of categories '""' 'null')"
check 'the added archived category does not count as a topic' 'false' \
	"$(field_of hasTopics '""' '[]' true)"

finish
