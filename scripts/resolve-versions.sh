#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

: "${IMAGE_REPO:?IMAGE_REPO is required (e.g. ghcr.io/mindelllo/github-runner-docker)}"

TARGET_VERSION="${TARGET_VERSION:-}"
TARGET_VERSION="${TARGET_VERSION#v}"
TARGET_DISTRO="${TARGET_DISTRO:-}"
TARGET_OS_VERSION="${TARGET_OS_VERSION:-}"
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

# Backward-compatible alias for TARGET_UBUNTU
if [ -n "${TARGET_UBUNTU}" ] && [ -z "${TARGET_DISTRO}" ] && [ -z "${TARGET_OS_VERSION}" ]; then
    TARGET_DISTRO="ubuntu"
    TARGET_OS_VERSION="${TARGET_UBUNTU}"
fi

case "${TARGET_DISTRO}" in
    ""|all)
        selected_distros=(ubuntu alpine)
        ;;
    ubuntu|alpine)
        selected_distros=("${TARGET_DISTRO}")
        ;;
    *)
        echo "ERROR: TARGET_DISTRO must be empty, 'all', 'ubuntu', or 'alpine' (got '${TARGET_DISTRO}')." >&2
        exit 1
        ;;
esac

if [ -n "${TARGET_OS_VERSION}" ]; then
    if [ "${TARGET_DISTRO}" != "ubuntu" ] && [ "${TARGET_DISTRO}" != "alpine" ]; then
        echo "ERROR: TARGET_OS_VERSION requires TARGET_DISTRO to be 'ubuntu' or 'alpine' (got '${TARGET_DISTRO:-empty}')." >&2
        exit 1
    fi
    if ! [[ "${TARGET_OS_VERSION}" =~ ^[0-9]+\.[0-9]+$ ]]; then
        echo "ERROR: TARGET_OS_VERSION must match X.Y (got '${TARGET_OS_VERSION}')." >&2
        exit 1
    fi
fi

DEFAULT_UBUNTU=""
ubuntu_candidates=()
DEFAULT_ALPINE=""
alpine_candidates=()

for distro in "${selected_distros[@]}"; do
    if [ "${distro}" = "ubuntu" ]; then
        UBUNTU_LTS_JSON=$(GITHUB_OUTPUT="" SKIP_READINESS_CHECK="${SKIP_READINESS_CHECK}" "${SCRIPT_DIR}/resolve-ubuntu-lts.sh")
        DEFAULT_UBUNTU=$(jq -r '.default' <<< "${UBUNTU_LTS_JSON}")
        mapfile -t ALL_UBUNTU_VERSIONS < <(jq -r '.versions[]' <<< "${UBUNTU_LTS_JSON}")

        if [ "${#ALL_UBUNTU_VERSIONS[@]}" -eq 0 ] || [ -z "${DEFAULT_UBUNTU}" ]; then
            echo "ERROR: Failed to resolve active Ubuntu LTS versions." >&2
            exit 1
        fi

        if [ -n "${TARGET_OS_VERSION}" ] && [ "${TARGET_DISTRO}" = "ubuntu" ]; then
            ubuntu_candidates=("${TARGET_OS_VERSION}")
        else
            ubuntu_candidates=("${ALL_UBUNTU_VERSIONS[@]}")
        fi
    elif [ "${distro}" = "alpine" ]; then
        ALPINE_JSON=$(GITHUB_OUTPUT="" SKIP_READINESS_CHECK="${SKIP_READINESS_CHECK}" "${SCRIPT_DIR}/resolve-alpine.sh")
        DEFAULT_ALPINE=$(jq -r '.default' <<< "${ALPINE_JSON}")
        mapfile -t ALL_ALPINE_VERSIONS < <(jq -r '.versions[]' <<< "${ALPINE_JSON}")

        if [ "${#ALL_ALPINE_VERSIONS[@]}" -eq 0 ] || [ -z "${DEFAULT_ALPINE}" ]; then
            echo "ERROR: Failed to resolve active Alpine Linux versions." >&2
            exit 1
        fi

        if [ -n "${TARGET_OS_VERSION}" ] && [ "${TARGET_DISTRO}" = "alpine" ]; then
            alpine_candidates=("${TARGET_OS_VERSION}")
        else
            alpine_candidates=("${ALL_ALPINE_VERSIONS[@]}")
        fi
    fi
done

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
if [ -n "${DEFAULT_UBUNTU}" ]; then
    echo "Default Ubuntu LTS version: ${DEFAULT_UBUNTU}" >&2
fi
if [ -n "${DEFAULT_ALPINE}" ]; then
    echo "Default Alpine Linux version: ${DEFAULT_ALPINE}" >&2
fi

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

    for distro in "${selected_distros[@]}"; do
        os_candidates=()
        default_os=""
        dockerfile=""
        os_version_arg=""
        base_repo=""

        if [ "${distro}" = "ubuntu" ]; then
            os_candidates=("${ubuntu_candidates[@]}")
            default_os="${DEFAULT_UBUNTU}"
            dockerfile="docker/ubuntu/Dockerfile"
            os_version_arg="UBUNTU_VERSION"
            base_repo="docker.io/library/ubuntu"
        elif [ "${distro}" = "alpine" ]; then
            os_candidates=("${alpine_candidates[@]}")
            default_os="${DEFAULT_ALPINE}"
            dockerfile="docker/alpine/Dockerfile"
            os_version_arg="ALPINE_VERSION"
            base_repo="docker.io/library/alpine"
        fi

        for os_ver in "${os_candidates[@]}"; do
            os_variant="${distro}${os_ver}"
            canonical_tag="${ver}-${os_variant}"
            base_image="${base_repo}:${os_ver}"

            if [ "${FORCE_REBUILD}" != "true" ] && [ "${DRY_RUN}" != "true" ]; then
                if docker buildx imagetools inspect "${IMAGE_REPO}:${canonical_tag}" >/dev/null 2>&1; then
                    echo "Skipping ${canonical_tag}: ${IMAGE_REPO}:${canonical_tag} already exists in registry." >&2
                    continue
                fi
            fi

            is_default_os=false
            if [ "${os_ver}" = "${default_os}" ]; then
                is_default_os=true
            fi

            tag_list=("${IMAGE_REPO}:${ver}-${os_variant}")

            if [ "${is_highest_minor}" = "true" ]; then
                tag_list+=("${IMAGE_REPO}:${mm}-${os_variant}")
            fi

            if [ "${is_latest}" = "true" ]; then
                tag_list+=("${IMAGE_REPO}:${maj}-${os_variant}")
                tag_list+=("${IMAGE_REPO}:${os_variant}")
            fi

            # Only the default Ubuntu LTS receives unprefixed tags and :latest
            if [ "${distro}" = "ubuntu" ] && [ "${is_default_os}" = "true" ]; then
                tag_list+=("${IMAGE_REPO}:${ver}")
                if [ "${is_highest_minor}" = "true" ]; then
                    tag_list+=("${IMAGE_REPO}:${mm}")
                fi
                if [ "${is_latest}" = "true" ]; then
                    tag_list+=("${IMAGE_REPO}:${maj}")
                    tag_list+=("${IMAGE_REPO}:latest")
                fi
            # The default Alpine branch receives -alpine / :alpine aliases (never :latest)
            elif [ "${distro}" = "alpine" ] && [ "${is_default_os}" = "true" ]; then
                tag_list+=("${IMAGE_REPO}:${ver}-alpine")
                if [ "${is_highest_minor}" = "true" ]; then
                    tag_list+=("${IMAGE_REPO}:${mm}-alpine")
                fi
                if [ "${is_latest}" = "true" ]; then
                    tag_list+=("${IMAGE_REPO}:${maj}-alpine")
                    tag_list+=("${IMAGE_REPO}:alpine")
                fi
            fi

            tags_joined=$(printf '%s\n' "${tag_list[@]}")
            tags_joined="${tags_joined%$'\n'}"

            echo "Queued ${canonical_tag} (is_latest=${is_latest}, is_default_os=${is_default_os}): ${tag_list[*]}" >&2

            matrix_json=$(jq -c \
                --arg version "${ver}" \
                --arg distro "${distro}" \
                --arg dockerfile "${dockerfile}" \
                --arg os_version "${os_ver}" \
                --arg os_version_arg "${os_version_arg}" \
                --arg base_image "${base_image}" \
                --arg canonical_tag "${canonical_tag}" \
                --arg tags "${tags_joined}" \
                --argjson is_latest "${is_latest}" \
                --argjson is_default_os "${is_default_os}" \
                '. + [{
                    "version": $version,
                    "distro": $distro,
                    "dockerfile": $dockerfile,
                    "os_version": $os_version,
                    "os_version_arg": $os_version_arg,
                    "base_image": $base_image,
                    "canonical_tag": $canonical_tag,
                    "tags": $tags,
                    "is_latest": $is_latest,
                    "is_default_os": $is_default_os
                }]' \
                <<< "${matrix_json}")
        done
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
