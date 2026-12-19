# GitHub Actions Runner (Docker)

Multi-architecture (`linux/amd64` and `linux/arm64`) Docker images for self-hosted [GitHub Actions](https://docs.github.com/en/actions/hosting-your-own-runners) runners, published automatically to **GitHub Container Registry (`ghcr.io/mindelllo/github-runner-docker`)** for every stable release of `actions/runner`.

Built on top of a minimal `ubuntu:24.04` image — no language or mobile toolchains are pre-installed, so each workflow installs exactly what it needs.

## Features

- **Pre-built multi-arch images**: Automatically built and published to GHCR for `linux/amd64` and `linux/arm64` with OCI labels, SBOM, and BuildKit provenance attestations.
- **Automated release tracking**: A scheduled CI/CD workflow checks `actions/runner` releases every 6 hours and publishes new stable versions with safe semantic tags.
- **Scalable self-hosted runners**: Run one or multiple runner replicas with Docker Compose (`GHA_REPLICAS`).
- **Repository & organization support**: Register runners at either the repository (`REPO`) or organization (`ORG`) level.
- **Docker-out-of-Docker support**: Mounts `/var/run/docker.sock` and includes Docker CLI, Buildx, and Compose plugins. On startup, the container aligns the socket's group permissions for the non-root `runner` user before dropping privileges via `gosu`.
- **Workflow `container:` job compatibility**: Bind-mounts `RUNNER_BASE_DIR` at the same absolute path on both host and container (`/opt/actions-runner` by default), validates that the bundled Node runtime is executable, and normalizes `_work` ownership via `ACTIONS_RUNNER_HOOK_JOB_STARTED` and `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` hooks.
- **Immutable & hardened runtime**: Disables runner self-update by default (`RUNNER_DISABLE_UPDATE=true`), avoids logging tokens, validates GitHub API responses, and gracefully deregisters and cleans up on `SIGINT`/`SIGTERM`.

## Prerequisites

- [Docker Engine](https://docs.docker.com/engine/install/) with the Docker Compose plugin (`docker compose`).
- A GitHub Personal Access Token (PAT) permitted to manage self-hosted runners:
  - **Repository runner**: `repo` scope (classic PAT) or equivalent fine-grained PAT permissions.
  - **Organization runner**: `admin:org` scope (classic PAT) or equivalent fine-grained PAT permissions.
- If the GHCR package is private, authenticate first with `docker login ghcr.io`.

## Quick Start

1. **Create your environment file** from the template:

   ```bash
   cp .env.example .env
   ```

2. **Configure `.env`** with your GitHub token and target repository (`REPO=owner/repo`) or organization (`ORG=org-name`):

   ```env
   RUNNER_IMAGE=ghcr.io/mindelllo/github-runner-docker
   RUNNER_VERSION=latest
   REPO=owner/repo
   TOKEN=<your-github-personal-access-token>
   GHA_REPLICAS=1
   RUNNER_BASE_DIR=/opt/actions-runner
   ```

   `.env` is listed in [.gitignore](.gitignore) and must never be committed.

3. **Pull the image and start the runner(s):**

   ```bash
   docker compose pull
   docker compose up -d
   ```

4. **Check logs:**

   ```bash
   docker compose logs -f
   ```

5. **Stop and deregister the runner(s):**

   ```bash
   docker compose down
   ```

## Image Tags

Images are published to `ghcr.io/mindelllo/github-runner-docker` for `linux/amd64` and `linux/arm64`.

For a stable release `X.Y.Z` (for example, `2.339.1`):

| Tag | When Applied | Recommended Use |
| --- | --- | --- |
| `2.339.1` | Always | Exact version pin in production (`RUNNER_VERSION=2.339.1`) |
| `2.339.1-ubuntu24.04` | Always | Exact version and base OS pin |
| `2.339` | Highest patch of `2.339.x` | Track patch updates within a minor release |
| `2` | Latest stable release only | Track the latest major release |
| `latest` | Latest stable release only | Default dynamic tracking |

Backfilling or manually rebuilding an older version never overwrites `latest` or the major tag.

## Configuration

| Variable | Required | Default | Description |
| --- | --- | --- | --- |
| `RUNNER_IMAGE` | No | `ghcr.io/mindelllo/github-runner-docker` | Container image repository used by `docker-compose.yml`. |
| `RUNNER_VERSION` | No | `latest` | Image tag to pull (or `RUNNER_VERSION` build arg when using `docker-compose.build.yml`). |
| `TOKEN` | Yes | — | GitHub PAT used to request runner registration and removal tokens. Never printed to logs. |
| `REPO` | Yes (unless `ORG` is set) | — | Target repository in `owner/repo` format. |
| `ORG` | No | — | Target GitHub organization name. Takes precedence over `REPO` if both are set. |
| `GHA_REPLICAS` | No | `1` | Number of runner container replicas to launch with Docker Compose. |
| `RUNNER_BASE_DIR` | No | `/opt/actions-runner` | Non-root absolute path bind-mounted identically on host and container; each replica runs inside `${RUNNER_BASE_DIR}/<hostname>`. |
| `RUNNER_NAME` | No | — | Explicit runner name passed to `--name`. |
| `RUNNER_NAME_PREFIX` | No | — | Prefix used to form `<prefix>-<hostname>` when `RUNNER_NAME` is not set. |
| `RUNNER_LABELS` | No | — | Comma-separated custom labels passed to `--labels`. |
| `RUNNER_GROUP` | No | — | Runner group passed to `--runnergroup`. |
| `RUNNER_WORKDIR` | No | — | Custom work directory name passed to `--work`. |
| `RUNNER_EPHEMERAL` | No | `false` | Set to `true` or `1` to pass `--ephemeral` (run a single job and exit). |
| `RUNNER_DISABLE_UPDATE` | No | `true` | Passes `--disableupdate` so containerized runners stay pinned to the image version. Set to `false` to re-enable auto-updates. |

## Custom Local Volumes (`docker-compose.override.yml`)

To attach host-specific files or caches (for example, local tool archives or SDK caches) without modifying [docker-compose.yml](docker-compose.yml), create a git-ignored `docker-compose.override.yml`:

```yaml
services:
  runner:
    volumes:
      - path/to/file:/path/to/container/file:ro
```

Docker Compose loads `docker-compose.override.yml` automatically.

## Local Build & Testing

Use [docker-compose.build.yml](docker-compose.build.yml) to build from the isolated [docker/](docker/) context:

```bash
docker compose -f docker-compose.yml -f docker-compose.build.yml up -d --build
```

Run the automated smoke test against a locally built image:

```bash
docker build -t github-runner-docker:smoke-test -f docker/Dockerfile ./docker
./scripts/smoke-test.sh github-runner-docker:smoke-test
```

Preview which `actions/runner` versions the release pipeline would build (dry run):

```bash
IMAGE_REPO=ghcr.io/mindelllo/github-runner-docker SYNC_COUNT=3 DRY_RUN=true ./scripts/resolve-versions.sh
```

## Repository Structure

```text
.
├── .github/
│   ├── dependabot.yml                 # Weekly updates for GitHub Actions and docker/Dockerfile
│   └── workflows/
│       ├── ci.yml                     # Lint (Hadolint, ShellCheck, Compose) + build + smoke test
│       └── publish.yml                # Automated version sync, rebuilds on main, and manual dispatch
├── docker/
│   ├── .dockerignore                  # Isolated build context
│   ├── Dockerfile                     # Multi-arch Ubuntu 24.04 image with OCI labels
│   └── scripts/
│       ├── fix-work-permissions.sh    # Job hook normalizing _work ownership
│       └── start.sh                   # Hardened entrypoint (Docker socket sync, gosu, API registration)
├── scripts/
│   ├── resolve-versions.sh            # Discovers actions/runner releases and computes safe tags
│   └── smoke-test.sh                  # Verifies image tools, runner binary, Node runtime, and entrypoint
├── docker-compose.yml                 # Production compose consuming GHCR images
├── docker-compose.build.yml           # Local build override
└── .env.example                       # Environment template
```

## CI/CD Pipelines

- **[.github/workflows/ci.yml](.github/workflows/ci.yml)**: Runs on pull requests to `main` and pushes to non-`main` branches. Runs Hadolint, ShellCheck, `docker compose config --quiet`, builds `linux/amd64`, and executes `./scripts/smoke-test.sh`.
- **[.github/workflows/publish.yml](.github/workflows/publish.yml)**:
  - **Schedule (`0 */6 * * *`)**: Checks the latest `actions/runner` stable releases (default `5`, configurable via repository variable `SYNC_VERSIONS_COUNT`) and builds/pushes any version not yet present in GHCR.
  - **Push to `main`** (changes under `docker/**`, `publish.yml`, `resolve-versions.sh`, or `smoke-test.sh`): Force-rebuilds the latest active version(s) (default `1`, configurable via `ACTIVE_REBUILD_COUNT`).
  - **Manual (`workflow_dispatch`)**: Supports specifying an exact `runner_version`, custom `sync_count`, and `force_rebuild`.
  - Runs smoke tests on `linux/amd64` before publishing, then pushes multi-arch images (`linux/amd64,linux/arm64`) with SBOM/provenance and verifies the published manifest with `docker buildx imagetools inspect`.

## How It Works

1. **Privileged initialization ([docker/scripts/start.sh](docker/scripts/start.sh))**: Starts as `root` to validate `RUNNER_BASE_DIR`, align the `runner` user with the `/var/run/docker.sock` GID, copy a clean runner installation from `/opt/actions-runner-image` into `${RUNNER_BASE_DIR}/<hostname>`, and verify that `bin/Runner.Listener` and a bundled `externals/node*/bin/node` runtime (required for `container:` jobs) are executable.
2. **Privilege drop**: Switches to the non-root `runner` user via `gosu`.
3. **Registration**: Uses `TOKEN` with `Authorization: Bearer` to fetch a short-lived registration token from the GitHub API and runs `./config.sh --unattended --replace`.
4. **Execution & job hooks**: Runs `./run.sh`. Before and after each job, [docker/scripts/fix-work-permissions.sh](docker/scripts/fix-work-permissions.sh) ensures files under `_work` remain owned by `runner:runner` with user read/write/execute permissions on directories.
5. **Cleanup**: On `SIGINT` or `SIGTERM`, stops the runner process, requests a removal token, runs `./config.sh remove --unattended`, and deletes `${RUNNER_BASE_DIR}/<hostname>`.

## License

This project is licensed under the MIT License — see [LICENSE](LICENSE) for details.
