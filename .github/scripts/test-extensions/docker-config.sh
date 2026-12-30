#!/usr/bin/env bash
# Shared Docker configuration for test-extensions scripts.
# Source this file; do not execute it directly.

# shellcheck disable=SC2034
DOCKER_USER="$(id -u):$(id -g)"
# shellcheck disable=SC2034
DOCKER_SECURITY_OPTS=(
	--cap-drop=ALL
	--security-opt=no-new-privileges:true
	--pids-limit=512
	--memory=3g
	--cpus=2
	--tmpfs /tmp:rw,exec,nosuid,size=512m
	--tmpfs /var/tmp:rw,noexec,nosuid,size=128m
)

# Run a named container with a time limit, and remove it when the run ends.
# Stopping the client on a timeout does not stop the container.
# Returns the exit status of the run, 124 on a timeout.
# Arguments:
#   $1 - Container name
#   $2 - Time limit in seconds
#   $@ - Arguments of docker run
run_container() {
	local name="$1" time_limit="$2" status=0
	shift 2
	timeout --kill-after=30 "${time_limit}" \
		docker run --rm --name "${name}" "$@" || status=$?
	docker rm -f "${name}" >/dev/null 2>&1 || true
	return "${status}"
}

# Remove a tree that a container could write to. Never fails, and never
# follows a symlink.
# Arguments:
#   $1 - Path
remove_tree() {
	local path="$1"
	if [[ -L "${path}" ]]; then
		rm -f "${path}" || true
	else
		chmod -R u+rwX "${path}" 2>/dev/null || true
		rm -rf "${path}" || true
	fi
	if [[ -e "${path}" ]] || [[ -L "${path}" ]]; then
		echo "::warning::Could not remove ${path}."
	fi
}
