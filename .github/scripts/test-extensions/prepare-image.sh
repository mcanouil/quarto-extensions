#!/usr/bin/env bash
set -euo pipefail

# Prepare the local 'render-image' used by clone-extensions.sh and
# render-extensions.sh: pull the test image and apply a job-level overlay
# (TinyTeX ownership fix so tlmgr works when the container runs as host UID:GID,
# and a Python environment and a Julia that any user can run).
# With Q2_VERSION, a second overlay adds Quarto 2 as /usr/local/bin/q2, and the
# Pandoc and Node that it needs. Its Typst is the one of Quarto 1. The overlay
# also adds pdftotext, which compares the outputs of the two versions.
# Inputs (env): IMAGE (digest-pinned ref, or a tag that gets resolved to one),
#   Q2_VERSION (optional), Q2_SHA256 (hash of the Linux archive, needed with
#   Q2_VERSION)
# Outputs: docker image tagged 'render-image'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=retry.sh
source "${SCRIPT_DIR}/retry.sh"

# Quarto 2 takes pandoc from PATH and refuses one older than 3.13, which the
# image of the release channel does not have.
PANDOC_VERSION="3.15"
PANDOC_SHA256="b1b952cf00581713d9141f571b1855bc40fc766061ea97e51bba6f48efa0ddac"
# Quarto 2 runs its Julia engine in Node, and with the Node 22 of the image it
# reports that the runtime of the engine is not available.
NODE_VERSION="24.24.0"
NODE_SHA256="dde10a3a9dc4b3a942ecd0aef322dd9ed3ad869eebe7988cfba8101efd6ea937"

Q2_VERSION="${Q2_VERSION:-}"
Q2_SHA256="${Q2_SHA256:-}"
if [[ -n "${Q2_VERSION}" ]]; then
	if [[ ! "${Q2_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		echo "::error::Invalid Quarto 2 version '${Q2_VERSION}'."
		exit 1
	fi
	if [[ ! "${Q2_SHA256}" =~ ^[0-9a-f]{64}$ ]]; then
		echo "::error::Invalid SHA-256 '${Q2_SHA256}' for Quarto 2 ${Q2_VERSION}."
		exit 1
	fi
fi

if ! retry 3 5 docker pull "${IMAGE}"; then
	echo "::error::Failed to pull image '${IMAGE}'."
	exit 1
fi

if [[ "${IMAGE}" =~ @sha256:[0-9a-f]{64}$ ]]; then
	image_ref="${IMAGE}"
else
	image_ref=$(docker image inspect --format='{{index .RepoDigests 0}}' "${IMAGE}" 2>/dev/null || true)
	if [[ ! "${image_ref}" =~ @sha256:[0-9a-f]{64}$ ]]; then
		echo "::error::Failed to resolve a digest-pinned reference for image '${IMAGE}' (got '${image_ref}')."
		exit 1
	fi
fi

docker tag "${image_ref}" render-image

# Pick one reachable CTAN mirror per job instead of negotiating per extension.
CTAN_MIRRORS=(
	"https://ctan.math.utah.edu/ctan/tex-archive/systems/texlive/tlnet"
	"https://ctan.math.illinois.edu/systems/texlive/tlnet"
	"https://mirrors.rit.edu/CTAN/systems/texlive/tlnet"
	"https://mirror.ctan.org/systems/texlive/tlnet"
)
CTAN_MIRROR=""
for mirror in "${CTAN_MIRRORS[@]}"; do
	if retry 2 2 curl -fsI --max-time 10 "${mirror}/" >/dev/null 2>&1; then
		CTAN_MIRROR="${mirror}"
		break
	fi
	echo "CTAN mirror ${mirror} unreachable, trying next..."
done
if [[ -n "${CTAN_MIRROR}" ]]; then
	echo "Using CTAN mirror: ${CTAN_MIRROR}"
else
	echo "::warning::No CTAN mirror reachable. tlmgr keeps the repository baked into the image."
fi

# Job-level overlay: point tlmgr at the chosen mirror (as root, before the
# ownership change), then fix TinyTeX ownership so tlmgr works when the
# container runs as host UID:GID.
docker build -t render-image \
	--build-arg HOST_UID="$(id -u)" \
	--build-arg HOST_GID="$(id -g)" \
	--build-arg CTAN_MIRROR="${CTAN_MIRROR}" \
	- <<'OVERLAY'
FROM render-image
ARG HOST_UID
ARG HOST_GID
ARG CTAN_MIRROR
USER root
RUN if [ -d /opt/tinytex ] && [ -n "${CTAN_MIRROR}" ] && command -v tlmgr >/dev/null 2>&1; then \
    tlmgr repository set "${CTAN_MIRROR}" && tlmgr update --self; \
    fi
RUN if [ -d /opt/tinytex ]; then chown -R "${HOST_UID}:${HOST_GID}" /opt/tinytex; fi
# Only the owner of /home/vscode can reach the tools that the image holds there.
RUN chmod o+x /home/vscode && ln -s /home/vscode/.julia/juliaup/julia-*/bin/julia /usr/local/bin/julia
OVERLAY

if [[ -n "${Q2_VERSION}" ]]; then
	docker build -t render-image \
		--build-arg Q2_VERSION="${Q2_VERSION}" \
		--build-arg Q2_SHA256="${Q2_SHA256}" \
		--build-arg PANDOC_VERSION="${PANDOC_VERSION}" \
		--build-arg PANDOC_SHA256="${PANDOC_SHA256}" \
		--build-arg NODE_VERSION="${NODE_VERSION}" \
		--build-arg NODE_SHA256="${NODE_SHA256}" \
		- <<'OVERLAY'
FROM render-image
ARG Q2_VERSION
ARG Q2_SHA256
ARG PANDOC_VERSION
ARG PANDOC_SHA256
ARG NODE_VERSION
ARG NODE_SHA256
USER root
RUN apt-get update && apt-get install --yes --no-install-recommends poppler-utils && rm -rf /var/lib/apt/lists/*
ADD --checksum=sha256:${Q2_SHA256} https://github.com/quarto-dev/q2/releases/download/v${Q2_VERSION}/q2-${Q2_VERSION}-linux_amd64.tar.gz /tmp/q2.tar.gz
RUN tar -xzf /tmp/q2.tar.gz -C /usr/local/bin q2 && chmod 755 /usr/local/bin/q2 && rm /tmp/q2.tar.gz
ADD --checksum=sha256:${PANDOC_SHA256} https://github.com/jgm/pandoc/releases/download/${PANDOC_VERSION}/pandoc-${PANDOC_VERSION}-linux-amd64.tar.gz /tmp/pandoc.tar.gz
RUN tar -xzf /tmp/pandoc.tar.gz -C /usr/local --strip-components=1 pandoc-${PANDOC_VERSION}/bin/pandoc && rm /tmp/pandoc.tar.gz
RUN ln -s /opt/quarto/bin/tools/x86_64/typst /usr/local/bin/typst
ADD --checksum=sha256:${NODE_SHA256} https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.gz /tmp/node.tar.gz
RUN tar -xzf /tmp/node.tar.gz -C /usr/local --strip-components=1 node-v${NODE_VERSION}-linux-x64/bin/node && rm /tmp/node.tar.gz
OVERLAY
	echo "Added Quarto 2 ${Q2_VERSION}."
fi

echo "Prepared render-image from ${image_ref}."
