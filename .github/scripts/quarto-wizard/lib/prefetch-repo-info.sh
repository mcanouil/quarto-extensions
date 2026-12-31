#!/usr/bin/env bash
set -uo pipefail

# Fetch every repository's metadata into the prefetch cache, in batches.
#
# One `gh repo view` per repository meant ~350 GraphQL round trips per run, each
# paying process startup and each counting towards GitHub's secondary rate
# limits, which throttled the whole phase to around ten minutes. Aliasing many
# repositories into a single query turns that into a handful of requests.
#
# A failure here is never fatal: extension.sh runs this script again on its own
# for any repository missing from the cache.
#
# A repository that GitHub cannot find gets an empty <owner>__<name>.missing
# file in place of a record, so that a deleted repository can be told apart from
# a failed request.
#
# Arguments:
#   $1 - Cache directory
# Input:
#   Repositories in owner/repo format on stdin, one per line
# Output:
#   One progress line per batch via stdout

cache_dir="${1:?cache directory required}"
batch_size="${PREFETCH_BATCH_SIZE:-50}"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
view_filter="$(cat "${script_dir}/repo-view.jq")"

mkdir -p "${cache_dir}"

# GraphQL returns topics as a connection and omits an empty description, where
# `gh repo view --json` returns a flat list and an empty string. Reshaping here
# keeps repo-view.jq the single definition of a record. The latest release is
# not GitHub's marker but the highest version among the releases and the tags,
# picked by latest-tag.jq. GitHub can return a connection as null with a
# field error, and one record that fails here would drop the rest of the batch.
normalise='{
  name: .name,
  nameWithOwner: .nameWithOwner,
  owner: .owner,
  description: (.description // ""),
  openGraphImageUrl: .openGraphImageUrl,
  stargazerCount: .stargazerCount,
  isArchived: .isArchived,
  licenseInfo: .licenseInfo,
  url: .url,
  latestRelease: ({releases: (.releases.nodes // []), tags: [(.refs.nodes // [])[].name]} | latest_tag),
  createdAt: .createdAt,
  updatedAt: .updatedAt,
  pushedAt: .pushedAt,
  defaultBranchRef: .defaultBranchRef,
  repositoryTopics: [.repositoryTopics.nodes[].topic | {name: .name}]
}'

fragment='fragment RepoFields on Repository {
  name
  nameWithOwner
  owner { login ... on User { name } ... on Organization { name } }
  description
  openGraphImageUrl
  stargazerCount
  isArchived
  licenseInfo { name }
  url
  releases(first: 100, orderBy: {field: CREATED_AT, direction: DESC}) {
    nodes { tagName url isPrerelease isDraft }
  }
  refs(refPrefix: "refs/tags/", first: 100, orderBy: {field: TAG_COMMIT_DATE, direction: DESC}) {
    nodes { name }
  }
  createdAt
  updatedAt
  pushedAt
  defaultBranchRef { name }
  repositoryTopics(first: 20) { nodes { topic { name } } }
}'

# Write one batch of repositories to the cache.
#
# Arguments:
#   $@ - Repositories in owner/repo format
fetch_batch() {
  local repos=("$@")

  local query="query {"
  local bases=()
  local index=0
  local repo owner name
  for repo in "${repos[@]}"; do
    owner="${repo%%/*}"
    name="${repo##*/}"
    query+=$'\n'"  r${index}: repository(owner: \"${owner}\", name: \"${name}\") { ...RepoFields }"
    bases+=("${repo//\//__}")
    index=$((index + 1))
  done
  query+=$'\n''}'$'\n'"${fragment}"

  # A repository that has been deleted or made private resolves to null and
  # makes gh exit non-zero, while the rest of the batch still comes back, so the
  # response is parsed regardless of exit status.
  local response
  response=$(gh api graphql -f query="${query}" 2>/dev/null)
  if [[ -z "${response}" ]]; then
    return
  fi

  local names_json
  names_json=$(printf '%s\n' "${bases[@]}" | jq -R . | jq -s -c .)

  local missing
  while IFS= read -r missing; do
    : >"${cache_dir}/${missing}.missing"
  done < <(
    printf '%s' "${response}" | jq -r --argjson names "${names_json}" '
      .errors[]? | select(.type == "NOT_FOUND" and (.path | length) == 1) |
      $names[.path[0] | ltrimstr("r") | tonumber]
    ' 2>/dev/null
  )

  # Emitted as destination path and record on one tab-separated line, so a single
  # jq pass covers the whole batch. Concatenated rather than passed through @tsv,
  # which escapes the backslashes tojson has already written and would turn a
  # description containing a quote into invalid JSON. A record can hold no raw
  # tab or newline of its own, tojson having escaped both.
  local path record
  while IFS=$'\t' read -r path record; do
    printf '%s\n' "${record}" > "${path}"
  done < <(
    printf '%s' "${response}" | jq -r -L "${script_dir}" \
      --argjson names "${names_json}" \
      --arg dir "${cache_dir}" "
      include \"latest-tag\";
      (.data // {}) | to_entries[] | select(.value != null) |
      (\$dir + \"/\" + \$names[(.key | ltrimstr(\"r\") | tonumber)] + \".json\")
      + \"\t\" + (.value | ${normalise} | ${view_filter} | tojson)
    " 2>/dev/null
  )
}

repos=()
while IFS= read -r repo; do
  # Anything that is not a repository name is skipped rather than interpolated
  # into a GraphQL query.
  if [[ ! "${repo}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    continue
  fi
  repos+=("${repo}")
done

total=${#repos[@]}
if [[ "${total}" -eq 0 ]]; then
  echo "No repositories to prefetch."
  exit 0
fi

fetched=0
for ((start = 0; start < total; start += batch_size)); do
  fetch_batch "${repos[@]:start:batch_size}"
  fetched=$((start + batch_size))
  if [[ "${fetched}" -gt "${total}" ]]; then
    fetched="${total}"
  fi
  echo "Prefetched ${fetched}/${total} repositories."
done
