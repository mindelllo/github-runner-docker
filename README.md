# GitHub Actions Runner (Docker)

Run self-hosted [GitHub Actions](https://docs.github.com/en/actions/hosting-your-own-runners) runners using Docker and Docker Compose. This project packages the official GitHub Actions runner on top of a minimal `ubuntu:24.04` image — no language or mobile toolchains are pre-installed, so each workflow installs exactly what it needs.

## Features

- **Scalable self-hosted runners**: Run one or multiple runner replicas with Docker Compose (`GHA_REPLICAS`).
- **Repository & organization support**: Register runners at either the repository (`REPO`) or organization (`ORG`) level.
- **Minimal Ubuntu base image**: Built on `ubuntu:24.04` with only the runner dependencies and core CLI tools. Workflows install their own runtimes and packages using passwordless `sudo`, GitHub `setup-*` actions, or `container:` jobs.
- **Docker-out-of-Docker support**: Mounts `/var/run/docker.sock` and includes the Docker CLI, Buildx, and Compose plugins. On startup, the container syncs the socket's group permissions for the non-root `runner` user before dropping privileges via `gosu`.
- **Workflow `container:` job compatibility**: Bind-mounts `RUNNER_BASE_DIR` at the same absolute path on both host and container (`/opt/actions-runner` by default) and normalizes `_work` directory ownership via `ACTIONS_RUNNER_HOOK_JOB_STARTED` and `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` hooks (`fix-work-permissions.sh`).
- **Automatic lifecycle management**: Registers each runner automatically on startup and gracefully deregisters and cleans up its working directory on `SIGINT`/`SIGTERM`.

## Prerequisites

- [Docker Engine](https://docs.docker.com/engine/install/) with the Docker Compose plugin (`docker compose`).
- A GitHub Personal Access Token (PAT) permitted to manage self-hosted runners:
  - **Repository runner**: `repo` scope (classic PAT) or equivalent fine-grained PAT permissions.
  - **Organization runner**: `admin:org` scope (classic PAT) or equivalent fine-grained PAT permissions.

> **Note:** [docker-compose.yml](docker-compose.yml) currently includes the volume mount `${HOME}/Downloads/Xcode_27.3.xip:/opt/xcode/Xcode_27.3.xip`. Remove or adjust that line if you do not have that file locally.

## Quick Start

1. **Create your environment file** from the template:

   ```bash
   cp .env.example .env
   ```

2. **Configure `.env`** with your GitHub token and target repository (`REPO=owner/repo`) or organization (`ORG=org-name`):

   ```env
   REPO=owner/repo
   TOKEN=<your-github-personal-access-token>
   GHA_REPLICAS=1
   RUNNER_BASE_DIR=/opt/actions-runner
   ```

   `.env` is listed in [.gitignore](.gitignore) and should never be committed.

3. **Build and start the runner(s):**

   ```bash
   docker compose up -d --build
   ```

4. **Check logs:**

   ```bash
   docker compose logs -f
   ```

5. **Stop and deregister the runner(s):**

   ```bash
   docker compose down
   ```

## Configuration

| Variable | Required | Default | Description |
| --- | --- | --- | --- |
| `TOKEN` | Yes | — | GitHub PAT used to request runner registration and removal tokens from the GitHub API. |
| `REPO` | Yes (unless `ORG` is set) | — | Target repository in `owner/repo` format. |
| `ORG` | No | — | Target GitHub organization name. Takes precedence over `REPO` if both are set. |
| `GHA_REPLICAS` | No | `1` | Number of runner container replicas to launch with Docker Compose. |
| `RUNNER_BASE_DIR` | No | `/opt/actions-runner` | Non-root absolute path bind-mounted identically on host and container; each replica runs inside `${RUNNER_BASE_DIR}/<hostname>`. |

## Minimal Base Image & Build Arguments

The [Dockerfile](Dockerfile) is based on `ubuntu:24.04` and installs only the essentials:

- GitHub Actions Runner and its runtime dependencies (`bin/installdependencies.sh`)
- `ca-certificates`, `curl`, `git`, `gnupg`, `gosu`, `jq`, and `sudo`
- Docker CLI (`docker-ce-cli`), `docker-buildx-plugin`, and `docker-compose-plugin`
- A non-root `runner` user with passwordless `sudo` so workflows can install packages at runtime
- `git config --system --add safe.directory '*'`

The runner version can be customized via a Docker build argument (`ARG`):

| Build Arg | Default |
| --- | --- |
| `RUNNER_VERSION` | `2.339.1` |

## How It Works

1. **Privileged initialization ([start.sh](start.sh), copied to `/usr/local/bin/start.sh`)**: Starts as `root` to validate `RUNNER_BASE_DIR`, align the `runner` user with the `/var/run/docker.sock` group ID, copy a clean runner installation from `/opt/actions-runner-image` into `${RUNNER_BASE_DIR}/<hostname>`, and set permissions.
2. **Privilege drop**: Switches to the non-root `runner` user using `gosu`, since the GitHub Actions runner cannot run as `root`.
3. **Registration**: Uses `TOKEN` to fetch a short-lived registration token from the GitHub API and runs `./config.sh --unattended --replace`.
4. **Execution & job hooks**: Runs `./run.sh`. Before and after each job, [fix-work-permissions.sh](fix-work-permissions.sh) ensures files under `_work` remain owned by `runner:runner` with user read/write/execute permissions on directories.
5. **Cleanup**: On `SIGINT` or `SIGTERM`, requests a removal token from the GitHub API, runs `./config.sh remove --unattended`, and deletes `${RUNNER_BASE_DIR}/<hostname>`.

## License

This project is licensed under the MIT License — see [LICENSE](LICENSE) for details.
