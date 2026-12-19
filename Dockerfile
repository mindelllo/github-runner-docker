FROM ubuntu:24.04

ARG RUNNER_VERSION=2.339.1
ARG DEBIAN_FRONTEND=noninteractive

# Install minimal base tools required by the runner, startup scripts, and workflows
RUN apt-get update \
    && apt-get install -qq -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        gnupg \
        gosu \
        jq \
        unzip \
        sudo \
    && rm -rf /var/lib/apt/lists/*

# Install Docker CLI (with Buildx and Compose plugins) for docker.sock access
RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
    && chmod a+r /etc/apt/keyrings/docker.asc \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo ${UBUNTU_CODENAME:-$VERSION_CODENAME}) stable" \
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
# (do not hardcode UID 1000 since ubuntu:24.04 already assigns it to the default 'ubuntu' user)
RUN useradd -m -s /bin/bash runner \
    && echo "runner ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/runner \
    && chmod 0440 /etc/sudoers.d/runner

ENV RUNNER_IMAGE_DIR=/opt/actions-runner-image
ENV RUNNER_BASE_DIR=/opt/actions-runner
ENV RUNNER_USER=runner

RUN mkdir -p "${RUNNER_IMAGE_DIR}" \
    && cd "${RUNNER_IMAGE_DIR}" \
    && curl -fsSL -O "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
    && tar xzf "./actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
    && rm -f "./actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
    && test -x "${RUNNER_IMAGE_DIR}/externals/node24/bin/node"

RUN "${RUNNER_IMAGE_DIR}/bin/installdependencies.sh" \
    && rm -rf /var/lib/apt/lists/*

ENV ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/libexec/actions-runner/fix-work-permissions.sh
ENV ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/libexec/actions-runner/fix-work-permissions.sh

COPY fix-work-permissions.sh /usr/local/libexec/actions-runner/fix-work-permissions.sh
COPY start.sh /usr/local/bin/start.sh

RUN chmod 755 /usr/local/libexec/actions-runner/fix-work-permissions.sh \
    && chmod 755 /usr/local/bin/start.sh

# start.sh begins as root to sync /var/run/docker.sock group permissions for runner,
# then drops privileges to runner via gosu since the runner cannot run as root
ENTRYPOINT ["/usr/local/bin/start.sh"]
