#!/usr/bin/env bash
set -euo pipefail

: "${IMAGE_REPO:?IMAGE_REPO is required (e.g. ghcr.io/mindelllo/github-runner-docker)}"
: "${EOL_VARIANTS:?EOL_VARIANTS is required (JSON array of EOL variants, e.g. [\"ubuntu20.04\"])}"

DRY_RUN="${DRY_RUN:-false}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"
OWNER_TYPE="${OWNER_TYPE:-}"
GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY:-}"

if [[ "${IMAGE_REPO}" != ghcr.io/* ]]; then
    echo "ERROR: IMAGE_REPO must start with 'ghcr.io/' (got '${IMAGE_REPO}')." >&2
    exit 1
fi

repo_path="${IMAGE_REPO#ghcr.io/}"
repo_path="$(printf '%s' "${repo_path}" | tr '[:upper:]' '[:lower:]')"
repo_path="${repo_path%/}"

if [[ "${repo_path}" != */* ]]; then
    echo "ERROR: IMAGE_REPO must include owner and package name (got '${IMAGE_REPO}')." >&2
    exit 1
fi

owner="${repo_path%%/*}"
package_name="${repo_path#*/}"

if [ -z "${owner}" ] || [ -z "${package_name}" ]; then
    echo "ERROR: Failed to parse owner/package from IMAGE_REPO '${IMAGE_REPO}'." >&2
    exit 1
fi

if ! jq -e 'type == "array" and all(.[]; type == "string" and test("^(ubuntu|alpine)[0-9]+\\.[0-9]+$"))' >/dev/null 2>&1 <<< "${EOL_VARIANTS}"; then
    echo "ERROR: EOL_VARIANTS must be a JSON array of strings matching ^(ubuntu|alpine)[0-9]+\\.[0-9]+$ (got '${EOL_VARIANTS}')." >&2
    exit 1
fi

eol_count=$(jq 'length' <<< "${EOL_VARIANTS}")
if [ "${eol_count}" -eq 0 ]; then
    echo "No EOL variants to clean up."
    exit 0
fi

if [ "${DRY_RUN}" != "true" ] && [ -z "${GITHUB_TOKEN}" ]; then
    echo "ERROR: GITHUB_TOKEN is required when DRY_RUN is not 'true'." >&2
    exit 1
fi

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

api_url="${GITHUB_API_URL%/}"
api_headers=(
    -H "Accept: application/vnd.github+json"
    -H "X-GitHub-Api-Version: 2022-11-28"
)
if [ -n "${GITHUB_TOKEN}" ]; then
    api_headers+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
fi

if [ -z "${OWNER_TYPE}" ]; then
    owner_body=$(make_tmp_file)
    owner_status=$(curl -sS "${api_headers[@]}" -o "${owner_body}" -w '%{http_code}' "${api_url}/users/${owner}")
    if [ "${owner_status}" != "200" ]; then
        echo "ERROR: Failed to detect owner type for '${owner}' (HTTP ${owner_status}): $(cat "${owner_body}")" >&2
        exit 1
    fi
    OWNER_TYPE=$(jq -r '.type // empty' "${owner_body}")
fi

case "${OWNER_TYPE}" in
    Organization|organization|org)
        owner_prefix="orgs/${owner}"
        ;;
    User|user)
        owner_prefix="users/${owner}"
        ;;
    *)
        echo "ERROR: Unsupported OWNER_TYPE '${OWNER_TYPE}' (expected 'User' or 'Organization')." >&2
        exit 1
        ;;
esac

encoded_pkg=$(jq -rn --arg p "${package_name}" '$p | @uri')
api_base="${api_url}/${owner_prefix}/packages/container/${encoded_pkg}/versions"

echo "Listing container package versions from ${api_base} for EOL variants: ${EOL_VARIANTS}..."

pages_file=$(make_tmp_file)
: > "${pages_file}"
page=1
max_pages=100

while [ "${page}" -le "${max_pages}" ]; do
    page_body=$(make_tmp_file)
    http_status=$(curl -sS "${api_headers[@]}" -o "${page_body}" -w '%{http_code}' "${api_base}?per_page=100&page=${page}")

    if [ "${http_status}" = "404" ]; then
        echo "Package '${package_name}' not found under '${owner}' (HTTP 404); nothing to clean up."
        exit 0
    fi

    if [ "${http_status}" = "403" ]; then
        echo "ERROR: Permission denied (HTTP 403) accessing ${api_base}. Ensure the workflow has 'packages: write' and the repository has Admin access under Package Settings > Manage Actions access. Response: $(cat "${page_body}")" >&2
        exit 1
    fi

    if [ "${http_status}" != "200" ]; then
        echo "ERROR: Failed to list package versions (HTTP ${http_status}) at page ${page}: $(cat "${page_body}")" >&2
        exit 1
    fi

    page_len=$(jq 'length' "${page_body}")
    if [ "${page_len}" -eq 0 ]; then
        break
    fi

    cat "${page_body}" >> "${pages_file}"
    printf '\n' >> "${pages_file}"

    if [ "${page_len}" -lt 100 ]; then
        break
    fi
    page=$((page + 1))
done

all_versions_file=$(make_tmp_file)
if [ -s "${pages_file}" ]; then
    jq -s 'add // []' "${pages_file}" > "${all_versions_file}"
else
    printf '[]\n' > "${all_versions_file}"
fi

classified_json=$(jq -c --argjson eol "${EOL_VARIANTS}" '
    def is_eol_tag($eol):
        . as $t | any($eol[]; . as $v | ($t == $v) or ($t | endswith("-" + $v)));

    [
        .[]
        | select((.metadata.container.tags // []) | length > 0)
        | .metadata.container.tags as $tags
        | select($tags | map(is_eol_tag($eol)) | any)
        | {
            id: .id,
            name: (.name // ""),
            tags: $tags,
            all_eol: ($tags | map(is_eol_tag($eol)) | all)
        }
    ]
    | {
        delete: map(select(.all_eol == true)),
        skip_mixed: map(select(.all_eol == false))
    }
' "${all_versions_file}")

skipped_mixed_count=0
while IFS= read -r item; do
    if [ -z "${item}" ]; then
        continue
    fi
    ver_id=$(jq -r '.id' <<< "${item}")
    tags_str=$(jq -r '.tags | join(", ")' <<< "${item}")
    echo "::warning::Skipping mixed package version id=${ver_id} with both EOL and active tags: [${tags_str}]"
    skipped_mixed_count=$((skipped_mixed_count + 1))
done < <(jq -c '.skip_mixed[]' <<< "${classified_json}")

deleted_count=0
dry_run_count=0
skipped_protected_count=0
had_error=false

while IFS= read -r item; do
    if [ -z "${item}" ]; then
        continue
    fi
    ver_id=$(jq -r '.id' <<< "${item}")
    ver_name=$(jq -r '.name' <<< "${item}")
    tags_str=$(jq -r '.tags | join(", ")' <<< "${item}")

    if [ "${DRY_RUN}" = "true" ]; then
        echo "[DRY-RUN] Would delete version id=${ver_id} (${ver_name}) tags=[${tags_str}]"
        dry_run_count=$((dry_run_count + 1))
        continue
    fi

    del_body=$(make_tmp_file)
    del_status=$(curl -sS -X DELETE "${api_headers[@]}" -o "${del_body}" -w '%{http_code}' "${api_base}/${ver_id}")

    case "${del_status}" in
        200|204)
            echo "Deleted version id=${ver_id} (${ver_name}) tags=[${tags_str}]"
            deleted_count=$((deleted_count + 1))
            ;;
        404)
            echo "Version id=${ver_id} (${ver_name}) already deleted (HTTP 404); skipping."
            ;;
        400|403)
            resp_text=$(cat "${del_body}")
            if grep -qiE '5,?000|download' <<< "${resp_text}"; then
                echo "::warning::Skipping protected version id=${ver_id} tags=[${tags_str}]: ${resp_text} (GitHub blocks deletion of public package versions with over 5,000 downloads)"
                skipped_protected_count=$((skipped_protected_count + 1))
            else
                echo "ERROR: Failed to delete version id=${ver_id} tags=[${tags_str}] (HTTP ${del_status}): ${resp_text}" >&2
                had_error=true
            fi
            ;;
        *)
            echo "ERROR: Failed to delete version id=${ver_id} tags=[${tags_str}] (HTTP ${del_status}): $(cat "${del_body}")" >&2
            had_error=true
            ;;
    esac
done < <(jq -c '.delete[]' <<< "${classified_json}")

echo "EOL cleanup summary: variants=${EOL_VARIANTS} deleted=${deleted_count} dry_run=${dry_run_count} skipped_mixed=${skipped_mixed_count} skipped_protected=${skipped_protected_count} had_error=${had_error}"

if [ -n "${GITHUB_STEP_SUMMARY}" ]; then
    {
        echo "### EOL Distro Cleanup"
        echo ""
        echo "- **Image repository:** \`${IMAGE_REPO}\`"
        echo "- **EOL variants:** \`${EOL_VARIANTS}\`"
        echo "- **Dry run:** \`${DRY_RUN}\`"
        echo "- **Deleted versions:** ${deleted_count}"
        if [ "${dry_run_count}" -gt 0 ]; then
            echo "- **Would delete (dry run):** ${dry_run_count}"
        fi
        echo "- **Skipped (mixed active + EOL tags):** ${skipped_mixed_count}"
        echo "- **Skipped (protected / >5,000 downloads):** ${skipped_protected_count}"
        if [ "${had_error}" = "true" ]; then
            echo "- **Status:** Failed (see logs for errors)"
        else
            echo "- **Status:** Completed"
        fi
        echo ""
    } >> "${GITHUB_STEP_SUMMARY}"
fi

if [ "${had_error}" = "true" ]; then
    exit 1
fi
