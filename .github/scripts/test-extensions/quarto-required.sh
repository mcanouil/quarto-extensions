#!/usr/bin/env bash
# The Quarto version that the extensions of a repository need.
# Source this file; do not execute it directly.

# Print the highest version in the quarto-required fields of a repository.
# Prints nothing when no field has the form ">=N.N" or ">=N.N.N".
#
# Only the extensions of the repository count. Quarto also refuses an extension
# when one that it bundles needs a newer version. The manifest is then wrong, so
# the render must fail.
#
# The clone comes from a container, and this function runs on the host. find
# follows no symbolic link here, so no file outside the clone is read.
# Arguments:
#   $1 - Root of the clone
required_quarto_version() {
	local line
	local pattern='^quarto-required:[[:space:]]*["'\'']?>=[[:space:]]?([0-9]+\.[0-9]+(\.[0-9]+)?)["'\'']?[[:space:]]*(#.*)?$'
	while IFS= read -r line; do
		if [[ "${line}" =~ ${pattern} ]]; then
			printf '%s\n' "${BASH_REMATCH[1]}"
		fi
	done < <(
		find -P "$1/_extensions" -mindepth 2 -maxdepth 3 -type f \
			\( -name _extension.yml -o -name _extension.yaml \) \
			-exec grep -h -m 1 '^quarto-required:' {} + 2>/dev/null
	) | sort -V | tail -n 1
}

# Whether a Quarto version is lower than the required one. An empty or unknown
# version is never too old: the render then decides.
# Arguments:
#   $1 - Quarto version
#   $2 - Required version, which can be empty
quarto_too_old() {
	local current="$1" required="$2"
	if [[ ! "${current}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || [[ -z "${required}" ]]; then
		return 1
	fi
	[[ "$(printf '%s\n' "${required}" "${current}" | sort -V | head -n 1)" != "${required}" ]]
}
