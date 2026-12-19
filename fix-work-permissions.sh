#!/usr/bin/env bash
set -euo pipefail

RUNNER_BASE_DIR="${RUNNER_BASE_DIR:-/opt/actions-runner}"
RUNNER_BASE_DIR="${RUNNER_BASE_DIR%/}"
RUNNER_USER="${RUNNER_USER:-runner}"

if [ -z "${RUNNER_BASE_DIR}" ] || [ "${RUNNER_BASE_DIR#/}" = "${RUNNER_BASE_DIR}" ]; then
    echo "ERROR: RUNNER_BASE_DIR must be a non-root absolute path (got '${RUNNER_BASE_DIR}')." >&2
    exit 1
fi

RUNNER_DIR="${RUNNER_DIR:-${RUNNER_BASE_DIR}/$(hostname)}"
RUNNER_DIR="${RUNNER_DIR%/}"
WORK_DIR="${RUNNER_DIR}/_work"

if [ ! -d "${WORK_DIR}" ]; then
    exit 0
fi

case "${WORK_DIR}" in
    "${RUNNER_BASE_DIR}"/*/_work) ;;
    *)
        echo "ERROR: Refusing to normalize permissions on unexpected path: ${WORK_DIR}" >&2
        exit 1
        ;;
esac

if [ "$(id -u)" -eq 0 ]; then
    find "${WORK_DIR}" -mindepth 1 \( ! -user "${RUNNER_USER}" -o ! -group "${RUNNER_USER}" \) -exec chown -h "${RUNNER_USER}:${RUNNER_USER}" -- {} +
    find "${WORK_DIR}" -mindepth 1 -type d ! -perm -u+rwx -exec chmod u+rwx -- {} +
else
    sudo -n find "${WORK_DIR}" -mindepth 1 \( ! -user "${RUNNER_USER}" -o ! -group "${RUNNER_USER}" \) -exec chown -h "${RUNNER_USER}:${RUNNER_USER}" -- {} +
    sudo -n find "${WORK_DIR}" -mindepth 1 -type d ! -perm -u+rwx -exec chmod u+rwx -- {} +
fi
