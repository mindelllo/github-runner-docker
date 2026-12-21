ARG ALPINE_VERSION=3.25
FROM alpine:${ALPINE_VERSION}

ARG ALPINE_VERSION
ARG TARGETARCH
ARG RUNNER_VERSION=2.339.1
ARG RUNNER_SHA256=""

LABEL org.opencontainers.image.title="GitHub Actions Self-Hosted Runner" \
      org.opencontainers.image.description="Minimal multi-arch Alpine ${ALPINE_VERSION} Docker image for GitHub Actions self-hosted runners with Docker-out-of-Docker support." \
      org.opencontainers.image.source="https://github.com/mindelllo/github-runner-docker" \
      org.opencontainers.image.base.name="docker.io/library/alpine:${ALPINE_VERSION}" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${RUNNER_VERSION}"

# Install minimal base tools, GNU utilities expected by shared scripts, and .NET/glibc compatibility libs
RUN apk add --no-cache \
        bash \
        ca-certificates \
        coreutils \
        curl \
        findutils \
        gcompat \
        git \
        gosu \
        icu-libs \
        jq \
        krb5-libs \
        libgcc \
        libintl \
        libssl3 \
        libstdc++ \
        musl-utils \
        nodejs \
        openssh-client \
        shadow \
        sudo \
        tar \
        unzip \
        zlib

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Install Docker CLI (with Buildx and Compose plugins), configure git, and create non-root runner user
RUN apk add --no-cache \
        docker-cli \
        docker-cli-buildx \
        docker-cli-compose \
    && git config --system --add safe.directory '*' \
    && useradd -m -s /bin/bash runner \
    && mkdir -p /etc/sudoers.d \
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

COPY --chmod=755 scripts/alpine-node-wrapper.sh /tmp/alpine-node-wrapper.sh

RUN find "${RUNNER_IMAGE_DIR}/externals" -maxdepth 3 -path '*/node*/bin/node' ! -path '*_alpine*' -type f -executable \
    | while IFS= read -r node_bin; do \
        mv "${node_bin}" "${node_bin}.glibc" \
        && cp /tmp/alpine-node-wrapper.sh "${node_bin}" \
        && chmod 0755 "${node_bin}"; \
    done \
    && rm -f /tmp/alpine-node-wrapper.sh

ENV ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/libexec/actions-runner/fix-work-permissions.sh
ENV ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/libexec/actions-runner/fix-work-permissions.sh

COPY --chmod=755 scripts/fix-work-permissions.sh /usr/local/libexec/actions-runner/fix-work-permissions.sh
COPY --chmod=755 scripts/start.sh /usr/local/bin/start.sh

# start.sh begins as root to sync /var/run/docker.sock group permissions for runner,
# then drops privileges to runner via gosu since the runner cannot run as root
ENTRYPOINT ["/usr/local/bin/start.sh"]
