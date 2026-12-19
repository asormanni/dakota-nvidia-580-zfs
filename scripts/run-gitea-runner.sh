#!/usr/bin/env bash
# Pulls the latest Gitea act_runner image and runs it inside an
# unprivileged (rootless) Podman container — no --privileged flag.
#
# Usage:
#   # First run (registers the runner and saves state in the volume):
#   GITEA_INSTANCE_URL="https://git.example.com" \
#   GITEA_RUNNER_REGISTRATION_TOKEN="<token>" \
#   ./scripts/run-gitea-runner.sh
#
#   # Subsequent runs (pulls latest image and restarts reusing state):
#   ./scripts/run-gitea-runner.sh
#
# Optional environment variables:
#   RUNNER_IMAGE         Default: docker.io/gitea/act_runner:latest
#   CONTAINER_NAME       Default: gitea-act-runner
#   DATA_VOLUME          Default: gitea-runner-data
#   GITEA_RUNNER_NAME    Default: $(hostname -s)-podman
#   GITEA_RUNNER_LABELS  Default: ubuntu-24.04:docker://catthehacker/ubuntu:act-24.04
#   PODMAN_SOCKET        Default: /run/user/$(id -u)/podman/podman.sock
#   DETACH               Default: 1 (set to 0 to run in the foreground)
#
# Note: on rootless Podman, job containers are spawned via the user
# Podman socket. Enable it once with:
#   systemctl --user enable --now podman.socket
set -euo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
fi

command -v podman >/dev/null 2>&1 || {
    echo "ERROR: podman not found in PATH." >&2
    exit 1
}

runner_image="${RUNNER_IMAGE:-docker.io/gitea/act_runner:latest}"
container_name="${CONTAINER_NAME:-gitea-act-runner}"
data_volume="${DATA_VOLUME:-gitea-runner-data}"
runner_name="${GITEA_RUNNER_NAME:-$(hostname -s)-podman}"
runner_labels="${GITEA_RUNNER_LABELS:-ubuntu-24.04:docker://catthehacker/ubuntu:act-24.04}"
podman_socket="${PODMAN_SOCKET:-/run/user/$(id -u)/podman/podman.sock}"
detach="${DETACH:-1}"

echo "==> Pulling ${runner_image}..."
podman pull "${runner_image}"

# Ensure persistent volume exists (or check host directory if a path is given).
if [[ "${data_volume}" == /* ]]; then
    mkdir -p "${data_volume}"
    volume_mount="${data_volume}:/data:Z"
else
    podman volume exists "${data_volume}" >/dev/null 2>&1 || podman volume create "${data_volume}" >/dev/null
    volume_mount="${data_volume}:/data"
fi

# Check whether the runner is already registered in /data/.runner.
is_registered=0
if podman run --rm --userns=keep-id -v "${volume_mount}" --entrypoint /bin/sh "${runner_image}" -c 'test -s /data/.runner' >/dev/null 2>&1; then
    is_registered=1
fi

env_args=(
    -e "HOME=/data"
    -e "XDG_CACHE_HOME=/data/.cache"
    -e "GITEA_RUNNER_NAME=${runner_name}"
    -e "GITEA_RUNNER_LABELS=${runner_labels}"
)

if [ "${is_registered}" -eq 0 ]; then
    if [ -z "${GITEA_INSTANCE_URL:-}" ] || [ -z "${GITEA_RUNNER_REGISTRATION_TOKEN:-}" ]; then
        echo "ERROR: runner is not registered yet in '${data_volume}'." >&2
        echo "Set GITEA_INSTANCE_URL and GITEA_RUNNER_REGISTRATION_TOKEN and re-run." >&2
        exit 1
    fi
    env_args+=(
        -e "GITEA_INSTANCE_URL=${GITEA_INSTANCE_URL}"
        -e "GITEA_RUNNER_REGISTRATION_TOKEN=${GITEA_RUNNER_REGISTRATION_TOKEN}"
    )
fi

socket_args=()
if [ -S "${podman_socket}" ]; then
    # label=disable only relaxes SELinux MCS labeling so the rootless
    # container can talk to the user's Podman socket without --privileged.
    socket_args+=(
        --security-opt label=disable
        -v "${podman_socket}:/var/run/docker.sock"
        -e "DOCKER_HOST=unix:///var/run/docker.sock"
    )
else
    echo "WARNING: Podman socket not found at ${podman_socket}." >&2
    echo "         Enable it with: systemctl --user enable --now podman.socket" >&2
    echo "         Continuing without a container socket (only :host labels will run)." >&2
fi

if podman container exists "${container_name}" >/dev/null 2>&1; then
    echo "==> Replacing existing container '${container_name}'..."
    podman rm -f "${container_name}" >/dev/null
fi

run_mode=(-d --restart=unless-stopped)
if [ "${detach}" = "0" ]; then
    run_mode=(--rm -it)
fi

echo "==> Starting unprivileged container '${container_name}'..."
podman run \
    --name "${container_name}" \
    "${run_mode[@]}" \
    --userns=keep-id \
    --cap-drop=ALL \
    --security-opt no-new-privileges \
    -v "${volume_mount}" \
    "${env_args[@]}" \
    "${socket_args[@]}" \
    "${runner_image}"

if [ "${detach}" != "0" ]; then
    echo "==> Runner started. Follow logs with:"
    echo "    podman logs -f ${container_name}"
fi
