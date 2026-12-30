#!/usr/bin/env bash
# Check how rig installs R packages in the real test image.
# It needs Docker and the network, so CI does not run it. Run directly:
# tests/rig-image.sh [image]
# Set RIG_IMAGE_KEEP to a directory to keep the lock files that rig wrote.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"
# shellcheck source=SCRIPTDIR/../docker-config.sh
source "${HERE}/../docker-config.sh"

IMAGE="${1:-ghcr.io/mcanouil/quarto-codespaces:release}"
readonly MAX_PARALLEL=3
readonly CASE_TIMEOUT=300

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'remove_tree "${WORK}"' EXIT

# Functions that every case can use inside the container. The case starts in a
# scratch directory that is outside the clone.
IFS= read -r -d '' PRELUDE <<'EOF' || true
set -uo pipefail
mkdir -p "${R_LIBS_USER}" "${WORKDIR}/scratch" "${WORKDIR}/repo/sub"
cd "${WORKDIR}/scratch"
image_r=$(Rscript -e 'cat(as.character(getRversion()))')

result() { printf '%s=%s\n' "$1" "$2" >>"${WORKDIR}/results"; }
status_of() {
	local key="$1" status=0
	shift
	"$@" || status=$?
	if [[ "${status}" -eq 0 ]]; then result "${key}" ok; else result "${key}" failed; fi
}
write_lock() { printf '{"R":{"Version":"%s","Repositories":[{"Name":"CRAN","URL":"https://p3m.dev/cran/latest"}]}%s}\n' "$1" "$2" >renv.lock; }
package() { printf '"%s":{"Package":"%s","Version":"%s","Source":"Repository","Repository":"CRAN"}' "$1" "$1" "$2"; }
import() { rig proj renv import -r "${image_r}"; }
sync_command=(rig pkg sync --library "${R_LIBS_USER}" --no-install-r --no-sysreqs)
sync() { "${sync_command[@]}"; }
hosts() { result hosts "$(sed -n '/^sources = /p' rproj.lock | grep -oE 'https?://[^/"]+' | sort -u | paste -sd ' ' -)"; }
install() { rig pkg install --no-sysreqs --library "${R_LIBS_USER}" "$@"; }
# Load a package from a directory of the clone, as a render does.
loads() {
	local path
	path=$(cd "${WORKDIR}/repo/sub" && Rscript -e "suppressMessages(library($1)); cat(find.package('$1'))") || path="none"
	if [[ "${path}" == "${R_LIBS_USER}/$1" ]]; then result "loads_$1" yes; else result "loads_$1" "${path}"; fi
}
# Cut the metadata files of rig to half, as a failed run can leave them.
damage_cache() {
	local file
	for file in metadata/packages-v2.db p3m/p3m-status.json; do
		truncate -s "$(($(stat -c %s "${RIG_CACHE_DIR}/${file}") / 2))" "${RIG_CACHE_DIR}/${file}"
	done
}
# Run the dependency step on the clone, as render-extensions.sh does.
deps() {
	local status=0
	mkdir -p "${WORKDIR}/logs"
	(cd "${WORKDIR}/repo" && EXT_ID=o/case LOG_DIR="${WORKDIR}/logs" bash <"${WORKDIR}/deps-install.sh") || status=$?
	cat "${WORKDIR}"/logs/*.log
	result other_versions "$(grep -c '^R package versions differ' "${WORKDIR}/logs/stdout.log")"
	return "${status}"
}
EOF
readonly PRELUDE

# Run a case in its own container and work directory.
# Arguments:
#   $1 - Name of the case
#   $2 - Body of the case
run_case() {
	local name="$1" body="$2" workdir="${WORK}/$1"
	mkdir -p "${workdir}/cache"
	touch "${workdir}/results"
	cp "${HERE}/../deps-install.sh" "${workdir}/deps-install.sh"
	# The metadata of the repositories is large, so the cases share one download.
	if [[ -d "${WORK}/seed" ]]; then
		cp -R "${WORK}/seed" "${workdir}/cache/rig"
	fi
	run_container "rig-image-$$-${name}" "${CASE_TIMEOUT}" -i \
		--user "${DOCKER_USER}" \
		"${DOCKER_SECURITY_OPTS[@]}" \
		-e NO_COLOR=1 \
		-e HOME="${workdir}" \
		-e XDG_CACHE_HOME="${workdir}/.cache" \
		-e R_LIBS_USER="${workdir}/cache/r-lib" \
		-e RIG_CACHE_DIR="${workdir}/cache/rig" \
		-e WORKDIR="${workdir}" \
		-v "${workdir}:${workdir}" \
		"${IMAGE}" bash \
		<<<"${PRELUDE}"$'\n'"${body}" >"${workdir}/log" 2>&1 ||
		echo "container=failed" >>"${workdir}/results"
}

# Start a case in the background, when fewer than MAX_PARALLEL are running.
# Arguments:
#   $1 - Name of the case
# The body of the case is on stdin.
start_case() {
	local body
	body="$(cat)"
	while [[ "$(jobs -rp | wc -l)" -ge "${MAX_PARALLEL}" ]]; do
		sleep 0.2
	done
	run_case "$1" "${body}" &
}

# Compare one result of a case, and show the log of the case when it differs.
# Arguments:
#   $1 - Name of the case
#   $2 - Key of the result
#   $3 - Expected value
#   $4 - Description
expect() {
	local actual
	actual="$(sed -n "s/^$2=//p" "${WORK}/$1/results")"
	check "$1: $4" "$3" "${actual}"
	if [[ "$3" != "${actual}" ]]; then
		tail -n 15 "${WORK}/$1/log" | sed 's/^/     | /'
	fi
}

start_case registry <<'EOF'
write_lock 4.3.1 ",\"Packages\":{$(package cli 3.6.6)}"
status_of import import
status_of sync sync
loads cli
hosts
EOF
wait
cp -R "${WORK}/registry/cache/rig" "${WORK}/seed"

start_case concurrency <<'EOF'
cat >peak.py <<'PY'
import os
import subprocess
import sys
import time


def children(parent):
    count = 0
    for entry in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open(f"/proc/{entry}/stat") as stat:
                ppid = int(stat.read().rsplit(")", 1)[1].split()[1])
            with open(f"/proc/{entry}/cmdline") as cmdline:
                count += ppid == parent and "INSTALL" in cmdline.read()
        except OSError:
            pass
    return count


process = subprocess.Popen(sys.argv[2:], stdout=sys.stderr)
peak = 0
while process.poll() is None:
    peak = max(peak, children(process.pid))
    time.sleep(0.1)
with open(sys.argv[1], "w") as output:
    output.write(str(peak))
sys.exit(process.returncode)
PY
write_lock 4.3.1 ",\"Packages\":{$(package R6 2.5.1),$(package labeling 0.4.2)}"
status_of import import
export RIG_CONCURRENT_INSTALLS=1
status_of sync python3 peak.py peak "${sync_command[@]}"
result peak "$(cat peak)"
EOF

start_case current_versions <<'EOF'
write_lock 4.3.1 ",\"Packages\":{$(package cli 3.6.1)}"
status_of import import
status_of sync sync
status_of install install cli
loads cli
EOF

start_case inconsistent <<'EOF'
write_lock 4.3.1 ",\"Packages\":{$(package ggplot2 3.5.1),$(package rlang 0.4.0)}"
status_of import import
status_of install install ggplot2 rlang
loads ggplot2
EOF

start_case bioconductor <<'EOF'
bioc_lock() {
	printf '{"R":{"Version":"%s","Repositories":[{"Name":"CRAN","URL":"https://p3m.dev/cran/latest"}]},"Bioconductor":{"Version":"%s"},"Packages":{"BiocGenerics":{"Package":"BiocGenerics","Version":"%s","Source":"Bioconductor"},%s}}\n' \
		"$1" "$2" "$3" "$(package generics 0.1.4)" >renv.lock
}
bioc_lock 4.3.1 3.18 0.48.1
status_of old_import import
status_of plain_install install BiocGenerics
status_of install install --with-repos Bioconductor BiocGenerics
loads BiocGenerics

mkdir ../current
cd ../current
release=$(rig repos list --all | grep -oE 'bioconductor\.org/packages/[0-9.]+' | head -n 1 | grep -oE '[0-9.]+$')
version=$(rig pkg info --json --with-repos Bioconductor BiocGenerics | jq -r '.Version // .version')
bioc_lock "${image_r}" "${release}" "${version}"
status_of current_import import
status_of current_sync sync
hosts
EOF

start_case parent_project <<'EOF'
printf '[project]\nname = "other"\nversion = "0.1.0"\ntype = "project"\n\n[dependencies]\npraise = "*"\n' >"${WORKDIR}/repo/rproj.toml"
write_lock 4.3.1 ',"Packages":{}'
status_of empty_import import
status_of empty_sync sync
result installed "$(find "${R_LIBS_USER}" -mindepth 1 -maxdepth 1 -not -name '_*' -not -name '.*' | wc -l | tr -d ' ')"
result other_dependency "$(grep -c praise rproj.toml rproj.lock | grep -vc ':0$')"
mkdir ../no_key
cd ../no_key
write_lock 4.3.1 ''
status_of no_key_import import
EOF

start_case git <<'EOF'
write_lock 4.3.1 ',"Packages":{"praise":{"Package":"praise","Version":"1.0.0","Source":"GitHub","RemoteType":"github","RemoteHost":"api.github.com","RemoteUsername":"gaborcsardi","RemoteRepo":"praise","RemoteRef":"HEAD","RemoteSha":"094469afaf033af00aeb46527970f1db22f4d49d"}}'
status_of import import
result source "$(sed -n 's/^sources = \["\(.*\)"\]$/\1/p' rproj.lock | sort -u)"
status_of sync sync
loads praise
EOF

start_case retry <<'EOF'
write_lock 4.3.1 ",\"Packages\":{$(package cli 3.6.6)}"
status_of first_import import
status_of first_sync sync
second() { mkdir "$1" && cp renv.lock "$1" && (cd "$1" && import && sync); }
status_of second_run second ../second
damage_cache
status_of damaged_run second ../damaged
rm -rf "${RIG_CACHE_DIR}/metadata" "${RIG_CACHE_DIR}/p3m"
status_of cleaned_run second ../cleaned
loads cli
EOF

start_case commands <<'EOF'
status_of info rig pkg info --json cli
status_of info_unknown rig pkg info --json notARealPkgXyz123
# deps-install.sh reads this text to tell an unknown name from a failed lookup.
result unknown_message "$(rig pkg info --json --with-repos Bioconductor notARealPkgXyz123 | jq '.error | startswith("Could not find package")')"
printf 'library(cli)\nDT::datatable(1)\n' >script.R
result scan "$(rig proj scan --json . | jq -r '[.packages[].package] | sort | join(" ")')"
status_of plain_name install cli
status_of double_dash install -- cli
EOF

start_case step_activation <<'EOF'
cd "${WORKDIR}/repo"
write_lock 4.3.1 ",\"Packages\":{$(package cli 3.6.6)}"
mkdir -p renv/library
echo 'source("renv/activate.R")' >.Rprofile
echo '.libPaths("renv/library")' >renv/activate.R
library_first() { Rscript -e 'cat(basename(.libPaths()[1]))'; }
result before "$(library_first)"
status_of deps deps
result after "$(library_first)"
loads cli
EOF

start_case step_repository <<'EOF'
cd "${WORKDIR}/repo"
write_lock 4.3.1 ",\"Packages\":{$(package cli 3.6.6)}"
sed 's#https://p3m.dev/cran/latest#https://cran.example.com#; s#"Repository":"CRAN"#"Repository":"Other"#' renv.lock >other
mv other renv.lock
status_of deps deps
loads cli
EOF

start_case step_damaged <<'EOF'
cd "${WORKDIR}/repo"
write_lock 4.3.1 ",\"Packages\":{$(package cli 3.6.6)}"
damage_cache
status_of deps deps
loads cli
EOF

start_case step_versions <<'EOF'
cd "${WORKDIR}/repo"
write_lock 4.3.1 ",\"Packages\":{$(package praise 0.0.1)}"
status_of deps deps
loads praise
EOF

wait

expect registry import ok "imports a lock file of R 4.3.1"
expect registry sync ok "installs the lock file"
expect registry loads_cli yes "a subdirectory loads the package from the library"
expect registry hosts "https://p3m.dev" "every source is on the Package Manager"

expect current_versions import ok "imports a version that does not build"
expect current_versions sync failed "does not install that version"
expect current_versions install ok "installs the same name at the current version"
expect current_versions loads_cli yes "loads the current version"

expect inconsistent import failed "does not import an inconsistent lock file"
expect inconsistent install ok "installs the same names"
expect inconsistent loads_ggplot2 yes "loads the package"

expect bioconductor old_import failed "does not import an older release"
expect bioconductor plain_install failed "needs the Bioconductor repository"
expect bioconductor install ok "installs the same name from Bioconductor"
expect bioconductor loads_BiocGenerics yes "loads the package"
expect bioconductor current_import ok "imports the current release"
expect bioconductor current_sync ok "installs the current release"
expect bioconductor hosts "https://p3m.dev" "every source is on the Package Manager"

expect parent_project empty_import ok "imports a lock file without packages"
expect parent_project empty_sync ok "installs a lock file without packages"
expect parent_project installed 0 "installs nothing"
expect parent_project other_dependency 0 "ignores the project of the repository"
expect parent_project no_key_import failed "does not import a lock file without the Packages key"

expect git import ok "imports a git package"
expect git source "git+https://github.com/gaborcsardi/praise.git#commit=094469afaf033af00aeb46527970f1db22f4d49d" "the source starts with git+"
expect git sync ok "installs a git package"
expect git loads_praise yes "loads the package"

expect retry first_import ok "first import"
expect retry first_sync ok "first install"
expect retry second_run ok "a second run in a new directory"
expect retry damaged_run failed "a damaged metadata cache stops a run"
expect retry cleaned_run ok "a run after the metadata cache is removed"
expect retry loads_cli yes "loads the package"

expect commands info ok "finds a package"
expect commands info_unknown failed "reports an unknown package"
expect commands unknown_message true "says that it could not find the package"
expect commands scan "DT cli" "finds the packages that the code uses"
expect commands plain_name ok "installs a name"
expect commands double_dash failed "does not accept -- before a name"

expect concurrency import ok "imports the source packages"
expect concurrency sync ok "installs the source packages"
expect concurrency peak 1 "RIG_CONCURRENT_INSTALLS limits rig pkg sync"

expect step_activation before library "the activation of the repository hides the library"
expect step_activation deps ok "the dependency step succeeds"
expect step_activation after r-lib "the activation no longer hides the library"
expect step_activation loads_cli yes "loads the package"

expect step_repository deps ok "the dependency step replaces another repository"
expect step_repository other_versions 0 "installs the locked versions"
expect step_repository loads_cli yes "loads the package"

expect step_damaged deps ok "the dependency step replaces a damaged metadata cache"
expect step_damaged other_versions 0 "installs the locked versions"
expect step_damaged loads_cli yes "loads the package"

expect step_versions deps ok "the dependency step replaces a version that does not exist"
expect step_versions other_versions 1 "says that the versions differ"
expect step_versions loads_praise yes "loads the current version"

if [[ -n "${RIG_IMAGE_KEEP:-}" ]]; then
	mkdir -p "${RIG_IMAGE_KEEP}"
	cp "${WORK}/registry/scratch/rproj.lock" "${RIG_IMAGE_KEEP}/rproj-registry.lock"
	cp "${WORK}/git/scratch/rproj.lock" "${RIG_IMAGE_KEEP}/rproj-git.lock"
fi

finish
