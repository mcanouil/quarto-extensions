#!/usr/bin/env bash
set -euo pipefail

# Find the latest stable Quarto 2 release and check the signature of its Linux
# archive, so that each batch job can pin the archive by its hash.
# Inputs (env): GH_TOKEN, GITHUB_OUTPUT
# Outputs (GITHUB_OUTPUT): version=<N.N.N>, sha256=<64 hex>

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=retry.sh
source "${SCRIPT_DIR}/retry.sh"

Q2_REPO="quarto-dev/q2"
# The key is written here, not read from the release, so that a changed release
# cannot bring its own key.
Q2_PUBLIC_KEY="RWR2A9ILpZX1kVF3Q6uk5TRus8FDM25H2F+KKKHEuqlxv+JJSLyPalvN"

if ! tag=$(retry 3 5 gh api "repos/${Q2_REPO}/releases/latest" --jq '.tag_name'); then
	echo "::error::Failed to read the latest release of ${Q2_REPO}."
	exit 1
fi
if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
	echo "::error::Unexpected Quarto 2 release tag '${tag}'."
	exit 1
fi
version="${tag#v}"
file="q2-${version}-linux_amd64.tar.gz"

download_dir=$(mktemp -d)
trap 'rm -rf "${download_dir}"' EXIT

if ! retry 3 5 gh release download "${tag}" --repo "${Q2_REPO}" --clobber \
	--dir "${download_dir}" --pattern "${file}" --pattern "${file}.minisig"; then
	echo "::error::Failed to download '${file}' and its signature."
	exit 1
fi

# With -Q, minisign prints only the trusted comment, and only when the
# signature is valid.
if ! signed_file=$(minisign -V -Q -m "${download_dir}/${file}" -P "${Q2_PUBLIC_KEY}"); then
	echo "::error::The signature of '${file}' is not valid."
	exit 1
fi
# The comment names the signed file, so an older archive under a new name fails.
if [[ "${signed_file}" != "${file}" ]]; then
	echo "::error::The signature of '${file}' is for '${signed_file}'."
	exit 1
fi

sha256=$(sha256sum "${download_dir}/${file}" | cut -d ' ' -f 1)

{
	echo "version=${version}"
	echo "sha256=${sha256}"
} >>"${GITHUB_OUTPUT}"
echo "Quarto 2 version: ${version} (sha256 ${sha256})"
