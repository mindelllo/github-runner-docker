#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ -z "${1:-}" ]; then
    echo "Usage: $0 <image-ref> [expected-ubuntu-version]" >&2
    exit 1
fi

IMAGE="$1"
EXPECTED_UBUNTU_VERSION="${2:-}"

echo "Running smoke tests against ${IMAGE}..."

docker run --rm \
    -e EXPECTED_UBUNTU_VERSION="${EXPECTED_UBUNTU_VERSION}" \
    --entrypoint /bin/bash "${IMAGE}" -ceu '
    # shellcheck disable=SC1091
    source /etc/os-release
    echo "OS: ${PRETTY_NAME}"
    if [ -n "${EXPECTED_UBUNTU_VERSION}" ] && [ "${VERSION_ID:-}" != "${EXPECTED_UBUNTU_VERSION}" ]; then
        echo "ERROR: Expected Ubuntu VERSION_ID=${EXPECTED_UBUNTU_VERSION}, got ${VERSION_ID:-unknown}." >&2
        exit 1
    fi

    test -x /usr/local/bin/start.sh
    test -x /usr/local/libexec/actions-runner/fix-work-permissions.sh

    docker --version
    docker buildx version
    docker compose version
    git --version
    jq --version
    gosu --version
    unzip -v >/dev/null
    curl --version | head -n 1

    id runner
    gosu runner sudo -n true

    test -x /opt/actions-runner-image/bin/Runner.Listener

    node_bin=$(find /opt/actions-runner-image/externals -maxdepth 3 -path "*/node*/bin/node" ! -path "*_alpine*" -type f -executable | sort -V | tail -n 1 || true)
    if [ -z "${node_bin}" ]; then
        echo "ERROR: No executable glibc Node runtime found in /opt/actions-runner-image/externals/node*/bin/node" >&2
        exit 1
    fi
    node_version=$("${node_bin}" --version)
    echo "Found bundled Node runtime: ${node_bin} (${node_version})"
'

TMP_VOL="gha-runner-smoke-$(date +%s)-$$"
docker volume create "${TMP_VOL}" >/dev/null
trap 'docker volume rm -f "${TMP_VOL}" >/dev/null 2>&1 || true' EXIT

echo "Testing entrypoint privilege drop, runner copy, and missing TOKEN handling..."
set +e
entrypoint_output=$(docker run --rm -v "${TMP_VOL}:/opt/actions-runner" "${IMAGE}" 2>&1)
entrypoint_status=$?
set -e

if [ "${entrypoint_status}" -eq 0 ]; then
    echo "ERROR: Expected container to exit non-zero when TOKEN is missing." >&2
    echo "${entrypoint_output}" >&2
    exit 1
fi

if ! grep -q "TOKEN is not set" <<< "${entrypoint_output}"; then
    echo "ERROR: Expected missing TOKEN error message from entrypoint." >&2
    echo "${entrypoint_output}" >&2
    exit 1
fi

echo "All smoke tests passed for ${IMAGE}."
