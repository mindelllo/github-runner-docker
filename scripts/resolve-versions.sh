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
CHECK_EOL="${CHECK_EOL:-false}"
SKIP_READINESS_CHECK="${SKIP_READINESS_CHECK:-false}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-}"
GHCR_API_URL="${GHCR_API_URL:-https://ghcr.io}"
GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"

TMP_DIR=$(mktemp -d)
cleanup_tmp_files() {
    if [ -n "${TMP_DIR:-}" ] && [ -d "${TMP_DIR}" ]; then
        rm -rf "${TMP_DIR}"
    fi
}
trap cleanup_tmp_files EXIT

make_tmp_file() {
    mktemp -p "${TMP_DIR}"
}

GHCR_REPO_PATH=""
GHCR_BEARER_TOKEN=""
declare -A EXISTING_TAGS=()
use_ghcr_api=false
ghcr_tags_loaded=false

ghcr_get_token() {
    local token_url body_file http_status
    local -a token_curl_args=(-sS)
    if [ -n "${GITHUB_TOKEN}" ]; then
        token_curl_args+=(-u "x-access-token:${GITHUB_TOKEN}")
    fi

    token_url="${GHCR_API_URL%/}/token?service=ghcr.io&scope=repository:${GHCR_REPO_PATH}:pull"
    body_file=$(make_tmp_file)
    http_status=$(curl "${token_curl_args[@]}" -o "${body_file}" -w '%{http_code}' "${token_url}")

    if [ "${http_status}" != "200" ]; then
        echo "ERROR: Failed to obtain GHCR pull token (HTTP ${http_status}) from ${token_url}: $(cat "${body_file}")" >&2
        exit 1
    fi

    GHCR_BEARER_TOKEN=$(jq -r '.token // empty' "${body_file}")
    if [ -z "${GHCR_BEARER_TOKEN}" ]; then
        echo "ERROR: GHCR token response did not include a bearer token." >&2
        exit 1
    fi
}

ghcr_fetch_tags() {
    local next_url headers_file body_file http_status next_link tag page_count max_pages
    next_url="${GHCR_API_URL%/}/v2/${GHCR_REPO_PATH}/tags/list?n=1000"
    page_count=0
    max_pages=100

    while [ -n "${next_url}" ]; do
        page_count=$((page_count + 1))
        if [ "${page_count}" -gt "${max_pages}" ]; then
            echo "ERROR: Exceeded maximum GHCR tag pagination limit (${max_pages} pages)." >&2
            exit 1
        fi

        headers_file=$(make_tmp_file)
        body_file=$(make_tmp_file)
        http_status=$(curl -sS \
            -H "Authorization: Bearer ${GHCR_BEARER_TOKEN}" \
            -D "${headers_file}" \
            -o "${body_file}" \
            -w '%{http_code}' \
            "${next_url}")

        if [ "${http_status}" = "404" ]; then
            echo "GHCR package '${GHCR_REPO_PATH}' not found yet (HTTP 404); treating existing tag list as empty." >&2
            break
        fi

        if [ "${http_status}" != "200" ]; then
            echo "ERROR: Failed to list GHCR tags (HTTP ${http_status}) from ${next_url}: $(cat "${body_file}")" >&2
            exit 1
        fi

        while IFS= read -r tag; do
            if [ -n "${tag}" ]; then
                EXISTING_TAGS["${tag}"]=1
            fi
        done < <(jq -r '(.tags // [])[]' "${body_file}")

        next_url=""
        next_link=$(grep -i '^link:' "${headers_file}" | tr -d '\r' | cut -d':' -f2- | tr ',' '\n' | grep -i 'rel="\?next"\?' | sed -n 's/.*<\([^>]*\)>.*/\1/p' | head -n 1 || true)
        if [ -n "${next_link}" ]; then
            if [[ "${next_link}" == /* ]]; then
                next_url="${GHCR_API_URL%/}${next_link}"
            else
                next_url="${next_link}"
            fi
        fi
    done

    ghcr_tags_loaded=true
}

ghcr_get_manifest_digest() {
    local tag="$1"
    local manifest_url headers_file body_file http_status digest

    if [ -n "${GHCR_TAG_DIGESTS_JSON+x}" ]; then
        jq -r --arg t "${tag}" '.[$t] // empty' <<< "${GHCR_TAG_DIGESTS_JSON}"
        return 0
    fi

    if [ -n "${GHCR_TAGS_JSON+x}" ]; then
        return 0
    fi

    manifest_url="${GHCR_API_URL%/}/v2/${GHCR_REPO_PATH}/manifests/${tag}"
    headers_file=$(make_tmp_file)
    body_file=$(make_tmp_file)
    http_status=$(curl -sS -I \
        -H "Authorization: Bearer ${GHCR_BEARER_TOKEN}" \
        -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
        -D "${headers_file}" \
        -o "${body_file}" \
        -w '%{http_code}' \
        "${manifest_url}")

    if [ "${http_status}" = "404" ]; then
        return 0
    fi

    if [ "${http_status}" != "200" ]; then
        echo "ERROR: Failed to inspect manifest digest for '${tag}' (HTTP ${http_status}) at ${manifest_url}: $(cat "${body_file}")" >&2
        exit 1
    fi

    digest=$(grep -i '^docker-content-digest:' "${headers_file}" | tr -d '\r' | cut -d':' -f2- | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | head -n 1 || true)
    printf '%s' "${digest}"
}

tag_exists() {
    local tag="$1"
    if [ "${use_ghcr_api}" = "true" ]; then
        [[ -n "${EXISTING_TAGS[${tag}]+x}" ]]
    else
        docker buildx imagetools inspect "${IMAGE_REPO}:${tag}" >/dev/null 2>&1
    fi
}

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
UBUNTU_VERSIONS_JSON='[]'
ubuntu_candidates=()
EOL_UBUNTU_VERSIONS=()
DEFAULT_ALPINE=""
ALPINE_VERSIONS_JSON='[]'
alpine_candidates=()
EOL_ALPINE_VERSIONS=()

for distro in "${selected_distros[@]}"; do
    if [ "${distro}" = "ubuntu" ]; then
        UBUNTU_LTS_JSON=$(GITHUB_OUTPUT="" SKIP_READINESS_CHECK="${SKIP_READINESS_CHECK}" "${SCRIPT_DIR}/resolve-ubuntu-lts.sh")
        DEFAULT_UBUNTU=$(jq -r '.default' <<< "${UBUNTU_LTS_JSON}")
        UBUNTU_VERSIONS_JSON=$(jq -c '.versions' <<< "${UBUNTU_LTS_JSON}")
        mapfile -t ALL_UBUNTU_VERSIONS < <(jq -r '.versions[]' <<< "${UBUNTU_LTS_JSON}")
        mapfile -t EOL_UBUNTU_VERSIONS < <(jq -r '(.eol_versions // [])[]' <<< "${UBUNTU_LTS_JSON}")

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
        ALPINE_VERSIONS_JSON=$(jq -c '.versions' <<< "${ALPINE_JSON}")
        mapfile -t ALL_ALPINE_VERSIONS < <(jq -r '.versions[]' <<< "${ALPINE_JSON}")
        mapfile -t EOL_ALPINE_VERSIONS < <(jq -r '(.eol_versions // [])[]' <<< "${ALPINE_JSON}")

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

if [ "${DRY_RUN}" != "true" ] && { [ "${FORCE_REBUILD}" != "true" ] || [ "${CHECK_EOL}" = "true" ]; }; then
    if [ -n "${GHCR_TAGS_JSON+x}" ]; then
        if ! jq -e 'type == "array" and all(.[]; type == "string")' >/dev/null 2>&1 <<< "${GHCR_TAGS_JSON}"; then
            echo "ERROR: GHCR_TAGS_JSON must be a JSON array of strings." >&2
            exit 1
        fi
        use_ghcr_api=true
        while IFS= read -r tag; do
            if [ -n "${tag}" ]; then
                EXISTING_TAGS["${tag}"]=1
            fi
        done < <(jq -r '.[]' <<< "${GHCR_TAGS_JSON}")
        ghcr_tags_loaded=true
        echo "Loaded ${#EXISTING_TAGS[@]} tag(s) from GHCR_TAGS_JSON override." >&2
    elif [[ "${IMAGE_REPO}" == ghcr.io/* ]]; then
        use_ghcr_api=true
        GHCR_REPO_PATH="$(printf '%s' "${IMAGE_REPO#ghcr.io/}" | tr '[:upper:]' '[:lower:]')"
        echo "Querying GHCR OCI API for existing tags in '${GHCR_REPO_PATH}'..." >&2
        ghcr_get_token
        ghcr_fetch_tags
        echo "Loaded ${#EXISTING_TAGS[@]} existing tag(s) from GHCR." >&2
    fi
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
RELEASES_JSON=$(curl "${curl_args[@]}" "${GITHUB_API_URL%/}/repos/actions/runner/releases?per_page=30")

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

            is_default_os=false
            if [ "${os_ver}" = "${default_os}" ]; then
                is_default_os=true
            fi

            if [ "${FORCE_REBUILD}" != "true" ] && [ "${DRY_RUN}" != "true" ]; then
                if tag_exists "${canonical_tag}"; then
                    needs_alias_refresh=false
                    if [ "${is_latest}" = "true" ] && [ "${is_default_os}" = "true" ]; then
                        alias_tag=""
                        if [ "${distro}" = "ubuntu" ]; then
                            alias_tag="latest"
                        elif [ "${distro}" = "alpine" ]; then
                            alias_tag="alpine"
                        fi

                        if [ -n "${alias_tag}" ]; then
                            if ! tag_exists "${alias_tag}"; then
                                echo "Queueing ${canonical_tag}: default alias '${alias_tag}' is missing in registry." >&2
                                needs_alias_refresh=true
                            elif [ "${use_ghcr_api}" = "true" ] && { [ -z "${GHCR_TAGS_JSON+x}" ] || [ -n "${GHCR_TAG_DIGESTS_JSON+x}" ]; }; then
                                canonical_digest=$(ghcr_get_manifest_digest "${canonical_tag}")
                                alias_digest=$(ghcr_get_manifest_digest "${alias_tag}")
                                if [ -z "${canonical_digest}" ] || [ -z "${alias_digest}" ] || [ "${canonical_digest}" != "${alias_digest}" ]; then
                                    echo "Queueing ${canonical_tag}: default alias '${alias_tag}' drifted (alias='${alias_digest:-missing}', canonical='${canonical_digest:-missing}')." >&2
                                    needs_alias_refresh=true
                                fi
                            fi
                        fi
                    fi

                    if [ "${needs_alias_refresh}" != "true" ]; then
                        echo "Skipping ${canonical_tag}: ${IMAGE_REPO}:${canonical_tag} already exists in registry." >&2
                        continue
                    fi
                fi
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

eol_variants_json='[]'
has_eol_cleanup=false
if [ "${CHECK_EOL}" = "true" ] && [ "${DRY_RUN}" != "true" ]; then
    if [ "${use_ghcr_api}" != "true" ]; then
        echo "WARNING: EOL tag detection is only supported for ghcr.io repositories (got '${IMAGE_REPO}')." >&2
    elif [ "${#EXISTING_TAGS[@]}" -gt 0 ]; then
        declare -a eol_candidates=()
        for distro in "${selected_distros[@]}"; do
            if [ "${distro}" = "ubuntu" ] && [ "${#EOL_UBUNTU_VERSIONS[@]}" -gt 0 ]; then
                for eol_ver in "${EOL_UBUNTU_VERSIONS[@]}"; do
                    eol_candidates+=("ubuntu${eol_ver}")
                done
            elif [ "${distro}" = "alpine" ] && [ "${#EOL_ALPINE_VERSIONS[@]}" -gt 0 ]; then
                for eol_ver in "${EOL_ALPINE_VERSIONS[@]}"; do
                    eol_candidates+=("alpine${eol_ver}")
                done
            fi
        done

        declare -a eol_variants_found=()
        if [ "${#eol_candidates[@]}" -gt 0 ]; then
            for variant in "${eol_candidates[@]}"; do
                for existing_tag in "${!EXISTING_TAGS[@]}"; do
                    if [[ "${existing_tag}" == "${variant}" || "${existing_tag}" == *"-${variant}" ]]; then
                        eol_variants_found+=("${variant}")
                        break
                    fi
                done
            done
        fi

        if [ "${#eol_variants_found[@]}" -gt 0 ]; then
            eol_variants_json=$(printf '%s\n' "${eol_variants_found[@]}" | jq -R -s -c 'split("\n") | map(select(length > 0)) | unique')
            has_eol_cleanup=true
        fi
    fi
fi

count_queued=$(jq 'length' <<< "${matrix_json}")
has_versions=false
if [ "${count_queued}" -gt 0 ]; then
    has_versions=true
fi

output_json=$(jq -c --argjson include "${matrix_json}" '{"include": $include}' <<< '{}')
tag_count_label="n/a"
if [ "${ghcr_tags_loaded}" = "true" ]; then
    tag_count_label="${#EXISTING_TAGS[@]}"
fi

echo "Snapshot summary: latest_runner=${LATEST_VERSION} ubuntu_active=${UBUNTU_VERSIONS_JSON} alpine_active=${ALPINE_VERSIONS_JSON} ghcr_tags=${tag_count_label} queued_builds=${count_queued} has_versions=${has_versions} eol_variants=${eol_variants_json} has_eol_cleanup=${has_eol_cleanup}" >&2

if [ -n "${GITHUB_OUTPUT}" ]; then
    {
        echo "matrix=${output_json}"
        echo "has_versions=${has_versions}"
        echo "eol_variants=${eol_variants_json}"
        echo "has_eol_cleanup=${has_eol_cleanup}"
        echo "latest_runner=${LATEST_VERSION}"
        echo "ubuntu_versions=${UBUNTU_VERSIONS_JSON}"
        echo "alpine_versions=${ALPINE_VERSIONS_JSON}"
    } >> "${GITHUB_OUTPUT}"
fi

printf '%s\n' "${output_json}"
