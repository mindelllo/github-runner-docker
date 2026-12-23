#!/usr/bin/env bash
set -euo pipefail

UBUNTU_VERSIONS="${UBUNTU_VERSIONS:-}"
DEFAULT_UBUNTU_VERSION="${DEFAULT_UBUNTU_VERSION:-}"
SKIP_READINESS_CHECK="${SKIP_READINESS_CHECK:-false}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-}"

ready_versions=()
eol_versions=()

if [ -n "${UBUNTU_VERSIONS}" ]; then
    echo "Using explicit UBUNTU_VERSIONS override: ${UBUNTU_VERSIONS}" >&2
    IFS=',' read -ra raw_versions <<< "${UBUNTU_VERSIONS}"
    parsed_versions=()
    for raw in "${raw_versions[@]}"; do
        ver=$(echo "${raw}" | tr -d '[:space:]')
        if [ -z "${ver}" ]; then
            continue
        fi
        if ! [[ "${ver}" =~ ^[0-9]+\.[0-9]+$ ]]; then
            echo "ERROR: Invalid Ubuntu version '${ver}' in UBUNTU_VERSIONS (expected YY.MM)." >&2
            exit 1
        fi
        parsed_versions+=("${ver}")
    done

    if [ "${#parsed_versions[@]}" -eq 0 ]; then
        echo "ERROR: UBUNTU_VERSIONS produced no valid versions." >&2
        exit 1
    fi

    mapfile -t ready_versions < <(
        printf '%s\n' "${parsed_versions[@]}" \
        | jq -R -s -r 'split("\n") | map(select(length > 0)) | unique | sort_by(split(".") | map(tonumber)) | reverse | .[]'
    )
else
    echo "Fetching active Ubuntu LTS releases from endoflife.date..." >&2
    TODAY=$(date -u +%F)
    EOL_JSON=$(curl -fsSL --retry 3 --retry-delay 2 "https://endoflife.date/api/ubuntu.json")

    discovered=$(printf '%s' "${EOL_JSON}" | jq -r --arg today "${TODAY}" '
        [
            .[]
            | select(.lts == true)
            | select((.releaseDate | type) == "string" and .releaseDate <= $today)
            | select((.eol == false) or ((.eol | type) == "string" and .eol >= $today))
            | select((.cycle | type) == "string" and (.cycle | test("^[0-9]+\\.[0-9]+$")))
            | {
                version: .cycle,
                codename: ((.codename // "") | ascii_downcase | split(" ")[0])
              }
        ]
        | unique_by(.version)
        | sort_by(.version | split(".") | map(tonumber))
        | reverse
        | .[]
        | "\(.version)\t\(.codename)"
    ')

    if [ -z "${discovered}" ]; then
        echo "ERROR: No active Ubuntu LTS releases found from endoflife.date." >&2
        exit 1
    fi

    while IFS=$'\t' read -r ver codename; do
        if [ -z "${ver}" ]; then
            continue
        fi
        if [ "${SKIP_READINESS_CHECK}" != "true" ] && [ -n "${codename}" ]; then
            release_url="https://download.docker.com/linux/ubuntu/dists/${codename}/Release"
            if ! curl -fsSI --retry 2 --retry-delay 1 "${release_url}" >/dev/null 2>&1; then
                echo "WARNING: Skipping Ubuntu ${ver} (${codename}): Docker CE APT repository not yet ready at ${release_url}." >&2
                continue
            fi
        fi
        echo "Active Ubuntu LTS ready: ${ver} (${codename:-unknown})" >&2
        ready_versions+=("${ver}")
    done <<< "${discovered}"

    eol_discovered=$(printf '%s' "${EOL_JSON}" | jq -r --arg today "${TODAY}" '
        [
            .[]
            | select(.lts == true)
            | select((.eol == true) or ((.eol | type) == "string" and .eol < $today))
            | select((.cycle | type) == "string" and (.cycle | test("^[0-9]+\\.[0-9]+$")))
            | .cycle
        ]
        | unique
        | sort_by(split(".") | map(tonumber))
        | reverse
        | .[]
    ')
    if [ -n "${eol_discovered}" ]; then
        mapfile -t eol_versions <<< "${eol_discovered}"
    fi
fi

if [ "${#ready_versions[@]}" -eq 0 ]; then
    echo "ERROR: No active and ready Ubuntu LTS versions available." >&2
    exit 1
fi

default_ubuntu="${ready_versions[0]}"
if [ -n "${DEFAULT_UBUNTU_VERSION}" ]; then
    found=false
    for ver in "${ready_versions[@]}"; do
        if [ "${ver}" = "${DEFAULT_UBUNTU_VERSION}" ]; then
            found=true
            break
        fi
    done
    if [ "${found}" != "true" ]; then
        echo "ERROR: DEFAULT_UBUNTU_VERSION '${DEFAULT_UBUNTU_VERSION}' is not in ready versions: ${ready_versions[*]}" >&2
        exit 1
    fi
    default_ubuntu="${DEFAULT_UBUNTU_VERSION}"
fi

versions_json=$(printf '%s\n' "${ready_versions[@]}" | jq -R -s -c 'split("\n") | map(select(length > 0))')
if [ "${#eol_versions[@]}" -gt 0 ]; then
    eol_versions_json=$(printf '%s\n' "${eol_versions[@]}" | jq -R -s -c --argjson active "${versions_json}" 'split("\n") | map(select(length > 0)) | . - $active')
else
    eol_versions_json='[]'
fi
output_json=$(jq -c --arg default "${default_ubuntu}" --argjson versions "${versions_json}" --argjson eol_versions "${eol_versions_json}" '{"default": $default, "versions": $versions, "eol_versions": $eol_versions}' <<< '{}')
ubuntu_matrix_json=$(jq -c --argjson versions "${versions_json}" '{"ubuntu_version": $versions}' <<< '{}')

echo "Resolved Ubuntu LTS versions: ${ready_versions[*]} (default=${default_ubuntu})" >&2

if [ -n "${GITHUB_OUTPUT}" ]; then
    {
        echo "default_ubuntu=${default_ubuntu}"
        echo "ubuntu_versions=${versions_json}"
        echo "ubuntu_matrix=${ubuntu_matrix_json}"
        echo "eol_ubuntu_versions=${eol_versions_json}"
    } >> "${GITHUB_OUTPUT}"
fi

printf '%s\n' "${output_json}"
