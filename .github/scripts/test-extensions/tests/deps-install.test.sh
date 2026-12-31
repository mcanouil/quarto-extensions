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
case "$1 ${2:-}" in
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
"default "*)
	echo "4.6.2"
	;;
"proj renv")
	cp renv.lock "${STUB_DIR}/imported.lock"
	[[ -z "${STUB_IMPORT_FAILS:-}" ]] || exit 1
	cp "${STUB_LOCK}" rproj.lock
	;;
"pkg sync")
	[[ -z "${STUB_SYNC_FAILS:-}" ]] || exit 1
	;;
esac
STUB
cat >"${WORK}/bin/Rscript" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' ${STUB_INSTALLED}
STUB
cat >"${WORK}/bin/quarto" <<'STUB'
#!/usr/bin/env bash
echo '{"engines":["knitr"]}'
STUB
chmod +x "${WORK}/bin/rig" "${WORK}/bin/Rscript" "${WORK}/bin/quarto"

# The step reads TOML with the Python of the image, which is newer than the
# python3 of some hosts.
for python in python3 python3.14 python3.13 python3.12 python3.11; do
	if "${python}" -c 'import tomllib' 2>/dev/null; then
		ln -s "$(command -v "${python}")" "${WORK}/bin/python3"
		break
	fi
done
if [[ ! -e "${WORK}/bin/python3" ]]; then
	echo "These tests need Python 3.11 or later." >&2
	exit 1
fi

# Run the dependency step on a clone with one document.
# Sets RUN to the directory of the run and RUN_STATUS to the exit status.
# Arguments:
#   $1 - Name of the run
#   $@ - Settings of the stubs: STUB_SCAN, STUB_KNOWN and STUB_INSTALLED are
#        lists of package names, and STUB_OFFLINE makes each lookup fail.
#        STUB_IMPORT_FAILS and STUB_SYNC_FAILS make that command fail, and
#        STUB_LOCK is the rproj.lock that the import writes
run_deps() {
	RUN="${WORK}/$1"
	RUN_STATUS=0
	shift
	mkdir -p "${RUN}/repo" "${RUN}/logs" "${RUN}/r-lib" "${RUN}/rig"
	touch "${RUN}/repo/index.qmd" "${RUN}/rig-calls"
	(
		cd "${RUN}/repo"
		env STUB_SCAN="" STUB_KNOWN="" STUB_INSTALLED="base" \
			STUB_LOCK="${HERE}/fixtures/rproj-registry.lock" "$@" \
			PATH="${WORK}/bin:${PATH}" STUB_DIR="${RUN}" EXT_ID="o/first" \
			LOG_DIR="${RUN}/logs" R_LIBS_USER="${RUN}/r-lib" RIG_CACHE_DIR="${RUN}/rig" \
			bash <"${HERE}/../deps-install.sh"
	) >"${RUN}/log" 2>&1 || RUN_STATUS=$?
}

# Put a renv.lock in the clone of a run that has not started yet.
# Arguments:
#   $1 - Name of the run
#   $2 - Content of the file
lock() {
	mkdir -p "${WORK}/$1/repo"
	printf '%s' "$2" >"${WORK}/$1/repo/renv.lock"
}

# Print the packages of the lock file that the last run imported.
imported() {
	jq -r '.Packages | keys | join(" ")' "${RUN}/imported.lock"
}

# Count the calls of a rig command in the last run.
rig_calls() {
	grep -c "|$1" "${RUN}/rig-calls" || true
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

# A metadata cache that a failed run damaged stops every later run.
mkdir -p "${WORK}/damaged/rig/metadata" "${WORK}/damaged/rig/p3m" "${WORK}/damaged/rig/packages"
run_deps damaged STUB_SCAN="cli" STUB_KNOWN="cli"
check 'the step starts without old metadata' '0 packages' "${RUN_STATUS} $(ls "${RUN}/rig")"

LOCK='{
	"R": {"Version": "4.3.1", "Repositories": [
		{"Name": "CRAN", "URL": "https://cran.example.com"},
		{"Name": "Other", "URL": "https://other.example.com"}
	]},
	"Bioconductor": {"Version": "3.18"},
	"Packages": {
		"cli": {"Package": "cli", "Version": "3.6.6", "Source": "Repository", "Repository": "Other"},
		"rlang": {"Package": "rlang", "Version": "1.1.0", "Source": " repo sitory\n", "Repository": "CRAN"},
		"BiocGenerics": {"Package": "BiocGenerics", "Version": "0.48.1", "Source": "Bioconductor"},
		"mine": {"Package": "mine", "Version": "0.1.0", "Source": "Local"},
		"odd": {"Package": "odd", "Version": "0.1.0", "Source": "Unknown"},
		"stored": {"Package": "stored", "Version": "0.1.0", "Source": "Cellar"},
		"bare": {"Package": "bare", "Version": "0.1.0"},
		"hub": {"Package": "hub", "Version": "0.1.0", "Source": "GitHub"},
		"web": {"Package": "web", "Version": "0.1.0", "Source": "URL"}
	}
}'
NAMES="BiocGenerics cli rlang"

lock locked "${LOCK}"
mkdir -p "${WORK}/locked/repo/renv"
echo 'stop("active")' >"${WORK}/locked/repo/renv/activate.R"
run_deps locked
check 'the lock file is installed into the library' "0 1" \
	"${RUN_STATUS} $(rig_calls "pkg sync rproj.lock --no-install-r --no-sysreqs --library ${RUN}/r-lib\$")"
check 'the import uses the R version of the image' '1' "$(rig_calls 'proj renv import -r 4.6.2$')"
check 'the import runs outside the clone' '0' "$(grep -c "^${RUN}/repo.*|\(proj renv\|pkg sync\)" "${RUN}/rig-calls" || true)"
check 'every repository of the copy is the public one' \
	'[{"Name":"CRAN","URL":"https://p3m.dev/cran/latest"}] ["CRAN"]' \
	"$(jq -c '.R.Repositories, ([.Packages[] | .Repository // empty] | unique)' "${RUN}/imported.lock" | paste -sd ' ' -)"
check 'the lock file of the clone is unchanged' "${LOCK}" "$(cat "${RUN}/repo/renv.lock")"
check 'only repository and Bioconductor packages stay' "${NAMES}" "$(imported)"
check 'each source has its usual name' 'Bioconductor Repository' \
	"$(jq -r '[.Packages[].Source] | unique | join(" ")' "${RUN}/imported.lock")"
check 'the Bioconductor release stays' '3.18' "$(jq -r '.Bioconductor.Version' "${RUN}/imported.lock")"
check 'each removed package is logged' 'bare hub mine odd stored web' \
	"$(sed -n 's/^Leaving out R package "\([^ ]*\)" .*/\1/p' "${RUN}/logs/stdout.log" | sort | paste -sd ' ' -)"
check 'the renv activation is emptied' '0' "$(wc -c <"${RUN}/repo/renv/activate.R" | tr -d ' ')"
check 'no package is installed by name' '' "$(installed)"

lock allowlisted "${LOCK}"
run_deps allowlisted ALLOWLISTED=true STUB_LOCK="${HERE}/fixtures/rproj-git.lock"
check 'an allowlisted entry keeps git and URL packages' "${NAMES/cli/cli hub} web" "$(imported)"
check 'an allowlisted entry installs from another host' '0 1' "${RUN_STATUS} $(rig_calls 'pkg sync')"

lock no-packages '{"R": {"Version": "4.3.1"}}'
run_deps no-packages
check 'a lock file with no Packages key gets one' '0 {}' \
	"${RUN_STATUS} $(jq -c '.Packages' "${RUN}/imported.lock")"

lock unreadable '{"R": '
run_deps unreadable
check 'an unreadable lock file stops the step' '1 0' "${RUN_STATUS} $(rig_calls 'proj renv')"

lock other-host "${LOCK}"
run_deps other-host STUB_LOCK="${HERE}/fixtures/rproj-git.lock" STUB_KNOWN="${NAMES}"
check 'a source on another host stops the step' '1 0 ' "${RUN_STATUS} $(rig_calls 'pkg sync') $(installed)"

# Each file is a rproj.lock whose sources the check cannot accept.
lock_number=0
for text in \
	'[[targets]]\n[[targets.packages]]\npackage = "cli"' \
	'[[targets]]\n[[targets.packages]]\npackage = "cli"\nsources = []' \
	'[[targets]]\n[[targets.packages]]\npackage = "cli"\nsources = ["https://p3m.dev/a", "https://p3m.dev.example.com/b"]' \
	'version = 8' \
	'not toml'; do
	lock_number=$((lock_number + 1))
	printf '%b\n' "${text}" >"${WORK}/refused-${lock_number}.lock"
	lock "refused-${lock_number}" "${LOCK}"
	run_deps "refused-${lock_number}" STUB_LOCK="${WORK}/refused-${lock_number}.lock" STUB_KNOWN="${NAMES}"
	check "a lock file without a valid source stops the step (${lock_number})" '1 0 ' \
		"${RUN_STATUS} $(rig_calls 'pkg sync') $(installed)"
done

for command in IMPORT SYNC; do
	name="failed-${command}"
	lock "${name}" "${LOCK}"
	run_deps "${name}" "STUB_${command}_FAILS=1" STUB_KNOWN="${NAMES} hub mine web"
	check "a failed ${command} installs by name" "0 cli rlang BiocGenerics" "${RUN_STATUS} $(installed)"
	check "a failed ${command} is in the log" '1' \
		"$(grep -cxF 'R package versions differ from renv.lock for o/first.' "${RUN}/logs/stdout.log" || true)"
done

lock failed-both "${LOCK}"
run_deps failed-both STUB_IMPORT_FAILS=1 STUB_OFFLINE=1
check 'a failed install by name stops the step' '1' "${RUN_STATUS}"

# Print the documents whose engine the step reads, for a clone with the given
# files.
inspected() {
	local dir="${WORK}/inspected" file
	rm -rf "${dir}"
	mkdir -p "${dir}/bin" "${dir}/repo" "${dir}/logs" "${dir}/rig"
	cat >"${dir}/bin/quarto" <<-'STUB'
		#!/usr/bin/env bash
		echo "$2" >>"${INSPECT_LOG}"
		echo '{"engines":["markdown"]}'
	STUB
	chmod +x "${dir}/bin/quarto"
	for file in "$@"; do
		mkdir -p "$(dirname "${dir}/repo/${file}")"
		touch "${dir}/repo/${file}"
	done
	(
		cd "${dir}/repo"
		PATH="${dir}/bin:${WORK}/bin:${PATH}" INSPECT_LOG="${dir}/calls" STUB_DIR="${dir}" EXT_ID=o/a \
			LOG_DIR="${dir}/logs" R_LIBS_USER="${dir}/lib" RIG_CACHE_DIR="${dir}/rig" \
			bash "${HERE}/../deps-install.sh"
	) >&2
	sort "${dir}/calls" | paste -sd ' ' -
}
check 'only a document that is rendered gives its engine' './example.qmd' \
	"$(inspected example.qmd tests/a.qmd docs/index.qmd _extensions/demo/template.qmd)"
check 'tests/ gives its engine when there is nothing else' './tests/a.qmd' \
	"$(inspected tests/a.qmd docs/index.qmd)"
check 'docs/ gives its engine when there is nothing else' './docs/index.qmd' "$(inspected docs/index.qmd)"
check 'a project gives its engines at once' '.' "$(inspected _quarto.yml index.qmd tests/a.qmd)"

finish
