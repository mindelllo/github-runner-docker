#!/usr/bin/env bash
set -euo pipefail

ALPINE_VERSIONS="${ALPINE_VERSIONS:-}"
DEFAULT_ALPINE_VERSION="${DEFAULT_ALPINE_VERSION:-}"
SKIP_READINESS_CHECK="${SKIP_READINESS_CHECK:-false}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-}"

ready_versions=()
eol_versions=()

if [ -n "${ALPINE_VERSIONS}" ]; then
    echo "Using explicit ALPINE_VERSIONS override: ${ALPINE_VERSIONS}" >&2
    IFS=',' read -ra raw_versions <<< "${ALPINE_VERSIONS}"
    parsed_versions=()
    for raw in "${raw_versions[@]}"; do
        ver=$(echo "${raw}" | tr -d '[:space:]')
        if [ -z "${ver}" ]; then
            continue
        fi
        if ! [[ "${ver}" =~ ^[0-9]+\.[0-9]+$ ]]; then
            echo "ERROR: Invalid Alpine version '${ver}' in ALPINE_VERSIONS (expected X.Y)." >&2
            exit 1
        fi
        parsed_versions+=("${ver}")
    done

    if [ "${#parsed_versions[@]}" -eq 0 ]; then
        echo "ERROR: ALPINE_VERSIONS produced no valid versions." >&2
        exit 1
    fi

    mapfile -t ready_versions < <(
        printf '%s\n' "${parsed_versions[@]}" \
        | jq -R -s -r 'split("\n") | map(select(length > 0)) | unique | sort_by(split(".") | map(tonumber)) | reverse | .[]'
    )
else
    echo "Fetching active Alpine Linux releases from endoflife.date..." >&2
    TODAY=$(date -u +%F)
    EOL_JSON=$(curl -fsSL --retry 3 --retry-delay 2 "https://endoflife.date/api/alpine.json")

    discovered=$(printf '%s' "${EOL_JSON}" | jq -r --arg today "${TODAY}" '
        [
            .[]
            | select((.releaseDate | type) == "string" and .releaseDate <= $today)
            | select((.eol == false) or ((.eol | type) == "string" and .eol >= $today))
            | select((.cycle | type) == "string" and (.cycle | test("^[0-9]+\\.[0-9]+$")))
            | .cycle
        ]
        | unique
        | sort_by(split(".") | map(tonumber))
        | reverse
        | .[]
    ')

    if [ -z "${discovered}" ]; then
        echo "ERROR: No active Alpine Linux releases found from endoflife.date." >&2
        exit 1
    fi

    while IFS= read -r ver; do
        if [ -z "${ver}" ]; then
            continue
        fi
        if [ "${SKIP_READINESS_CHECK}" != "true" ]; then
            ready=true
            for arch in x86_64 aarch64; do
                index_url="https://dl-cdn.alpinelinux.org/alpine/v${ver}/community/${arch}/APKINDEX.tar.gz"
                if ! curl -fsSI --retry 2 --retry-delay 1 "${index_url}" >/dev/null 2>&1; then
                    echo "WARNING: Skipping Alpine ${ver}: community repository not yet ready at ${index_url}." >&2
                    ready=false
                    break
                fi
            done
            if [ "${ready}" != "true" ]; then
                continue
            fi
        fi
        echo "Active Alpine release ready: ${ver}" >&2
        ready_versions+=("${ver}")
    done <<< "${discovered}"

    eol_discovered=$(printf '%s' "${EOL_JSON}" | jq -r --arg today "${TODAY}" '
        [
            .[]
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
    echo "ERROR: No active and ready Alpine Linux versions available." >&2
    exit 1
fi

default_alpine="${ready_versions[0]}"
if [ -n "${DEFAULT_ALPINE_VERSION}" ]; then
    found=false
    for ver in "${ready_versions[@]}"; do
        if [ "${ver}" = "${DEFAULT_ALPINE_VERSION}" ]; then
            found=true
            break
        fi
    done
    if [ "${found}" != "true" ]; then
        echo "ERROR: DEFAULT_ALPINE_VERSION '${DEFAULT_ALPINE_VERSION}' is not in ready versions: ${ready_versions[*]}" >&2
        exit 1
    fi
    default_alpine="${DEFAULT_ALPINE_VERSION}"
fi

versions_json=$(printf '%s\n' "${ready_versions[@]}" | jq -R -s -c 'split("\n") | map(select(length > 0))')
if [ "${#eol_versions[@]}" -gt 0 ]; then
    eol_versions_json=$(printf '%s\n' "${eol_versions[@]}" | jq -R -s -c --argjson active "${versions_json}" 'split("\n") | map(select(length > 0)) | . - $active')
else
    eol_versions_json='[]'
fi
output_json=$(jq -c --arg default "${default_alpine}" --argjson versions "${versions_json}" --argjson eol_versions "${eol_versions_json}" '{"default": $default, "versions": $versions, "eol_versions": $eol_versions}' <<< '{}')
alpine_matrix_json=$(jq -c --argjson versions "${versions_json}" '{"alpine_version": $versions}' <<< '{}')

echo "Resolved Alpine Linux versions: ${ready_versions[*]} (default=${default_alpine})" >&2

if [ -n "${GITHUB_OUTPUT}" ]; then
    {
        echo "default_alpine=${default_alpine}"
        echo "alpine_versions=${versions_json}"
        echo "alpine_matrix=${alpine_matrix_json}"
        echo "eol_alpine_versions=${eol_versions_json}"
    } >> "${GITHUB_OUTPUT}"
fi

printf '%s\n' "${output_json}"
