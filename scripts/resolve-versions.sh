#!/usr/bin/env bash
set -euo pipefail

: "${IMAGE_REPO:?IMAGE_REPO is required (e.g. ghcr.io/mindelllo/github-runner-docker)}"

TARGET_VERSION="${TARGET_VERSION:-}"
TARGET_VERSION="${TARGET_VERSION#v}"
SYNC_COUNT="${SYNC_COUNT:-5}"
FORCE_REBUILD="${FORCE_REBUILD:-false}"
DRY_RUN="${DRY_RUN:-false}"
OS_VARIANT="${OS_VARIANT:-ubuntu24.04}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-}"

if ! [[ "${SYNC_COUNT}" =~ ^[0-9]+$ ]] || [ "${SYNC_COUNT}" -lt 1 ]; then
    echo "ERROR: SYNC_COUNT must be a positive integer (got '${SYNC_COUNT}')." >&2
    exit 1
fi

curl_args=(
    -fsSL
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28"
)
if [ -n "${GITHUB_TOKEN}" ]; then
    curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
fi

echo "Fetching releases from actions/runner..." >&2
RELEASES_JSON=$(curl "${curl_args[@]}" "https://api.github.com/repos/actions/runner/releases?per_page=30")

SORTED_VERSIONS=$(printf '%s' "${RELEASES_JSON}" | jq -r '
    [
        .[]
        | select(.draft == false and .prerelease == false)
        | .tag_name
        | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))
        | ltrimstr("v")
    ]
    | unique
    | sort_by(split(".") | map(tonumber))
    | reverse
    | .[]
')

if [ -z "${SORTED_VERSIONS}" ]; then
    echo "ERROR: No stable actions/runner releases found." >&2
    exit 1
fi

mapfile -t ALL_VERSIONS <<< "${SORTED_VERSIONS}"
LATEST_VERSION="${ALL_VERSIONS[0]}"
echo "Latest stable actions/runner version: ${LATEST_VERSION}" >&2

declare -A HIGHEST_MINOR_PATCH=()
for ver in "${ALL_VERSIONS[@]}"; do
    IFS='.' read -r maj min _patch <<< "${ver}"
    mm="${maj}.${min}"
    if [ -z "${HIGHEST_MINOR_PATCH[${mm}]:-}" ]; then
        HIGHEST_MINOR_PATCH["${mm}"]="${ver}"
    fi
done

candidates=()
if [ -n "${TARGET_VERSION}" ]; then
    if ! [[ "${TARGET_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "ERROR: TARGET_VERSION must match X.Y.Z (got '${TARGET_VERSION}')." >&2
        exit 1
    fi
    candidates=("${TARGET_VERSION}")
else
    count=0
    for ver in "${ALL_VERSIONS[@]}"; do
        candidates+=("${ver}")
        count=$((count + 1))
        if [ "${count}" -ge "${SYNC_COUNT}" ]; then
            break
        fi
    done
fi

matrix_json='[]'
for ver in "${candidates[@]}"; do
    if [ "${FORCE_REBUILD}" != "true" ] && [ "${DRY_RUN}" != "true" ]; then
        if docker buildx imagetools inspect "${IMAGE_REPO}:${ver}" >/dev/null 2>&1; then
            echo "Skipping ${ver}: ${IMAGE_REPO}:${ver} already exists in registry." >&2
            continue
        fi
    fi

    IFS='.' read -r maj min _patch <<< "${ver}"
    mm="${maj}.${min}"

    tag_list=(
        "${IMAGE_REPO}:${ver}"
        "${IMAGE_REPO}:${ver}-${OS_VARIANT}"
    )

    # Apply minor tag only when this is the highest patch for that major.minor
    if [ "${HIGHEST_MINOR_PATCH[${mm}]:-}" = "${ver}" ]; then
        tag_list+=("${IMAGE_REPO}:${mm}")
    fi

    is_latest=false
    # Never let a backfill or older TARGET_VERSION overwrite major or latest tags
    if [ "${ver}" = "${LATEST_VERSION}" ]; then
        is_latest=true
        tag_list+=("${IMAGE_REPO}:${maj}")
        tag_list+=("${IMAGE_REPO}:latest")
    fi

    tags_joined=$(printf '%s\n' "${tag_list[@]}")
    tags_joined="${tags_joined%$'\n'}"

    echo "Queued ${ver} (is_latest=${is_latest}): ${tag_list[*]}" >&2

    matrix_json=$(jq -c \
        --arg version "${ver}" \
        --arg tags "${tags_joined}" \
        --argjson is_latest "${is_latest}" \
        '. + [{"version": $version, "tags": $tags, "is_latest": $is_latest}]' \
        <<< "${matrix_json}")
done

count_queued=$(jq 'length' <<< "${matrix_json}")
has_versions=false
if [ "${count_queued}" -gt 0 ]; then
    has_versions=true
fi

output_json=$(jq -c --argjson include "${matrix_json}" '{"include": $include}' <<< '{}')
echo "Resolved ${count_queued} version(s) to build (has_versions=${has_versions})." >&2

if [ -n "${GITHUB_OUTPUT}" ]; then
    {
        echo "matrix=${output_json}"
        echo "has_versions=${has_versions}"
    } >> "${GITHUB_OUTPUT}"
fi

printf '%s\n' "${output_json}"
