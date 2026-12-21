#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 3 ] || [ -z "${1:-}" ]; then
    echo "Usage: $0 <image-ref> [expected-os-version] [expected-distro]" >&2
    exit 1
fi

IMAGE="$1"
EXPECTED_OS_VERSION="${2:-}"
EXPECTED_DISTRO="${3:-}"

echo "Running smoke tests against ${IMAGE}..."

docker run --rm \
    -e EXPECTED_OS_VERSION="${EXPECTED_OS_VERSION}" \
    -e EXPECTED_DISTRO="${EXPECTED_DISTRO}" \
    --entrypoint /bin/bash "${IMAGE}" -ceu '
    # shellcheck disable=SC1091
    source /etc/os-release
    echo "OS: ${PRETTY_NAME} ($(uname -m))"
    if [ -n "${EXPECTED_DISTRO}" ] && [ "${ID:-}" != "${EXPECTED_DISTRO}" ]; then
        echo "ERROR: Expected distro ID=${EXPECTED_DISTRO}, got ${ID:-unknown}." >&2
        exit 1
    fi
    if [ -n "${EXPECTED_OS_VERSION}" ]; then
        if [ "${ID:-}" = "alpine" ]; then
            if [[ "${VERSION_ID:-}" != "${EXPECTED_OS_VERSION}" && "${VERSION_ID:-}" != "${EXPECTED_OS_VERSION}."* ]]; then
                echo "ERROR: Expected Alpine VERSION_ID matching ${EXPECTED_OS_VERSION}, got ${VERSION_ID:-unknown}." >&2
                exit 1
            fi
        elif [ "${VERSION_ID:-}" != "${EXPECTED_OS_VERSION}" ]; then
            echo "ERROR: Expected OS VERSION_ID=${EXPECTED_OS_VERSION}, got ${VERSION_ID:-unknown}." >&2
            exit 1
        fi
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
    ssh -V
    command -v sftp >/dev/null
    command -v getent usermod groupadd groupmod >/dev/null

    id runner
    gosu runner sudo -n true

    # Verify fix-work-permissions.sh handles GNU find flags and normalizes ownership/mode
    smoke_base=/tmp/smoke-base
    smoke_dir="${smoke_base}/test-host"
    rm -rf "${smoke_base}"
    mkdir -p "${smoke_dir}/_work/subdir"
    chmod 0555 "${smoke_dir}/_work/subdir"
    RUNNER_BASE_DIR="${smoke_base}" RUNNER_DIR="${smoke_dir}" gosu runner /usr/local/libexec/actions-runner/fix-work-permissions.sh
    test "$(stat -c "%U:%G" "${smoke_dir}/_work/subdir")" = "runner:runner"
    test -r "${smoke_dir}/_work/subdir" && test -w "${smoke_dir}/_work/subdir" && test -x "${smoke_dir}/_work/subdir"
    rm -rf "${smoke_base}"

    test -x /opt/actions-runner-image/bin/Runner.Listener
    runner_version=$(/opt/actions-runner-image/bin/Runner.Listener --version)
    echo "Runner.Listener version: ${runner_version}"

    node_bin=$(find /opt/actions-runner-image/externals -maxdepth 3 -path "*/node*/bin/node" ! -path "*_alpine*" -type f -executable | sort -V | tail -n 1 || true)
    if [ -z "${node_bin}" ]; then
        echo "ERROR: No executable glibc Node runtime found in /opt/actions-runner-image/externals/node*/bin/node" >&2
        exit 1
    fi
    node_version=$("${node_bin}" --version)
    echo "Found bundled Node runtime: ${node_bin} (${node_version})"
    if [ "${ID:-}" = "alpine" ]; then
        test -x "${node_bin}.glibc"
        echo "Preserved glibc Node binary for container jobs: ${node_bin}.glibc"
    fi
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
