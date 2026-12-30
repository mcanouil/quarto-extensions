#!/usr/bin/env bash
# Tests for a complete run of main.sh. Run directly: tests/process.test.sh
#
# Stub commands replace gh, curl, cwebp and sleep, and a local bare repository
# replaces the remote, so the tests run without network access or a token.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/helpers.sh
source "${HERE}/helpers.sh"
# shellcheck source=SCRIPTDIR/../lib/git.sh
source "${HERE}/../lib/git.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

export STUB_DIR="${work}/stub"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "${STUB_DIR}/bin"

# When the arguments contain the text in $STUB_DIR/gh-fails, gh prints an error
# body on stdout and fails, as the real command does.
#
# $STUB_DIR/main.csv is the CSV on main. A write must give its current sha, and
# is logged in $STUB_DIR/writes.log. When $STUB_DIR/main-changes exists, its
# lines are added to the CSV after the next read, as a merge during a run does.
cat >"${STUB_DIR}/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ -s "${STUB_DIR}/gh-fails" && "$*" == *"$(cat "${STUB_DIR}/gh-fails")"* ]]; then
	echo '{"message": "Bad credentials", "status": "401"}'
	echo 'gh: Bad credentials (HTTP 401)' >&2
	exit 1
fi
case "$*" in
	*"-X PUT "*/contents/*)
		echo write >>"${STUB_DIR}/writes.log"
		for argument in "$@"; do
			case "${argument}" in
				content=*) content="${argument#content=}" ;;
				sha=*) sha="${argument#sha=}" ;;
				branch=*) branch="${argument#branch=}" ;;
			esac
		done
		if [[ "${branch}" != main || "${sha}" != "$(git hash-object "${STUB_DIR}/main.csv")" ]]; then
			echo 'gh: is at another sha (HTTP 409)' >&2
			exit 1
		fi
		base64 --decode <<<"${content}" >"${STUB_DIR}/main.csv"
		;;
	*/contents/*)
		jq -n --arg sha "$(git hash-object "${STUB_DIR}/main.csv")" \
			--arg content "$(base64 <"${STUB_DIR}/main.csv" | tr -d '\n' | fold -w 60)" '{sha: $sha, content: $content}'
		if [[ -e "${STUB_DIR}/main-changes" ]]; then
			cat "${STUB_DIR}/main-changes" >>"${STUB_DIR}/main.csv"
			rm "${STUB_DIR}/main-changes"
		fi
		;;
	*graphql*) cat "${STUB_DIR}/response.json" ;;
	*/git/trees/*)
		name="${4#repos/owner/}"
		jq -nc --arg url "blob/${name%%/*}" '[{path: "_extensions/demo/_extension.yml", url: $url}]'
		;;
	*/commits/*) echo 'abc123' ;;
	*blob/*) base64 <"${STUB_DIR}/manifest.yml" ;;
	*) echo "unexpected gh call: $*" >&2 && exit 1 ;;
esac
STUB

# Log each URL. Serve a PNG that contains its own URL, so that a stored card
# shows where it came from. $STUB_DIR/curl-fails makes card downloads fail.
# When $STUB_DIR/jpeg holds "<width> <height>", serve a JPEG of that size.
cat >"${STUB_DIR}/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${*: -1}"
echo "${url}" >>"${STUB_DIR}/curl.log"
while [[ $# -gt 1 ]]; do
	case "$1" in
		-o) output="$2" && shift ;;
		-D) : >"$2" && shift ;;
		-w) write_out=true && shift ;;
	esac
	shift
done
if [[ -e "${STUB_DIR}/curl-fails" && "${url}" == *card* ]]; then
	printf 'Not Found' >"${output}"
	status=404
elif [[ -s "${STUB_DIR}/jpeg" ]]; then
	read -r width height <"${STUB_DIR}/jpeg"
	# A JFIF header with a density of 72x72, a frame header, and the URL.
	{
		printf '\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x01\x00\x48\x00\x48\x00\x00\xff\xc0\x00\x11\x08'
		for size in "${height}" "${width}"; do
			printf '%b' "$(printf '\\x%02x\\x%02x' $((size / 256)) $((size % 256)))"
		done
		printf '\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01%s\n\xff\xd9' "${url}"
	} >"${output}"
	status=200
else
	printf '\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00%s' "${url}" >"${output}"
	status=200
fi
[[ -z "${write_out:-}" ]] || printf '%s' "${status}"
STUB

cat >"${STUB_DIR}/bin/cwebp" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${STUB_DIR}/cwebp.log"
cp "${*: -3:1}" "${*: -1}"
STUB

printf '#!/usr/bin/env bash\n' >"${STUB_DIR}/bin/sleep"
chmod +x "${STUB_DIR}/bin/"*

# Set the entries, and what GitHub answers for them.
# Arguments:
#   $1 - Star count, which shows whether a record was written again
#   $2 - Version of the card URL
#   $@ - Repository names, in alphabetical order
github_has() {
	local stars="$1" card="$2"
	shift 2
	printf 'owner/%s\n' "$@" >"${work}/run/repo/data/extensions/quarto-extensions.csv"
	printf '%s\n' "$@" | jq -R . | jq -s --argjson stars "${stars}" --arg card "${card}" '
		{data: (to_entries | map({key: "r\(.key)", value: {
			name: .value,
			nameWithOwner: "owner/\(.value)",
			owner: {login: "owner", name: "Owner"},
			description: "Demo.",
			openGraphImageUrl: "https://example.com/card-\($card)/\(.value)",
			stargazerCount: $stars,
			licenseInfo: null,
			url: "https://github.com/owner/\(.value)",
			releases: {nodes: []},
			refs: {nodes: []},
			createdAt: "2024-01-01T00:00:00Z",
			updatedAt: "2024-02-01T00:00:00Z",
			pushedAt: "2024-03-01T00:00:00Z",
			defaultBranchRef: {name: "main"},
			repositoryTopics: {nodes: []}
		}}) | from_entries)}' >"${STUB_DIR}/response.json"
}

# Run main.sh in the test repository. The log goes to $work/log, and the
# outputs of the step go to $work/output.
# Arguments:
#   $1 - Whether to force the update (true or false)
run_main() {
	: >"${STUB_DIR}/curl.log"
	: >"${work}/output"
	(
		cd "${work}/run/repo"
		PATH="${STUB_DIR}/bin:${PATH}" FORCE_UPDATE="$1" DEBUG_MODE=false \
			GITHUB_REPOSITORY=owner/catalogue ENTRIES_FILTER="${ENTRIES_FILTER:-}" GITHUB_OUTPUT="${work}/output" "${HERE}/../main.sh"
	) >"${work}/log" 2>&1 || {
		echo "main.sh failed:" >&2
		tail -n 20 "${work}/log" >&2
		return 1
	}
}

# Print one field of a published record, or "none" without a record.
# Arguments:
#   $1 - Repository name
#   $2 - Field name
published() {
	git --git-dir="${work}/run/origin.git" show "quarto-wizard:extensions/owner/$1/extension.json" 2>/dev/null |
		jq -r --arg key "owner/$1" --arg field "$2" '.[$key][$field]' | grep . || echo none
}

# Print the URL that a published card was downloaded from.
# Arguments:
#   $1 - Repository name
published_card() {
	git --git-dir="${work}/run/origin.git" show "quarto-wizard:extensions/owner/$1/extension.webp" |
		grep -a -o 'https://.*'
}

# Print the number of card downloads that the last run tried.
card_downloads() {
	grep -c card "${STUB_DIR}/curl.log" || true
}

# Print one output of the last run.
# Arguments:
#   $1 - Output name
output() {
	sed -n "s/^$1=//p" "${work}/output"
}

# Start each case from the same published state: two entries, 3 stars, card v1.
reset() {
	rm -rf "${work:?}/run" "${STUB_DIR}/gh-fails" "${STUB_DIR}/curl-fails" \
		"${STUB_DIR}/main.csv" "${STUB_DIR}/main-changes" "${STUB_DIR}/jpeg"
	: >"${STUB_DIR}/writes.log"
	cp -R "${work}/seed" "${work}/run"
	printf 'contributes:\n  filters:\n    - demo.lua\n' >"${STUB_DIR}/manifest.yml"
}

mkdir -p "${work}/seed/repo/data/extensions"
git init --quiet --bare "${work}/seed/origin.git"
git init --quiet --initial-branch=quarto-wizard "${work}/seed/repo"
git -C "${work}/seed/repo" config user.name "Test"
git -C "${work}/seed/repo" config user.email "test@example.com"
git -C "${work}/seed/repo" remote add origin ../origin.git
echo '/data/' >"${work}/seed/repo/.git/info/exclude"
reset
github_has 3 v1 alpha beta
run_main false
rm -rf "${work}/seed"
cp -R "${work}/run" "${work}/seed"
check 'a first run publishes a record for each entry' \
	'3 3' "$(published alpha stargazerCount) $(published beta stargazerCount)"

for call in "repos/owner/alpha/git/trees" "repos/owner/alpha/commits" "blob/alpha"; do
	reset
	github_has 4 v1 alpha beta
	echo "${call}" >"${STUB_DIR}/gh-fails"
	run_main true
	check "a failed ${call} request keeps the stored record" '3' "$(published alpha stargazerCount)"
	check "a failed ${call} request does not stop the other entries" '4' "$(published beta stargazerCount)"
	check "a failed ${call} request is reported" 'owner/alpha' "$(output failed-extensions)"
done

reset
github_has 4 v1 alpha beta gamma
echo "repos/owner/gamma/git/trees" >"${STUB_DIR}/gh-fails"
run_main false
check 'a new entry gets no record when a request fails' 'none' "$(published gamma name)"

reset
github_has 4 v1 alpha beta
printf 'contributes: [unclosed\n' >"${STUB_DIR}/manifest.yml"
run_main true
check 'a malformed manifest does not count as a failed request' \
	'4 0' "$(published alpha stargazerCount) $(output failed-count)"

reset
github_has 4 v1 alpha beta
run_main true
check 'a forced run writes the records again' '4' "$(published alpha stargazerCount)"
check 'a forced run downloads no card with the same URL' '0' "$(card_downloads)"

reset
github_has 4 v2 alpha beta
run_main true
check 'a card with a new URL is downloaded' \
	'https://example.com/card-v2/alpha' "$(published_card alpha)"
check 'the record stores the new URL' \
	'https://example.com/card-v2/alpha' "$(published alpha openGraphImageUrl)"

reset
github_has 3 v1 alpha beta
git -C "${work}/run/repo" rm --quiet extensions/owner/alpha/extension.webp
git -C "${work}/run/repo" commit --quiet -m "remove a card"
run_main false
check 'a missing card is downloaded' '1' "$(card_downloads)"

reset
github_has 3 v1 alpha beta
run_main false
check 'a current record with a current card is skipped' \
	'owner/alpha,owner/beta 0' "$(output skipped-extensions) $(card_downloads)"

reset
github_has 4 v2 alpha beta
touch "${STUB_DIR}/curl-fails"
run_main true
check 'a failed download keeps the stored card' \
	'https://example.com/card-v1/alpha' "$(published_card alpha)"
check 'a failed download still updates the rest of the record' '4' "$(published alpha stargazerCount)"
check 'a failed download keeps the stored URL' \
	'https://example.com/card-v1/alpha' "$(published alpha openGraphImageUrl)"
check 'a failed download is shown in the log' \
	'1' "$(grep -c '::warning title=Image Unavailable::.*card-v2/alpha' "${work}/log")"

rm "${STUB_DIR}/curl-fails"
run_main false
check 'the next run tries a failed download again' \
	'https://example.com/card-v2/alpha' "$(published_card alpha)"

# Download a new card for alpha as a JPEG, and log the cwebp arguments.
# Arguments:
#   $1 - Width
#   $2 - Height
run_jpeg() {
	reset
	github_has 4 v2 alpha
	echo "$1 $2" >"${STUB_DIR}/jpeg"
	: >"${STUB_DIR}/cwebp.log"
	run_main true
}

run_jpeg 2560 1280
check 'a JPEG card is stored' \
	'https://example.com/card-v2/alpha 1' "$(published_card alpha) $(card_downloads)"
check 'a wide JPEG is reduced' '1' "$(grep -c -- '-resize 640 0' "${STUB_DIR}/cwebp.log")"

run_jpeg 320 160
check 'a narrow JPEG is not enlarged' \
	'1 0' "$(grep -c . "${STUB_DIR}/cwebp.log") $(grep -c -- '-resize' "${STUB_DIR}/cwebp.log" || true)"

reset
check 'the record stores the name of the owner' 'Owner' "$(published alpha author)"

# Rewrite a JSON file in place.
# Arguments:
#   $1 - File
#   $@ - jq arguments, ending with the filter
edit_json() {
	local file="$1"
	shift
	jq "$@" "${file}" >"${work}/edit.tmp"
	mv "${work}/edit.tmp" "${file}"
}

for name in 'null' '""'; do
	reset
	github_has 4 v1 alpha beta
	edit_json "${STUB_DIR}/response.json" ".data[].owner.name = ${name}"
	run_main true
	check "an owner with the name ${name} is stored by login" 'owner' "$(published alpha author)"
done

reset
github_has 3 v1 alpha beta
record="${work}/run/repo/extensions/owner/alpha/extension.json"
edit_json "${record}" '."owner/alpha".author = "null"'
git -C "${work}/run/repo" commit --quiet -am "store a wrong author"
run_main false
check 'a stored author that differs is corrected' \
	'Owner owner/beta' "$(published alpha author) $(output skipped-extensions)"

# Commit files that no reader of the data branch uses.
add_unused_files() {
	local file
	for file in author.json author.png alpha/extension.yml; do
		echo unused >"${work}/run/repo/extensions/owner/${file}"
	done
	git -C "${work}/run/repo" add extensions
	git -C "${work}/run/repo" commit --quiet -m "add unused files"
}

# Print the files that are published below extensions/, on one line.
published_files() {
	git --git-dir="${work}/run/origin.git" ls-tree -r --name-only quarto-wizard extensions/ |
		paste -sd ' ' -
}

reset
github_has 3 v1 alpha beta
add_unused_files
run_main false
check 'a full run removes files that are not used' \
	'extensions/owner/alpha/extension.json extensions/owner/alpha/extension.webp extensions/owner/beta/extension.json extensions/owner/beta/extension.webp' \
	"$(published_files)"

reset
github_has 4 v1 alpha beta
add_unused_files
ENTRIES_FILTER=alpha run_main false
check 'a filtered run keeps other files' \
	'1' "$(published_files | grep -c 'extensions/owner/author.json')"

# Answer null for one repository, with a GraphQL error when a type is given.
# Arguments:
#   $1 - Repository name
#   $2 - Type of the error, for example NOT_FOUND; empty for no error
github_cannot_read() {
	# shellcheck disable=SC2016 # the variables belong to jq
	edit_json "${STUB_DIR}/response.json" --arg name "$1" --arg type "${2:-}" '
		(.data | to_entries[] | select(.value.name == $name) | .key) as $alias
		| .data[$alias] = null
		| if $type == "" then . else .errors = [{type: $type, path: [$alias]}] end
	'
}

# Print the number of log lines that contain a text.
# Arguments:
#   $1 - Text
logged() {
	grep -cF -- "$1" "${work}/log" || true
}

reset
github_has 4 v1 alpha beta
github_cannot_read alpha NOT_FOUND
run_main true
check 'a missing repository keeps its stored record' \
	'3 4 owner/alpha' \
	"$(published alpha stargazerCount) $(published beta stargazerCount) $(output failed-extensions)"
check 'a missing repository is named in the log' \
	'1' "$(logged '::warning title=Repository Not Found::owner/alpha')"

reset
github_has 4 v1 alpha beta
github_cannot_read alpha
run_main true
check 'another failure is not called missing' \
	'1 0' "$(logged '::warning title=Extension Not Refreshed::owner/alpha') $(logged 'Repository Not Found')"
check 'another failure keeps the stored record' \
	'3 4' "$(published alpha stargazerCount) $(published beta stargazerCount)"

reset
github_has 4 v1 alpha beta gamma
github_cannot_read gamma NOT_FOUND
run_main false
check 'a missing new entry gets no record' \
	'none owner/gamma' "$(published gamma name) $(output failed-extensions)"

reset
github_has 4 v1 alpha beta
: >"${STUB_DIR}/response.json"
before="$(git --git-dir="${work}/run/origin.git" rev-parse quarto-wizard)"
status=0
run_main true 2>/dev/null || status=$?
check 'a run that can read no repository fails' \
	'1 1' "${status} $(logged '::error title=No Repository Readable::')"
check 'a run that can read no repository publishes nothing' \
	"${before}" "$(git --git-dir="${work}/run/origin.git" rev-parse quarto-wizard)"

reset
github_has 4 v1 alpha beta
printf 'owner/alpha\n\n \nowner/beta\n' >"${work}/run/repo/data/extensions/quarto-extensions.csv"
run_main true
check 'a blank line in the CSV is ignored' \
	'0 2' "$(output failed-count) $(output updated-count)"

# Make GitHub answer with a new name for one repository.
# Arguments:
#   $1 - Old repository name
#   $2 - New repository name
github_renamed() {
	# shellcheck disable=SC2016 # the variables belong to jq
	edit_json "${STUB_DIR}/response.json" --arg old "$1" --arg new "$2" '
		.data |= map_values(if .name == $old then .name = $new | .nameWithOwner = "owner/" + $new else . end)
	'
}

# Set the lines of the CSV on main.
# Arguments:
#   $@ - Entries
main_has() {
	printf '%s\n' "$@" >"${STUB_DIR}/main.csv"
}

# Print the lines of the CSV on main, on one line.
main_lines() {
	paste -sd ' ' - <"${STUB_DIR}/main.csv"
}

# Print the number of times that the last case tried to write the CSV on main.
main_writes() {
	grep -c write "${STUB_DIR}/writes.log" || true
}

# Start a case where alpha is now alpha-new, on GitHub only.
# Arguments:
#   $1 - Star count
reset_renamed() {
	reset
	github_has "$1" v1 alpha beta
	github_renamed alpha alpha-new
	main_has owner/zeta owner/alpha owner/beta
}

reset_renamed 4
run_main false
check 'a rename updates its line on main' \
	'owner/zeta owner/alpha-new owner/beta' "$(main_lines)"
check 'a rename moves the record to the new name' \
	'none 4 1' "$(published alpha stargazerCount) $(published alpha-new stargazerCount) $(output renamed-count)"
check 'a rename is announced after the push' '1' "$(logged 'Auto-Fix Success')"

reset_renamed 4
main_has owner/alpha owner/beta owner/merged
run_main false
check 'an entry merged during the run is kept' \
	'owner/alpha-new owner/beta owner/merged' "$(main_lines)"

reset_renamed 4
echo owner/merged >"${STUB_DIR}/main-changes"
run_main false
check 'a push that meets a newer commit is tried again' \
	'owner/zeta owner/alpha-new owner/beta owner/merged 2' "$(main_lines) $(main_writes)"

reset_renamed 4
echo "repos/owner/alpha/git/trees" >"${STUB_DIR}/gh-fails"
run_main false
check 'a rename keeps the stored record when a request fails' \
	'3 none' "$(published alpha stargazerCount) $(published alpha-new stargazerCount)"
check 'a rename that is not stored is not pushed' \
	'0 0' "$(output renamed-count) $(main_writes)"

reset_renamed 4
echo "-X PUT" >"${STUB_DIR}/gh-fails"
run_main false
check 'a failed push does not fail the run' \
	'1 0' "$(logged '::error title=Auto-Fix Failed::') $(logged 'Auto-Fix Success')"
rm "${STUB_DIR}/gh-fails"
run_main false
check 'a stored rename is pushed again by the next run' \
	'owner/zeta owner/alpha-new owner/beta 4' "$(main_lines) $(published alpha-new stargazerCount)"

reset_renamed 4
echo "-X PUT" >"${STUB_DIR}/gh-fails"
run_main false
echo "repos/owner/alpha/git/trees" >"${STUB_DIR}/gh-fails"
run_main true
check 'a stored rename that is not on main yet keeps its record when a request fails' \
	'4 owner/alpha-new' "$(published alpha-new stargazerCount) $(output failed-extensions)"

reset
github_has 4 v1 alpha alpha-new beta
github_renamed alpha alpha-new
printf '%s\n' owner/alpha Owner/Alpha-New owner/beta >"${work}/run/repo/data/extensions/quarto-extensions.csv"
main_has owner/alpha Owner/Alpha-New owner/beta
run_main true
check 'a rename to a listed entry removes the old line' \
	'Owner/Alpha-New owner/beta' "$(main_lines)"
check 'a rename to a listed entry is processed once' \
	'Owner/Alpha-New,owner/beta' "$(output updated-extensions)"

reset_renamed 4
main_has owner/alpha-new owner/beta
run_main false
check 'a rename that is already on main is not pushed' \
	'0 0' "$(main_writes) $(logged 'Auto-Fix')"

reset_renamed 4
: >"${STUB_DIR}/main.csv"
run_main false
check 'an empty CSV on main is an error, not a base for a push' \
	'0 1' "$(main_writes) $(logged '::error title=Auto-Fix Failed::')"

check 'an old name is not a pattern' \
	'axb/c' "$(printf 'axb/c\n' | apply_csv_renames 'a.b/c -> d/e')"
check 'an old name matches a whole line only' \
	'owner/alpha/sub' "$(printf 'owner/alpha/sub\n' | apply_csv_renames 'owner/alpha -> owner/new')"
check 'two old names with one new name leave one line' \
	'o/new x/y' "$(printf 'o/a\nx/y\no/b\n' | apply_csv_renames 'o/a -> o/new' 'o/b -> o/new' | paste -sd ' ' -)"
check 'the renamed CSV ends with one newline' \
	'o/new|' "$(printf 'o/a' | apply_csv_renames 'o/a -> o/new' | tr '\n' '|')"

finish
