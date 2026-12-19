#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

: "${IMAGE_REPO:?IMAGE_REPO is required (e.g. ghcr.io/mindelllo/github-runner-docker)}"

TARGET_VERSION="${TARGET_VERSION:-}"
TARGET_VERSION="${TARGET_VERSION#v}"
TARGET_UBUNTU="${TARGET_UBUNTU:-}"
SYNC_COUNT="${SYNC_COUNT:-3}"
FORCE_REBUILD="${FORCE_REBUILD:-false}"
DRY_RUN="${DRY_RUN:-false}"
SKIP_READINESS_CHECK="${SKIP_READINESS_CHECK:-false}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-}"

if ! [[ "${SYNC_COUNT}" =~ ^[0-9]+$ ]] || [ "${SYNC_COUNT}" -lt 1 ]; then
    echo "ERROR: SYNC_COUNT must be a positive integer (got '${SYNC_COUNT}')." >&2
    exit 1
fi

UBUNTU_LTS_JSON=$(GITHUB_OUTPUT="" SKIP_READINESS_CHECK="${SKIP_READINESS_CHECK}" "${SCRIPT_DIR}/resolve-ubuntu-lts.sh")
DEFAULT_UBUNTU=$(jq -r '.default' <<< "${UBUNTU_LTS_JSON}")
mapfile -t ALL_UBUNTU_VERSIONS < <(jq -r '.versions[]' <<< "${UBUNTU_LTS_JSON}")

if [ "${#ALL_UBUNTU_VERSIONS[@]}" -eq 0 ] || [ -z "${DEFAULT_UBUNTU}" ]; then
    echo "ERROR: Failed to resolve active Ubuntu LTS versions." >&2
    exit 1
fi

ubuntu_candidates=()
if [ -n "${TARGET_UBUNTU}" ]; then
    if ! [[ "${TARGET_UBUNTU}" =~ ^[0-9]+\.[0-9]+$ ]]; then
        echo "ERROR: TARGET_UBUNTU must match YY.MM (got '${TARGET_UBUNTU}')." >&2
        exit 1
    fi
    ubuntu_candidates=("${TARGET_UBUNTU}")
else
    ubuntu_candidates=("${ALL_UBUNTU_VERSIONS[@]}")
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
echo "Default Ubuntu LTS version: ${DEFAULT_UBUNTU}" >&2

declare -A HIGHEST_MINOR_PATCH=()
for ver in "${ALL_VERSIONS[@]}"; do
    IFS='.' read -r maj min _patch <<< "${ver}"
    mm="${maj}.${min}"
    if [ -z "${HIGHEST_MINOR_PATCH[${mm}]:-}" ]; then
        HIGHEST_MINOR_PATCH["${mm}"]="${ver}"
    fi
done

runner_candidates=()
if [ -n "${TARGET_VERSION}" ]; then
    if ! [[ "${TARGET_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "ERROR: TARGET_VERSION must match X.Y.Z (got '${TARGET_VERSION}')." >&2
        exit 1
    fi
    runner_candidates=("${TARGET_VERSION}")
else
    count=0
    for ver in "${ALL_VERSIONS[@]}"; do
        runner_candidates+=("${ver}")
        count=$((count + 1))
        if [ "${count}" -ge "${SYNC_COUNT}" ]; then
            break
        fi
    done
fi

matrix_json='[]'
for ver in "${runner_candidates[@]}"; do
    IFS='.' read -r maj min _patch <<< "${ver}"
    mm="${maj}.${min}"

    is_highest_minor=false
    if [ "${HIGHEST_MINOR_PATCH[${mm}]:-}" = "${ver}" ]; then
        is_highest_minor=true
    fi

    is_latest=false
    if [ "${ver}" = "${LATEST_VERSION}" ]; then
        is_latest=true
    fi

    for ubuntu_ver in "${ubuntu_candidates[@]}"; do
        os_variant="ubuntu${ubuntu_ver}"
        canonical_tag="${ver}-${os_variant}"

        if [ "${FORCE_REBUILD}" != "true" ] && [ "${DRY_RUN}" != "true" ]; then
            if docker buildx imagetools inspect "${IMAGE_REPO}:${canonical_tag}" >/dev/null 2>&1; then
                echo "Skipping ${canonical_tag}: ${IMAGE_REPO}:${canonical_tag} already exists in registry." >&2
                continue
            fi
        fi

        is_default_ubuntu=false
        if [ "${ubuntu_ver}" = "${DEFAULT_UBUNTU}" ]; then
            is_default_ubuntu=true
        fi

        tag_list=("${IMAGE_REPO}:${ver}-${os_variant}")

        if [ "${is_highest_minor}" = "true" ]; then
            tag_list+=("${IMAGE_REPO}:${mm}-${os_variant}")
        fi

        if [ "${is_latest}" = "true" ]; then
            tag_list+=("${IMAGE_REPO}:${maj}-${os_variant}")
            tag_list+=("${IMAGE_REPO}:${os_variant}")
        fi

        # Only the default LTS receives unprefixed tags and :latest
        if [ "${is_default_ubuntu}" = "true" ]; then
            tag_list+=("${IMAGE_REPO}:${ver}")
            if [ "${is_highest_minor}" = "true" ]; then
                tag_list+=("${IMAGE_REPO}:${mm}")
            fi
            if [ "${is_latest}" = "true" ]; then
                tag_list+=("${IMAGE_REPO}:${maj}")
                tag_list+=("${IMAGE_REPO}:latest")
            fi
        fi

        tags_joined=$(printf '%s\n' "${tag_list[@]}")
        tags_joined="${tags_joined%$'\n'}"

        echo "Queued ${canonical_tag} (is_latest=${is_latest}, is_default_ubuntu=${is_default_ubuntu}): ${tag_list[*]}" >&2

        matrix_json=$(jq -c \
            --arg version "${ver}" \
            --arg distro "ubuntu" \
            --arg dockerfile "docker/ubuntu/Dockerfile" \
            --arg ubuntu_version "${ubuntu_ver}" \
            --arg canonical_tag "${canonical_tag}" \
            --arg tags "${tags_joined}" \
            --argjson is_latest "${is_latest}" \
            --argjson is_default_ubuntu "${is_default_ubuntu}" \
            '. + [{
                "version": $version,
                "distro": $distro,
                "dockerfile": $dockerfile,
                "ubuntu_version": $ubuntu_version,
                "canonical_tag": $canonical_tag,
                "tags": $tags,
                "is_latest": $is_latest,
                "is_default_ubuntu": $is_default_ubuntu
            }]' \
            <<< "${matrix_json}")
    done
done

count_queued=$(jq 'length' <<< "${matrix_json}")
has_versions=false
if [ "${count_queued}" -gt 0 ]; then
    has_versions=true
fi

output_json=$(jq -c --argjson include "${matrix_json}" '{"include": $include}' <<< '{}')
echo "Resolved ${count_queued} build(s) (has_versions=${has_versions})." >&2

if [ -n "${GITHUB_OUTPUT}" ]; then
    {
        echo "matrix=${output_json}"
        echo "has_versions=${has_versions}"
    } >> "${GITHUB_OUTPUT}"
fi

printf '%s\n' "${output_json}"
