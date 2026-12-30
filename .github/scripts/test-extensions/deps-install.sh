#!/usr/bin/env bash
set -euo pipefail

# Install extension dependencies inside the render container.
# Executed via stdin by render-extensions.sh (docker run ... bash < deps-install.sh).
# Inputs (env): EXT_ID, LOG_DIR, R_LIBS_USER, RIG_CACHE_DIR, ALLOWLISTED (default false)
# Inputs (cwd): render_dir contents (lock files, qmd files)

detect_engines() {
	local engines=""
	if [[ -f _quarto.yml ]] || [[ -f _quarto.yaml ]]; then
		engines=$(quarto inspect . 2>/dev/null | jq -r '.engines[]?' 2>/dev/null) || engines=""
	fi
	if [[ -z "${engines}" ]]; then
		while IFS= read -r -d '' qmd; do
			local file_engines
			file_engines=$(quarto inspect "${qmd}" 2>/dev/null | jq -r '.engines[]?' 2>/dev/null) || true
			if [[ -n "${file_engines}" ]]; then
				engines=$(printf '%s\n%s' "${engines}" "${file_engines}")
			fi
		done < <(find . -name '*.qmd' -not -path './_extensions/*' -print0 2>/dev/null)
		engines=$(echo "${engines}" | sort -u | sed '/^$/d')
	fi
	echo "${engines}"
}

engines=$(detect_engines)

IMAGE_VENV="${IMAGE_VENV:-/home/vscode/.venv}"

# Packages the image venv ships, published by the image itself so the two
# cannot drift. render-inner.sh shares the image copies only when the two
# Python versions match, so ensure_image_baseline replaces what a mismatch
# withdraws. The default covers an image built before that variable existed.
read -ra image_baseline <<<"${IMAGE_BASELINE:-jupyter papermill matplotlib shinylive black}"

# The jupyter distribution is a metapackage that imports nothing, so probe the
# modules the render actually needs from it.
baseline_modules() {
	if [[ "$1" == "jupyter" ]]; then
		echo "ipykernel, nbclient, nbformat"
	else
		echo "$1"
	fi
}

# A repository declares its Python version through .python-version or through
# requires-python. uv only warns when an explicit version contradicts such a
# declaration, and builds the environment anyway, so the flag must not be
# passed here: the repository's own version is the one under test.
declares_python_version() {
	if [[ -f .python-version ]]; then
		return 0
	fi
	if [[ -f pyproject.toml ]] && grep -Eq '^[[:space:]]*requires-python[[:space:]]*=' pyproject.toml; then
		return 0
	fi
	return 1
}

# Create the project venv. uv picks the newest interpreter it can find when the
# repository declares none, which leaves the image packages unshareable for no
# reason, so build those environments on the image version instead.
create_project_venv() {
	if [[ -n "${HARNESS_PYTHON:-}" ]] && ! declares_python_version; then
		if uv venv --clear --python "${HARNESS_PYTHON}" >>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log"; then
			return 0
		fi
		# The repository asked for nothing, so any interpreter will do: a
		# missing image version must not fail the install.
		echo "Python ${HARNESS_PYTHON} is unavailable for ${EXT_ID}; letting uv resolve the version." >>"${LOG_DIR}/stdout.log"
	fi
	uv venv --clear >>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log" || {
		echo "uv venv failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
		exit 1
	}
}

# Install the image baseline packages the project venv lacks, so a repository
# on another Python version keeps the packages the share used to provide.
# Packages the repository installed itself are left untouched.
ensure_image_baseline() {
	local venv_tag package
	local missing=()
	venv_tag=$(python3 -c 'import sys; print("python%d.%d" % sys.version_info[:2])')
	if [[ -d "${IMAGE_VENV}/lib/${venv_tag}/site-packages" ]]; then
		return 0
	fi
	if ! grep -qx "jupyter" <<<"${engines}"; then
		return 0
	fi
	for package in "${image_baseline[@]}"; do
		if ! python3 -c "import $(baseline_modules "${package}")" 2>/dev/null; then
			missing+=("${package}")
		fi
	done
	if [[ ${#missing[@]} -eq 0 ]]; then
		return 0
	fi
	echo "Project venv Python (${venv_tag}) differs from the image venv for ${EXT_ID}; installing ${missing[*]}." >>"${LOG_DIR}/stdout.log"
	uv pip install "${missing[@]}" >>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log" || {
		echo "Image baseline install failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
		exit 1
	}
}

# Install the R packages that the image and the library of the entry lack, at
# their current versions. rig has no "--" to end its options, so the check of
# each name is what keeps a name from being read as an option or a git source.
# Arguments:
#   $@ - Package names
install_packages() {
	local installed name info
	local missing=()
	# --vanilla: the .Rprofile of a repository can hide the installed packages.
	installed=$(Rscript --vanilla -e 'writeLines(rownames(installed.packages()))' 2>>"${LOG_DIR}/stderr.log") || return 1
	for name in "$@"; do
		if [[ ! "${name}" =~ ^[A-Za-z][A-Za-z0-9.]*$ ]]; then
			printf 'Ignoring an invalid R package name: %q.\n' "${name}" >>"${LOG_DIR}/stdout.log"
			continue
		fi
		if grep -qxF -e "${name}" <<<"${installed}"; then
			continue
		fi
		if info=$(rig pkg info --json --with-repos Bioconductor "${name}" 2>>"${LOG_DIR}/stderr.log"); then
			missing+=("${name}")
		elif jq -e '.error | startswith("Could not find package")' <<<"${info}" >/dev/null 2>&1; then
			echo "No repository has R package ${name}." >>"${LOG_DIR}/stdout.log"
		else
			echo "Could not look up R package ${name}." >>"${LOG_DIR}/stderr.log"
			return 1
		fi
	done
	if [[ ${#missing[@]} -eq 0 ]]; then
		echo "No additional R packages to install." >>"${LOG_DIR}/stdout.log"
		return 0
	fi
	echo "Installing R packages: ${missing[*]}" >>"${LOG_DIR}/stdout.log"
	rig pkg install --no-sysreqs --with-repos Bioconductor --library "${R_LIBS_USER}" "${missing[@]}" \
		>>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log"
}

# Copy a renv.lock with the public repository in place of its own, and only
# with packages that come from a repository or from Bioconductor. rig installs
# a package of any other source by its name, which can be another package.
# An allowlisted entry also keeps its git and URL packages.
# Arguments:
#   $1 - Path of the renv.lock
#   $2 - Path of the copy
clean_lock() {
	local kept='{"repository": "Repository", "bioconductor": "Bioconductor"}'
	if [[ "${ALLOWLISTED:-false}" == "true" ]]; then
		kept='{"repository": "Repository", "bioconductor": "Bioconductor", "git": "git",
			"github": "GitHub", "gitlab": "GitLab", "bitbucket": "Bitbucket", "url": "URL"}'
	fi
	jq --argjson kept "${kept}" '
		def source: $kept[(.Source // "") | gsub("\\s"; "") | ascii_downcase];
		.R.Repositories = [{Name: "CRAN", URL: "https://p3m.dev/cran/latest"}]
		| .Packages = ((.Packages // {})
			| with_entries(select(.value | source)
				| .value.Source = (.value | source)
				| if .value.Source == "Repository" then .value.Repository = "CRAN" else . end))
	' "$1" >"$2" 2>>"${LOG_DIR}/stderr.log" || return 1
	jq -r --slurpfile copy "$2" '
		(.Packages // {}) | to_entries[] | select(.key | in($copy[0].Packages) | not)
		| "Leaving out R package \(.key | @json) of source \(.value.Source | @json)."
	' "$1" >>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log"
}

# Check that every package of a rproj.lock comes from an allowed host. rig can
# add packages that renv.lock does not name, so the check reads its result.
# Arguments:
#   $1 - Path of the rproj.lock
check_lock() {
	if [[ "${ALLOWLISTED:-false}" == "true" ]]; then
		return 0
	fi
	python3 -I -c '
import sys, tomllib

HOSTS = ("https://p3m.dev/", "https://cloud.r-project.org/")

with open(sys.argv[1], "rb") as file:
    lock = tomllib.load(file)
for target in lock["targets"]:
    for package in target["packages"]:
        sources = package.get("sources")
        if not sources or not all(source.startswith(HOSTS) for source in sources):
            name = package.get("package")
            sys.exit(f"R package {name!r} has a source that is not allowed: {sources!r}.")
' "$1" 2>>"${LOG_DIR}/stderr.log"
}

# Install the packages of renv.lock. rig runs in a scratch directory, so that
# no file of the repository can change the project that it installs.
install_from_lock() {
	local clone="${PWD}" scratch names name
	local packages=()
	scratch=$(mktemp -d) || return 1
	clean_lock "${clone}/renv.lock" "${scratch}/renv.lock" || return 1
	cd "${scratch}" || return 1
	if rig proj renv import -r "$(rig default)" >>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log"; then
		check_lock rproj.lock || return 1
		if rig pkg sync rproj.lock --no-install-r --no-sysreqs --library "${R_LIBS_USER}" \
			>>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log"; then
			cd "${clone}" || return 1
			return 0
		fi
	fi
	cd "${clone}" || return 1
	echo "R package versions differ from renv.lock for ${EXT_ID}." >>"${LOG_DIR}/stdout.log"
	names=$(jq -r '.Packages | to_entries[]
		| select(.value.Source == "Repository" or .value.Source == "Bioconductor") | .key' "${scratch}/renv.lock") || return 1
	while IFS= read -r name; do
		if [[ -n "${name}" ]]; then
			packages+=("${name}")
		fi
	done <<<"${names}"
	install_packages ${packages[@]+"${packages[@]}"}
}

# A documentation website under docs/ is a separate project that documents the
# extension rather than exercising it, and render-inner.sh keeps it out of the
# render surface. Its dependencies are therefore not needed, unless the
# repository holds nothing else.
qmd_list=$(mktemp)
trap 'rm -f "${qmd_list}"' EXIT
find . -type f -name '*.qmd' -not -path './_extensions/*' -not -path './docs/*' -print0 >"${qmd_list}"
if [[ ! -s "${qmd_list}" ]]; then
	find . -type f -name '*.qmd' -not -path './_extensions/*' -print0 >"${qmd_list}"
fi

# This step runs again after a failure, and rig cannot repair metadata that a
# failed run left incomplete.
rm -rf "${RIG_CACHE_DIR:?}/metadata" "${RIG_CACHE_DIR}/p3m"

# Install the R packages of renv.lock, or detect them when there is none. This
# runs before a project venv is active, because check_lock needs the Python of
# the image.
if [[ -f renv.lock ]]; then
	echo "Installing R dependencies from renv.lock for ${EXT_ID}." >>"${LOG_DIR}/stdout.log"
	install_from_lock || {
		echo "R dependency install from renv.lock failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
		exit 1
	}
else
	if grep -qx "knitr" <<<"${engines}"; then
		echo "Auto-detecting R dependencies for ${EXT_ID} (knitr engine, no renv.lock)." >>"${LOG_DIR}/stdout.log"
		scan=$(rig proj scan --json . 2>>"${LOG_DIR}/stderr.log" | jq -r '.packages[].package') || {
			echo "R dependency detection failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
			exit 1
		}
		names=()
		while IFS= read -r name; do
			if [[ -n "${name}" ]]; then
				names+=("${name}")
			fi
		done <<<"${scan}"
		install_packages ${names[@]+"${names[@]}"} || {
			echo "Auto-detect R dependency install failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
			exit 1
		}
	fi
fi

# The renv activation of the repository replaces the library paths, which
# hides the packages that this step installed.
if [[ -f renv/activate.R ]] || [[ -L renv/activate.R ]]; then
	rm -f renv/activate.R
	touch renv/activate.R
fi

# Auto-detect Python dependencies when no uv.lock/requirements.txt is present
if [[ ! -f uv.lock ]] && [[ ! -f requirements.txt ]]; then
	if grep -qx "jupyter" <<<"${engines}"; then
		has_python=false
		while IFS= read -r -d '' qmd; do
			if grep -qP '^\s*```\{python' "${qmd}" 2>/dev/null; then
				has_python=true
				break
			fi
		done <"${qmd_list}"

		if [[ "${has_python}" == "true" ]]; then
			echo "Auto-detecting Python dependencies for ${EXT_ID} (jupyter engine, no lock file)." >>"${LOG_DIR}/stdout.log"
			create_project_venv
			# shellcheck disable=SC1091 # created at runtime by uv venv
			source .venv/bin/activate

			deps=$(xargs -0 python3 -c '
import sys, ast, re
from pathlib import Path

# Modules whose distribution name on PyPI differs from the import name.
DISTRIBUTIONS = {
    "Bio": "biopython",
    "IPython": "ipython",
    "OpenSSL": "pyopenssl",
    "PIL": "pillow",
    "attr": "attrs",
    "bs4": "beautifulsoup4",
    "cv2": "opencv-python",
    "dateutil": "python-dateutil",
    "docx": "python-docx",
    "fitz": "pymupdf",
    "git": "gitpython",
    "mpl_toolkits": "matplotlib",
    "pptx": "python-pptx",
    "serial": "pyserial",
    "skimage": "scikit-image",
    "sklearn": "scikit-learn",
    "yaml": "pyyaml",
    "zmq": "pyzmq",
}

stdlib = set(sys.stdlib_module_names) if hasattr(sys, "stdlib_module_names") else set()
imports = set()
chunk_re = re.compile(r"^\s*```\{python[^}]*\}\s*$")
end_re = re.compile(r"^\s*```\s*$")


def local_modules(directory):
    names = set()
    for entry in directory.iterdir():
        if entry.name == "_extensions":
            continue
        if entry.is_file() and entry.suffix == ".py":
            names.add(entry.stem)
        elif entry.is_dir() and (entry / "__init__.py").is_file():
            names.add(entry.name)
    return names


directories = {Path(".")} | {Path(path).parent for path in sys.argv[1:]}
local = set().union(*(local_modules(directory) for directory in directories))

for path in sys.argv[1:]:
    in_chunk = False
    lines = []
    with open(path) as f:
        for line in f:
            if not in_chunk and chunk_re.match(line):
                in_chunk = True
                lines = []
            elif in_chunk and end_re.match(line):
                in_chunk = False
                source = "\n".join(lines)
                try:
                    tree = ast.parse(source)
                    for node in ast.walk(tree):
                        if isinstance(node, ast.Import):
                            for alias in node.names:
                                imports.add(alias.name.split(".")[0])
                        elif isinstance(node, ast.ImportFrom):
                            if node.level == 0 and node.module:
                                imports.add(node.module.split(".")[0])
                except SyntaxError:
                    pass
                lines = []
            elif in_chunk:
                lines.append(line.rstrip())

third_party = imports - stdlib - local - {"__future__"}
for pkg in sorted({DISTRIBUTIONS.get(name, name) for name in third_party}):
    print(pkg)
' <"${qmd_list}" 2>>"${LOG_DIR}/stderr.log") || {
				echo "Python dependency detection failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
				exit 1
			}

			if [[ -n "${deps}" ]]; then
				echo "Installing Python packages: ${deps//$'\n'/, }" >>"${LOG_DIR}/stdout.log"
				echo "${deps}" | xargs uv pip install -- \
					>>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log" || {
					echo "Auto-detect Python dependency install failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
					exit 1
				}
			else
				echo "No additional Python packages to install." >>"${LOG_DIR}/stdout.log"
			fi
			ensure_image_baseline
		fi
	fi
fi

# Auto-detect Julia dependencies when no Project.toml is present
if [[ ! -f Project.toml ]] && [[ ! -f JuliaProject.toml ]]; then
	if grep -qx "jupyter" <<<"${engines}"; then
		has_julia=false
		while IFS= read -r -d '' qmd; do
			if grep -qP '^\s*```\{julia' "${qmd}" 2>/dev/null; then
				has_julia=true
				break
			fi
		done <"${qmd_list}"

		if [[ "${has_julia}" == "true" ]]; then
			echo "Auto-detecting Julia dependencies for ${EXT_ID} (jupyter engine, no Project.toml)." >>"${LOG_DIR}/stdout.log"

			deps=$(
				xargs -0 grep -hP '^\s*(using|import)\s+' <"${qmd_list}" 2>/dev/null |
					sed -E 's/^\s*(using|import)\s+//' |
					sed -E 's/:.*//' |
					tr ',' '\n' |
					sed -E 's/^\s+//; s/\s+$//; s/[.].*//' |
					grep -E '^[A-Za-z][A-Za-z0-9_]*$' |
					sort -u |
					grep -vxF -e Base -e Core -e Main -e Pkg \
						-e InteractiveUtils -e LinearAlgebra -e Random \
						-e Statistics -e Dates -e Printf -e Markdown \
						-e Test -e Logging -e REPL -e Sockets -e UUIDs \
						-e Distributed -e SharedArrays -e SparseArrays \
						-e DelimitedFiles -e Serialization -e Libdl \
						-e Mmap -e Profile -e FileWatching -e Unicode \
						-e TOML -e Downloads -e LazyArtifacts -e Artifacts \
						-e SHA -e NetworkOptions -e StyledStrings
			) || deps=""

			if [[ -n "${deps}" ]]; then
				echo "Installing Julia packages: ${deps//$'\n'/, }" >>"${LOG_DIR}/stdout.log"
				pkg_list=$(echo "${deps}" | sed "s/.*/\"&\"/" | paste -sd ',' -)
				julia --project=. -e 'using Pkg; Pkg.add(['"${pkg_list}"'])' \
					>>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log" || {
					echo "Auto-detect Julia dependency install failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
					exit 1
				}
			else
				echo "No additional Julia packages to install." >>"${LOG_DIR}/stdout.log"
			fi
		fi
	fi
fi

if [[ -f uv.lock ]] || [[ -f requirements.txt ]]; then
	echo "Installing Python dependencies for ${EXT_ID}." >>"${LOG_DIR}/stdout.log"
	create_project_venv
	# shellcheck disable=SC1091 # created at runtime by uv venv
	source .venv/bin/activate
	if [[ -f uv.lock ]]; then
		uv sync >>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log" || {
			echo "uv sync failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
			exit 1
		}
	elif [[ -f requirements.txt ]]; then
		uv pip install -r requirements.txt >>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log" || {
			echo "uv pip install failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
			exit 1
		}
	fi
	ensure_image_baseline
fi
if [[ -f Project.toml ]] || [[ -f JuliaProject.toml ]]; then
	echo "Installing Julia dependencies from Project.toml for ${EXT_ID}." >>"${LOG_DIR}/stdout.log"
	julia --project=. -e 'using Pkg; Pkg.instantiate()' \
		>>"${LOG_DIR}/stdout.log" 2>>"${LOG_DIR}/stderr.log" || {
		echo "Julia Pkg.instantiate failed for ${EXT_ID}." >>"${LOG_DIR}/stderr.log"
		exit 1
	}
fi
