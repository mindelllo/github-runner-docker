#!/bin/bash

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
        EXISTING_GROUP=$(getent group "$DOCKER_GID" | cut -d: -f1)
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
    rm -rf "${RUNNER_DIR}/bin" "${RUNNER_DIR}/externals" \
           "${RUNNER_DIR}/.runner" "${RUNNER_DIR}/.credentials" "${RUNNER_DIR}/.credentials_rsaparams"
    cp -a "${RUNNER_IMAGE_DIR}/." "${RUNNER_DIR}/"

    if [ ! -x "${RUNNER_DIR}/externals/node24/bin/node" ]; then
        echo "ERROR: ${RUNNER_DIR}/externals/node24/bin/node not found or not executable." >&2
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

REPOSITORY=$REPO
ORGANIZATION=$ORG
ACCESS_TOKEN=$TOKEN

echo "REPO ${REPOSITORY}"
echo "ORG ${ORGANIZATION}"
echo "ACCESS_TOKEN ${ACCESS_TOKEN}"

if [ -z "$ACCESS_TOKEN" ]; then
    echo "TOKEN is not set. Please set the TOKEN environment variable."
    exit 1
fi

if [ -z "$REPOSITORY" ] && [ -z "$ORGANIZATION" ]; then
    echo "Either REPO or ORG must be set. Please set one of them."
    exit 1
fi
cd "${RUNNER_DIR}" || exit 1

if [ "$ORGANIZATION" ]; then
    echo "Using organization: ${ORGANIZATION}"
    ORG_TOKEN=$(curl -X POST -H "Authorization: token ${ACCESS_TOKEN}" -H "Accept: application/vnd.github+json" https://api.github.com/orgs/${ORGANIZATION}/actions/runners/registration-token | jq .token --raw-output)
    ./config.sh --unattended --replace --url https://github.com/${ORGANIZATION} --token ${ORG_TOKEN}
else
    echo "Using repository: ${REPOSITORY}"
    ORG_TOKEN=$(curl -X POST -H "Authorization: token ${ACCESS_TOKEN}" -H "Accept: application/vnd.github+json" https://api.github.com/repos/${REPOSITORY}/actions/runners/registration-token | jq .token --raw-output)
    ./config.sh --unattended --replace --url https://github.com/${REPOSITORY} --token ${ORG_TOKEN}
fi



cleanup() {
    echo "Removing runner..."
    local remove_token=""
    if [ -n "$ORGANIZATION" ]; then
        remove_token=$(curl -sS -X POST -H "Authorization: token ${ACCESS_TOKEN}" -H "Accept: application/vnd.github+json" "https://api.github.com/orgs/${ORGANIZATION}/actions/runners/remove-token" | jq -r '.token // empty')
    else
        remove_token=$(curl -sS -X POST -H "Authorization: token ${ACCESS_TOKEN}" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/${REPOSITORY}/actions/runners/remove-token" | jq -r '.token // empty')
    fi
    ./config.sh remove --unattended --token "${remove_token:-${ORG_TOKEN}}"
    cd /
    case "${RUNNER_DIR}" in
        "${RUNNER_BASE_DIR}"/*)
            sudo -n rm -rf -- "${RUNNER_DIR}" 2>/dev/null || rm -rf -- "${RUNNER_DIR}" 2>/dev/null || true
            ;;
    esac
}

trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

./run.sh & wait $!