# Runtime image for Docker mode: the Shell supervisor, the official Runner and jobs.
# Built locally by linux/docker.sh; the Runner itself is mounted from the host.
ARG BASE_IMAGE=ubuntu:22.04
FROM ${BASE_IMAGE}
ARG UBUNTU_MIRROR=
ARG DOCKER_MIRROR=https://download.docker.com
# GitHub-hosted runners ship the gh CLI, Node.js and a C toolchain (gcc, make), and
# workflows written for them expect all three, so this image provides them too.
# Node.js is pinned by SHA-256, so any mirror of the official dist directory serves
# the same bytes. node-shasums.txt pins every platform's build; docker.sh passes its Linux
# entries, and these defaults mirror them for direct builds (.test/docker.sh checks).
ARG NODE_MIRROR=https://nodejs.org/dist
ARG NODE_VERSION=v22.24.0
ARG NODE_SHA256_AMD64=041b90ba23e6cdf953295aa9eb437e4eba1e161eb492d52b63c1860ae428a463
ARG NODE_SHA256_ARM64=c43161714546e5d65752727747aa2cec49248b03429bc26d406a8c1b097cee85
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8
RUN set -eux; \
    if [ -n "$UBUNTU_MIRROR" ]; then \
        sed -i -E "s#https?://(archive|security)\.ubuntu\.com/ubuntu/?#${UBUNTU_MIRROR}/ubuntu/#g; s#https?://ports\.ubuntu\.com/ubuntu-ports/?#${UBUNTU_MIRROR}/ubuntu-ports/#g" /etc/apt/sources.list; \
    fi; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        bash ca-certificates curl git git-lfs gnupg jq procps tar gzip bzip2 xz-utils zip unzip \
        openssh-client rsync wget file python3 util-linux sudo build-essential \
        libicu70 libkrb5-3 libssl3 liblttng-ust1 zlib1g; \
    install -m 0755 -d /etc/apt/keyrings; \
    curl -fsSL --retry 3 "$DOCKER_MIRROR/linux/ubuntu/gpg" -o /etc/apt/keyrings/docker.asc; \
    chmod a+r /etc/apt/keyrings/docker.asc; \
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] %s/linux/ubuntu jammy stable\n' "$(dpkg --print-architecture)" "$DOCKER_MIRROR" > /etc/apt/sources.list.d/docker.list; \
    curl -fsSL --retry 3 https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli-archive-keyring.gpg; \
    chmod a+r /etc/apt/keyrings/githubcli-archive-keyring.gpg; \
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main\n' "$(dpkg --print-architecture)" > /etc/apt/sources.list.d/github-cli.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends docker-ce-cli docker-buildx-plugin docker-compose-plugin gh; \
    rm -rf /var/lib/apt/lists/*; \
    case "$(dpkg --print-architecture)" in \
        amd64) node_arch=x64; node_sha256=$NODE_SHA256_AMD64 ;; \
        arm64) node_arch=arm64; node_sha256=$NODE_SHA256_ARM64 ;; \
        *) echo "No pinned Node.js build for $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac; \
    node_archive="node-$NODE_VERSION-linux-$node_arch.tar.gz"; \
    curl -fsSL --retry 3 "$NODE_MIRROR/$NODE_VERSION/$node_archive" -o "/tmp/$node_archive"; \
    echo "$node_sha256  /tmp/$node_archive" | sha256sum -c -; \
    tar -xzf "/tmp/$node_archive" -C /usr/local --strip-components=1 --no-same-owner \
        --exclude CHANGELOG.md --exclude LICENSE --exclude README.md; \
    rm -f "/tmp/$node_archive"; \
    gh --version; node --version; npm --version; cc --version; make --version
