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

# node-shasums.txt is the one Node.js pin list (official SHASUMS256 lines) for every platform.
assert [ "$(grep -Ec '^[0-9a-f]{64}  node-v[0-9.]+-(linux|darwin)-(x64|arm64)[.]tar[.]gz$|^[0-9a-f]{64}  node-v[0-9.]+-win-(x64|arm64)[.]zip$' "$REPO/node-shasums.txt")" = 6 ]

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
    pin() { printf '%s  node-%s-linux-x64.tar.gz\n%s  node-%s-linux-arm64.tar.gz\n' "$1" "$version" "$2" "$version" > "$root/bin/node-shasums.txt"; }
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
    grep -v -- '-linux-arm64' "$root/bin/node-shasums.txt" > "$FIXTURE/pins" && mv "$FIXTURE/pins" "$root/bin/node-shasums.txt"
    rm -rf "$root/bin/tools/node"; : > "$FIXTURE/downloads"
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
# macOS: the darwin build from the same pin list, and Xcode's tools through softwareupdate.
sed '/^if \[ -t 0 \]/,$d' "$REPO/macos/install.sh" > "$FIXTURE/macos-install.sh"
(
    . "$FIXTURE/macos-install.sh"
    step() { :; }
    root=$FIXTURE/mac; arch=arm64; version=v22.24.0
    mkdir -p "$root/bin/tools" "$root/bin/.cache"
    rm -rf "$FIXTURE/pkg"; mkdir -p "$FIXTURE/pkg/node-$version-darwin-arm64/bin"
    printf '#!/bin/sh\necho %s\n' "$version" > "$FIXTURE/pkg/node-$version-darwin-arm64/bin/node"; chmod 700 "$FIXTURE/pkg/node-$version-darwin-arm64/bin/node"
    (cd "$FIXTURE/pkg" && tar -czf "$FIXTURE/node.tar.gz" "node-$version-darwin-arm64")
    printf '%s  node-%s-darwin-arm64.tar.gz\n%064d  node-%s-darwin-x64.tar.gz\n' "$(sha256_file "$FIXTURE/node.tar.gz")" "$version" 0 "$version" > "$root/bin/node-shasums.txt"
    download() { printf '%s %s\n' "$1" "$2" >> "$FIXTURE/mac-downloads"; cp "$FIXTURE/node.tar.gz" "$2"; }
    LOCAL_RUNNER_REGION=global install_job_node
    assert grep -q "^https://nodejs.org/dist/$version/node-$version-darwin-arm64.tar.gz " "$FIXTURE/mac-downloads"
    assert [ "$("$root/bin/tools/node/bin/node")" = "$version" ]
    assert [ -z "$(find "$root/bin/tools/node" ! -perm -o=r -print)" ]
    : > "$FIXTURE/mac-downloads"; LOCAL_RUNNER_REGION=global install_job_node; refute [ -s "$FIXTURE/mac-downloads" ]
    rm -rf "$root/bin/tools/node"; LOCAL_RUNNER_REGION=cn install_job_node
    assert grep -q "^https://npmmirror.com/mirrors/node/$version/node-$version-darwin-arm64.tar.gz " "$FIXTURE/mac-downloads"
    printf '#!/bin/sh\necho v0.0.0\n' > "$root/bin/tools/node/bin/node"; printf 'tampered' >> "$FIXTURE/node.tar.gz"
    if LOCAL_RUNNER_REGION=global install_job_node 2> "$FIXTURE/err"; then echo 'Installed a darwin archive with the wrong SHA-256' >&2; exit 1; fi
    assert [ "$("$root/bin/tools/node/bin/node")" = v0.0.0 ]
    assert [ -z "$(ls -A "$root/bin/.cache")" ]
    arch=x64; rm -rf "$root/bin/tools/node"
    if LOCAL_RUNNER_REGION=global install_job_node 2> "$FIXTURE/err"; then echo 'Installed a darwin-x64 archive against the wrong pin' >&2; exit 1; fi
    assert grep -q "node-$version-darwin-x64.tar.gz " "$FIXTURE/mac-downloads"
    assert [ "$(job_path '/Users/a b/runner' /usr/bin:/bin)" = '/Users/a b/runner/bin/tools/node/bin:/Users/a b/runner/bin/tools:/usr/bin:/bin' ]
    # Xcode Command Line Tools: nothing when present; softwareupdate with its marker otherwise.
    selected=yes
    xcode-select() { [ "$selected" = yes ]; }
    softwareupdate() { if [ "$1" = -l ]; then [ -f /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress ] && printf '* Label: Command Line Tools for Xcode-15.3\n\tTitle: x\n* Label: Command Line Tools for Xcode-16.2\n'; fi; }
    sudo() { printf '%s\n' "$*" >> "$FIXTURE/mac-sudo"; [ "$sudo_result" = ok ] && selected=yes; }
    : > "$FIXTURE/mac-sudo"; install_job_build_tools; refute [ -s "$FIXTURE/mac-sudo" ]
    selected=no; sudo_result=ok; install_job_build_tools
    assert grep -Fxq 'softwareupdate -i Command Line Tools for Xcode-16.2' "$FIXTURE/mac-sudo"
    assert [ ! -e /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress ]
    selected=no; sudo_result=fail
    if install_job_build_tools 2> "$FIXTURE/err"; then echo 'Claimed Xcode tools after a failed install' >&2; exit 1; fi
    assert grep -q 'xcode-select --install' "$FIXTURE/err"
    assert [ ! -e /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress ]
)
printf 'PASS Native job tools: pinned Node.js (Linux, macOS), gh on PATH, C toolchain\n'
