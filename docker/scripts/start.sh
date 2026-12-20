#!/usr/bin/env bash
set -euo pipefail

RUNNER_IMAGE_DIR="${RUNNER_IMAGE_DIR:-/opt/actions-runner-image}"
RUNNER_BASE_DIR="${RUNNER_BASE_DIR:-/opt/actions-runner}"
RUNNER_BASE_DIR="${RUNNER_BASE_DIR%/}"
RUNNER_USER="${RUNNER_USER:-runner}"
RUNNER_DIR="${RUNNER_DIR:-${RUNNER_BASE_DIR}/$(hostname)}"

if [ "$(id -u)" -eq 0 ]; then
    if [ -z "${RUNNER_BASE_DIR}" ] || [ "${RUNNER_BASE_DIR#/}" = "${RUNNER_BASE_DIR}" ]; then
        echo "ERROR: RUNNER_BASE_DIR must be a non-root absolute path (got '${RUNNER_BASE_DIR}')." >&2
        exit 1
    fi

    if [ -S /var/run/docker.sock ]; then
        DOCKER_GID=$(stat -c '%g' /var/run/docker.sock)
        EXISTING_GROUP=$(getent group "$DOCKER_GID" | cut -d: -f1 || true)
        if [ -n "$EXISTING_GROUP" ]; then
            usermod -aG "$EXISTING_GROUP" "${RUNNER_USER}"
        else
            if getent group docker >/dev/null 2>&1; then
                groupmod -g "$DOCKER_GID" docker
            else
                groupadd -g "$DOCKER_GID" docker
            fi
            usermod -aG docker "${RUNNER_USER}"
        fi
    fi

    mkdir -p "${RUNNER_BASE_DIR}"
    if ! mountpoint -q "${RUNNER_BASE_DIR}"; then
        echo "WARNING: ${RUNNER_BASE_DIR} is not a mountpoint; container: jobs require bind-mounting ${RUNNER_BASE_DIR}:${RUNNER_BASE_DIR} from the host." >&2
    fi

    mkdir -p "${RUNNER_DIR}/_work"
    rm -rf "${RUNNER_DIR:?}/bin" "${RUNNER_DIR:?}/externals" \
           "${RUNNER_DIR:?}/.runner" "${RUNNER_DIR:?}/.credentials" "${RUNNER_DIR:?}/.credentials_rsaparams"
    cp -a "${RUNNER_IMAGE_DIR}/." "${RUNNER_DIR}/"

    if [ ! -x "${RUNNER_DIR}/bin/Runner.Listener" ]; then
        echo "ERROR: ${RUNNER_DIR}/bin/Runner.Listener not found or not executable (check if ${RUNNER_BASE_DIR} is mounted with noexec or if the copy failed)." >&2
        exit 1
    fi

    if ! grep -q . < <(find "${RUNNER_DIR}/externals" -maxdepth 3 -path '*/node*/bin/node' ! -path '*_alpine*' -type f -executable); then
        echo "ERROR: No executable Node runtime found under ${RUNNER_DIR}/externals/node*/bin/node (check if ${RUNNER_BASE_DIR} is mounted with noexec or if the copy failed)." >&2
        exit 1
    fi

    chown "${RUNNER_USER}:${RUNNER_USER}" "${RUNNER_BASE_DIR}"
    chmod 755 "${RUNNER_BASE_DIR}"
    chown -R "${RUNNER_USER}:${RUNNER_USER}" "${RUNNER_DIR}"
    chmod 755 "${RUNNER_DIR}"
    chmod -R a+rX,go-w "${RUNNER_DIR}/externals"
    chmod 2777 "${RUNNER_DIR}/_work"

    export RUNNER_BASE_DIR
    export RUNNER_DIR
    export RUNNER_USER
    export ACTIONS_RUNNER_HOOK_JOB_STARTED="${ACTIONS_RUNNER_HOOK_JOB_STARTED:-/usr/local/libexec/actions-runner/fix-work-permissions.sh}"
    export ACTIONS_RUNNER_HOOK_JOB_COMPLETED="${ACTIONS_RUNNER_HOOK_JOB_COMPLETED:-/usr/local/libexec/actions-runner/fix-work-permissions.sh}"
    export HOME="/home/${RUNNER_USER}"
    export USER="${RUNNER_USER}"
    exec gosu "${RUNNER_USER}" "$0" "$@"
fi

REPOSITORY="${REPO:-}"
ORGANIZATION="${ORG:-}"
ACCESS_TOKEN="${TOKEN:-}"

if [ -z "$ACCESS_TOKEN" ]; then
    echo "ERROR: TOKEN is not set. Please set the TOKEN environment variable." >&2
    exit 1
fi

if [ -z "$REPOSITORY" ] && [ -z "$ORGANIZATION" ]; then
    echo "ERROR: Either REPO or ORG must be set. Please set one of them." >&2
    exit 1
fi

cd "${RUNNER_DIR}" || exit 1

if [ -n "$ORGANIZATION" ]; then
    echo "Using organization: ${ORGANIZATION}"
    API_BASE="https://api.github.com/orgs/${ORGANIZATION}/actions/runners"
    TARGET_URL="https://github.com/${ORGANIZATION}"
else
    echo "Using repository: ${REPOSITORY}"
    API_BASE="https://api.github.com/repos/${REPOSITORY}/actions/runners"
    TARGET_URL="https://github.com/${REPOSITORY}"
fi

REG_TOKEN=$(curl -fsSL -X POST \
    -H "Authorization: Bearer ${ACCESS_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "${API_BASE}/registration-token" | jq -r '.token // empty')

if [ -z "$REG_TOKEN" ]; then
    echo "ERROR: Failed to obtain runner registration token from GitHub API (${API_BASE}/registration-token)." >&2
    exit 1
fi

config_args=(
    --unattended
    --replace
    --url "${TARGET_URL}"
    --token "${REG_TOKEN}"
)

if [ -n "${RUNNER_NAME:-}" ]; then
    config_args+=(--name "${RUNNER_NAME}")
elif [ -n "${RUNNER_NAME_PREFIX:-}" ]; then
    config_args+=(--name "${RUNNER_NAME_PREFIX}-$(hostname)")
fi

if [ -n "${RUNNER_LABELS:-}" ]; then
    config_args+=(--labels "${RUNNER_LABELS}")
fi

if [ -n "${RUNNER_GROUP:-}" ]; then
    config_args+=(--runnergroup "${RUNNER_GROUP}")
fi

if [ -n "${RUNNER_WORKDIR:-}" ]; then
    config_args+=(--work "${RUNNER_WORKDIR}")
fi

if [ "${RUNNER_EPHEMERAL:-false}" = "true" ] || [ "${RUNNER_EPHEMERAL:-false}" = "1" ]; then
    config_args+=(--ephemeral)
fi

if [ "${RUNNER_DISABLE_UPDATE:-true}" = "true" ] || [ "${RUNNER_DISABLE_UPDATE:-true}" = "1" ]; then
    config_args+=(--disableupdate)
fi

./config.sh "${config_args[@]}"

RUNNER_PID=""

cleanup() {
    set +e
    echo "Removing runner..."
    if [ -n "${RUNNER_PID}" ]; then
        kill -TERM "${RUNNER_PID}" 2>/dev/null || true
        wait "${RUNNER_PID}" 2>/dev/null || true
    fi
    local remove_token=""
    remove_token=$(curl -fsSL -X POST \
        -H "Authorization: Bearer ${ACCESS_TOKEN}" \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "${API_BASE}/remove-token" | jq -r '.token // empty')
    ./config.sh remove --unattended --token "${remove_token:-${REG_TOKEN}}" || true
    cd /
    case "${RUNNER_DIR}" in
        "${RUNNER_BASE_DIR}"/*)
            sudo -n rm -rf -- "${RUNNER_DIR}" 2>/dev/null || rm -rf -- "${RUNNER_DIR}" 2>/dev/null || true
            ;;
    esac
}

trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

./run.sh &
RUNNER_PID=$!
wait "${RUNNER_PID}"
