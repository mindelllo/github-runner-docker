ARG UBUNTU_VERSION=26.04
FROM ubuntu:${UBUNTU_VERSION}

ARG UBUNTU_VERSION
ARG TARGETARCH
ARG RUNNER_VERSION=2.339.1
ARG RUNNER_SHA256=""
ARG DEBIAN_FRONTEND=noninteractive

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

LABEL org.opencontainers.image.title="GitHub Actions Self-Hosted Runner" \
      org.opencontainers.image.description="Minimal multi-arch Ubuntu ${UBUNTU_VERSION} LTS Docker image for GitHub Actions self-hosted runners with Docker-out-of-Docker support." \
      org.opencontainers.image.source="https://github.com/mindelllo/github-runner-docker" \
      org.opencontainers.image.base.name="docker.io/library/ubuntu:${UBUNTU_VERSION}" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${RUNNER_VERSION}"

# Install minimal base tools required by the runner, startup scripts, and workflows
RUN apt-get update \
    && apt-get install -qq -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        gnupg \
        gosu \
        jq \
        openssh-client \
        unzip \
        sudo \
    && rm -rf /var/lib/apt/lists/*

# Install Docker CLI (with Buildx and Compose plugins) for docker.sock access
RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
    && chmod a+r /etc/apt/keyrings/docker.asc \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") stable" \
        > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -qq -y --no-install-recommends \
        docker-ce-cli \
        docker-buildx-plugin \
        docker-compose-plugin \
    && rm -rf /var/lib/apt/lists/*

# Disable git safe directory check as this is causing GHA to fail on GH Runners
RUN git config --system --add safe.directory '*'

# Create a non-root runner user with passwordless sudo so workflows can install dependencies
# (do not hardcode UID 1000 since Ubuntu 24.04+ already assigns it to the default 'ubuntu' user)
RUN useradd -m -s /bin/bash runner \
    && echo "runner ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/runner \
    && chmod 0440 /etc/sudoers.d/runner

ENV RUNNER_IMAGE_DIR=/opt/actions-runner-image
ENV RUNNER_BASE_DIR=/opt/actions-runner
ENV RUNNER_USER=runner

RUN case "${TARGETARCH:-amd64}" in \
        amd64) RUNNER_ARCH="x64" ;; \
        arm64) RUNNER_ARCH="arm64" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && mkdir -p "${RUNNER_IMAGE_DIR}" \
    && TARBALL="actions-runner-linux-${RUNNER_ARCH}-${RUNNER_VERSION}.tar.gz" \
    && TARBALL_PATH="/tmp/${TARBALL}" \
    && curl -fsSL -o "${TARBALL_PATH}" "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${TARBALL}" \
    && if [ -n "${RUNNER_SHA256}" ]; then echo "${RUNNER_SHA256}  ${TARBALL_PATH}" | sha256sum -c -; fi \
    && tar -xzf "${TARBALL_PATH}" -C "${RUNNER_IMAGE_DIR}" \
    && rm -f "${TARBALL_PATH}" \
    && test -x "${RUNNER_IMAGE_DIR}/bin/Runner.Listener" \
    && find "${RUNNER_IMAGE_DIR}/externals" -maxdepth 3 -path '*/node*/bin/node' ! -path '*_alpine*' -type f -executable | grep -q .

RUN "${RUNNER_IMAGE_DIR}/bin/installdependencies.sh" \
    && rm -rf /var/lib/apt/lists/*

ENV ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/libexec/actions-runner/fix-work-permissions.sh
ENV ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/libexec/actions-runner/fix-work-permissions.sh

COPY --chmod=755 scripts/fix-work-permissions.sh /usr/local/libexec/actions-runner/fix-work-permissions.sh
COPY --chmod=755 scripts/start.sh /usr/local/bin/start.sh

# start.sh begins as root to sync /var/run/docker.sock group permissions for runner,
# then drops privileges to runner via gosu since the runner cannot run as root
ENTRYPOINT ["/usr/local/bin/start.sh"]
