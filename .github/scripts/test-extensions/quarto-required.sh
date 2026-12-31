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
# The clone comes from a container, and this function runs on the host. It never
# reads through a symbolic link.
# Arguments:
#   $1 - Root of the clone
required_quarto_version() {
	local root="$1/_extensions" dir manifest line
	local pattern='^quarto-required:[[:space:]]*["'\'']?>=[[:space:]]?([0-9]+\.[0-9]+(\.[0-9]+)?)["'\'']?[[:space:]]*(#.*)?$'
	if [[ -L "${root}" ]]; then
		return 0
	fi
	for dir in "${root}"/*/ "${root}"/*/*/; do
		dir="${dir%/}"
		if [[ -L "${dir}" ]] || [[ -L "${dir%/*}" ]]; then
			continue
		fi
		for manifest in "${dir}/_extension.yml" "${dir}/_extension.yaml"; do
			if [[ -L "${manifest}" ]] || [[ ! -f "${manifest}" ]]; then
				continue
			fi
			line=$(grep -m 1 '^quarto-required:' "${manifest}") || continue
			if [[ "${line}" =~ ${pattern} ]]; then
				printf '%s\n' "${BASH_REMATCH[1]}"
			fi
		done
	done | sort -V | tail -n 1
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
