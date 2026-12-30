#!/usr/bin/env bash
# Tests for the R packages of the dependency step. Run directly:
# tests/deps-install.test.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=SCRIPTDIR/../../quarto-wizard/tests/helpers.sh
source "${HERE}/../../quarto-wizard/tests/helpers.sh"

WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "${WORK}"' EXIT

mkdir -p "${WORK}/bin"
cat >"${WORK}/bin/rig" <<'STUB'
#!/usr/bin/env bash
printf '%s|%s\n' "${PWD}" "$*" >>"${STUB_DIR}/rig-calls"
case "$1 $2" in
"proj scan")
	jq -cn '{packages: [$ARGS.positional[] | {package: .}]}' --args -- ${STUB_SCAN}
	;;
"pkg info")
	name="${!#}"
	if [[ -n "${STUB_OFFLINE:-}" ]]; then
		echo '{"causes":[],"error":"All download URLs failed"}'
		exit 1
	fi
	if [[ " ${STUB_KNOWN} " != *" ${name} "* ]]; then
		jq -cn --arg name "${name}" \
			'{causes: [], error: "Could not find package '\''\($name)'\'' in the package repositories."}'
		exit 1
	fi
	jq -cn --arg name "${name}" '{Package: $name}'
	;;
esac
STUB
cat >"${WORK}/bin/Rscript" <<'STUB'
#!/usr/bin/env bash
printf '%s|%s\n' "${PWD}" "$*" >>"${STUB_DIR}/rscript-calls"
printf '%s\n' ${STUB_INSTALLED}
STUB
cat >"${WORK}/bin/quarto" <<'STUB'
#!/usr/bin/env bash
printf '%s|%s\n' "${PWD}" "$*" >>"${STUB_DIR}/quarto-calls"
echo '{"engines":["knitr"]}'
STUB
chmod +x "${WORK}/bin/rig" "${WORK}/bin/Rscript" "${WORK}/bin/quarto"

# Run the dependency step on a clone with one document.
# Sets RUN to the directory of the run and RUN_STATUS to the exit status.
# Arguments:
#   $1 - Name of the run
#   $@ - Settings of the stubs: STUB_SCAN, STUB_KNOWN and STUB_INSTALLED are
#        lists of package names, and STUB_OFFLINE makes each lookup fail
run_deps() {
	RUN="${WORK}/$1"
	RUN_STATUS=0
	shift
	mkdir -p "${RUN}/repo" "${RUN}/logs" "${RUN}/r-lib"
	touch "${RUN}/repo/index.qmd" "${RUN}/rig-calls"
	(
		cd "${RUN}/repo"
		env STUB_SCAN="" STUB_KNOWN="" STUB_INSTALLED="base" "$@" \
			PATH="${WORK}/bin:${PATH}" STUB_DIR="${RUN}" EXT_ID="o/first" \
			LOG_DIR="${RUN}/logs" R_LIBS_USER="${RUN}/r-lib" \
			bash <"${HERE}/../deps-install.sh"
	) >"${RUN}/log" 2>&1 || RUN_STATUS=$?
}

# Print the names that rig was told to install in the last run.
installed() {
	sed -n "s#^.*|pkg install .*--library ${RUN}/r-lib ##p" "${RUN}/rig-calls"
}

run_deps missing STUB_SCAN="cli praise knitr" STUB_KNOWN="cli praise knitr" STUB_INSTALLED="base knitr"
check 'only missing packages are installed' '0 cli praise' "${RUN_STATUS} $(installed)"
check 'the scan runs in the clone' "${RUN}/repo|proj scan --json ." "$(grep 'proj scan' "${RUN}/rig-calls")"
check 'system packages are not installed' '1' "$(grep -c 'pkg install .*--no-sysreqs' "${RUN}/rig-calls" || true)"

run_deps unknown STUB_SCAN="cli notReal" STUB_KNOWN="cli"
check 'an unknown name is left out' '0 cli' "${RUN_STATUS} $(installed)"
check 'an unknown name gives a warning' '1' \
	"$(grep -cxF 'No repository has R package notReal.' "${RUN}/logs/stdout.log" || true)"

run_deps only-unknown STUB_SCAN="notReal"
check 'only unknown names succeed without an install' '0 ' "${RUN_STATUS} $(installed)"

run_deps slash STUB_SCAN="cli owner/repo --help" STUB_KNOWN="cli owner/repo --help"
check 'a valid name beside an invalid one is installed' '0 cli' "${RUN_STATUS} $(installed)"
check 'a name with a slash never reaches rig' '0' "$(grep -c 'owner/repo' "${RUN}/rig-calls" || true)"
check 'a name that looks like an option never reaches rig' '0' "$(grep -c -e '--help' "${RUN}/rig-calls" || true)"

run_deps none
check 'no package at all succeeds without an install' '0 1' \
	"${RUN_STATUS} $(wc -l <"${RUN}/rig-calls" | tr -d ' ')"

run_deps offline STUB_SCAN="cli" STUB_KNOWN="cli" STUB_OFFLINE=1
check 'a failed lookup stops the step' '1 ' "${RUN_STATUS} $(installed)"

finish
