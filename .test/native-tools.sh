#!/bin/bash
# Native mode job tools: the image's pinned Node.js in bin/tools/node, gh from bin/tools and
# a C toolchain from the package manager, all ahead of the service's PATH. Downloads and
# package managers are replaced by recorders; nothing on the host changes.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
FIXTURE=$(mktemp -d "${TMPDIR:-/tmp}/runner-native-tools.XXXXXX")
FIXTURE=$(cd "$FIXTURE" && pwd -P)
trap 'rm -rf "$FIXTURE"' EXIT
assert() { "$@" || { printf 'FAIL: %s\n' "$*" >&2; exit 1; }; }
refute() { if "$@"; then printf 'FAIL: unexpectedly true: %s\n' "$*" >&2; exit 1; fi; }
sed '/^if \[ -t 0 \]/,$d' "$REPO/linux/install.sh" > "$FIXTURE/install.sh"

# The Dockerfile holds the only Node.js pin set, for both architectures.
for key in NODE_VERSION NODE_SHA256_AMD64 NODE_SHA256_ARM64; do assert grep -Eq "^ARG $key=" "$REPO/linux/Dockerfile"; done

# Node.js: pinned download, SHA-256 check, readable tree, mirror by region.
(
    . "$FIXTURE/install.sh"
    command -v sha256sum >/dev/null || sha256_file() { shasum -a 256 "$1" | awk '{print $1}'; }
    step() { :; }
    root=$FIXTURE/root; arch=x64; root_install=false
    mkdir -p "$root/bin/tools" "$root/bin/.cache" "$root/conf"
    cp "$REPO/linux/docker.sh" "$root/bin/docker.sh"
    version=v22.24.0
    # A stand-in archive with private modes, pinned the way the Dockerfile pins the real one.
    make_archive() {
        rm -rf "$FIXTURE/pkg"; mkdir -p "$FIXTURE/pkg/node-$version-linux-$1/bin" "$FIXTURE/pkg/node-$version-linux-$1/lib"
        printf '#!/bin/sh\necho %s\n' "$version" > "$FIXTURE/pkg/node-$version-linux-$1/bin/node"
        chmod 700 "$FIXTURE/pkg/node-$version-linux-$1/bin/node" "$FIXTURE/pkg/node-$version-linux-$1/lib"
        (cd "$FIXTURE/pkg" && tar -czf "$FIXTURE/node.tar.gz" "node-$version-linux-$1")
    }
    pin() { printf 'ARG NODE_VERSION=%s\nARG NODE_SHA256_AMD64=%s\nARG NODE_SHA256_ARM64=%s\n' "$version" "$1" "$2" > "$root/bin/Dockerfile"; }
    download() { printf '%s %s\n' "$1" "$2" >> "$FIXTURE/downloads"; cp "$FIXTURE/node.tar.gz" "$2"; }
    make_archive x64; pin "$(sha256_file "$FIXTURE/node.tar.gz")" "$(printf '%064d' 0)"
    export LOCAL_RUNNER_REGION=global
    install_native_node
    assert grep -q "^https://nodejs.org/dist/$version/node-$version-linux-x64.tar.gz $root/bin/.cache/" "$FIXTURE/downloads"
    assert [ "$("$root/bin/tools/node/bin/node")" = "$version" ]
    assert [ -z "$(find "$root/bin/tools/node" ! -perm -o=r -print)" ]
    assert [ -z "$(ls -A "$root/bin/.cache")" ]
    # The same version is kept without a download.
    : > "$FIXTURE/downloads"; install_native_node; refute [ -s "$FIXTURE/downloads" ]
    # Mainland China downloads the same bytes from npmmirror.
    rm -rf "$root/bin/tools/node"; LOCAL_RUNNER_REGION=cn install_native_node
    assert grep -q "^https://npmmirror.com/mirrors/node/$version/node-$version-linux-x64.tar.gz " "$FIXTURE/downloads"
    # A changed archive is refused and leaves the installed build in place.
    printf '#!/bin/sh\necho v0.0.0\n' > "$root/bin/tools/node/bin/node"
    printf 'tampered' >> "$FIXTURE/node.tar.gz"
    if install_native_node 2> "$FIXTURE/err"; then echo 'Installed an archive with the wrong SHA-256' >&2; exit 1; fi
    assert grep -q 'SHA-256' "$FIXTURE/err"
    assert [ "$("$root/bin/tools/node/bin/node")" = v0.0.0 ]
    assert [ -z "$(ls -A "$root/bin/.cache")" ]
    # Under a root installation the archive is verified outside the job-writable cache.
    make_archive x64; pin "$(sha256_file "$FIXTURE/node.tar.gz")" "$(printf '%064d' 0)"
    root_install=true; : > "$FIXTURE/downloads"; install_native_node
    assert grep -q " $root/conf/node\." "$FIXTURE/downloads"
    assert [ -z "$(find "$root/conf" -name 'node.*' -print)" ]
    root_install=false
    # arm64 uses its own pin.
    rm -rf "$root/bin/tools/node"; make_archive arm64; pin "$(printf '%064d' 0)" "$(sha256_file "$FIXTURE/node.tar.gz")"
    arch=arm64; : > "$FIXTURE/downloads"; install_native_node
    assert grep -q "node-$version-linux-arm64.tar.gz " "$FIXTURE/downloads"
    # A missing pin is an error, never an unverified download.
    printf 'ARG NODE_VERSION=%s\n' "$version" > "$root/bin/Dockerfile"; rm -rf "$root/bin/tools/node"; : > "$FIXTURE/downloads"
    if install_native_node 2> "$FIXTURE/err"; then echo 'Installed Node.js without a pin' >&2; exit 1; fi
    assert grep -q 'pin is missing' "$FIXTURE/err"
    refute [ -s "$FIXTURE/downloads" ]
)

# C toolchain: nothing when cc and make exist; otherwise the host's package manager.
(
    . "$FIXTURE/install.sh"
    step() { :; }
    privileged() { printf '%s\n' "$*" >> "$FIXTURE/privileged"; }
    command() { if [ "$1" = -v ]; then case " $have " in *" $2 "*) return 0 ;; *) return 1 ;; esac; fi; builtin command "$@"; }
    have='cc make apt-get'; : > "$FIXTURE/privileged"; install_native_build_tools; refute [ -s "$FIXTURE/privileged" ]
    have='make apt-get'; install_native_build_tools
    assert grep -Fxq 'env DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential' "$FIXTURE/privileged"
    have='cc dnf'; : > "$FIXTURE/privileged"; install_native_build_tools
    assert grep -Fxq 'dnf install -y gcc gcc-c++ make' "$FIXTURE/privileged"
    have='yum'; : > "$FIXTURE/privileged"; install_native_build_tools
    assert grep -Fxq 'yum install -y gcc gcc-c++ make' "$FIXTURE/privileged"
    have=''; if install_native_build_tools 2> "$FIXTURE/err"; then echo 'Claimed a toolchain without a package manager' >&2; exit 1; fi
    assert grep -q 'Install gcc and make' "$FIXTURE/err"
)

# The service lists the job tools ahead of its own PATH.
(
    . "$FIXTURE/install.sh"
    assert [ "$(native_job_path '/opt/runner x' /usr/local/bin:/usr/bin:/bin)" = '/opt/runner x/bin/tools/node/bin:/opt/runner x/bin/tools:/usr/local/bin:/usr/bin:/bin' ]
)
printf 'PASS Native mode job tools: pinned Node.js, gh on PATH, C toolchain\n'
