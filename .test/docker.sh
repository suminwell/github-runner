#!/bin/bash
# Docker mode: legacy host detection, Docker consent and installation, the systemd unit
# and the container launcher. Docker, package managers and sudo are replaced by
# recorders; no image is built and no host package is changed.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
FIXTURE=$(mktemp -d "${TMPDIR:-/tmp}/runner-docker.XXXXXX")
FIXTURE=$(cd "$FIXTURE" && pwd -P)
trap 'rm -rf "$FIXTURE"' EXIT
assert() { "$@" || { printf 'FAIL: %s\n' "$*" >&2; exit 1; }; }
refute() { if "$@"; then printf 'FAIL: unexpectedly true: %s\n' "$*" >&2; exit 1; fi; }
mkdir -p "$FIXTURE/bin"
printf 'NAME="CentOS Linux"\nID="centos"\nVERSION_ID="7"\nPRETTY_NAME="CentOS Linux 7 (Core)"\n' > "$FIXTURE/centos7"
printf 'ID=ubuntu\nVERSION_ID="18.04"\nVERSION_CODENAME=bionic\nUBUNTU_CODENAME=bionic\n' > "$FIXTURE/ubuntu1804"
printf 'ID=opensuse-leap\nVERSION_ID="15.1"\n' > "$FIXTURE/suse"

# Installer helpers: legacy distributions select Docker mode, Alpine stays unsupported.
sed '/^if \[ -t 0 \]/,$d' "$REPO/linux/install.sh" > "$FIXTURE/install.sh"
(
    . "$FIXTURE/install.sh"
    getconf() { echo 'glibc 2.17'; }
    read_linux_release() { cat "$FIXTURE/centos7"; }
    status=0; check_linux_compatibility 2> "$FIXTURE/out" || status=$?
    [ "$status" = 3 ] || { echo "legacy status $status" >&2; exit 1; }
    assert grep -q 'cannot run the official Runner directly' "$FIXTURE/out"
    read_linux_release() { printf 'ID=alpine\nVERSION_ID=3.20\n'; }
    status=0; check_linux_compatibility 2>/dev/null || status=$?
    [ "$status" = 1 ] || { echo "alpine status $status" >&2; exit 1; }
    systemd_unit runner /home/runner /usr/bin:/bin '/opt/github runner' docker > "$FIXTURE/unit"
    assert grep -Fxq 'SupplementaryGroups=docker' "$FIXTURE/unit"
    assert grep -Fxq 'ExecStart=/bin/bash "/opt/github runner/bin/docker.sh" run' "$FIXTURE/unit"
    assert grep -Fxq 'ExecStop=/bin/bash "/opt/github runner/bin/docker.sh" stop' "$FIXTURE/unit"
    assert grep -Fxq 'After=network-online.target docker.service' "$FIXTURE/unit"
    assert grep -Fxq 'WorkingDirectory=/opt/github runner' "$FIXTURE/unit"
    systemd_unit runner /home/runner /usr/bin:/bin /opt/runner > "$FIXTURE/unit"
    assert grep -Fxq 'ExecStart=/bin/bash "/opt/runner/bin/service.sh"' "$FIXTURE/unit"
    refute grep -q docker "$FIXTURE/unit"
)

# Engine preflight and installation, with every privileged command recorded.
(
    . "$REPO/linux/docker.sh"
    log=$FIXTURE/privileged
    privileged() {
        printf '%s\n' "$*" >> "$log"
        case "$1" in
            install) [ "$2" != -m ] || [ "$4" = -d ] || cp "$4" "$FIXTURE/written-${5##*/}" ;;
            docker) case "$2" in version) printf '%s\n' "$daemon_version" ;; info) [ "$daemon_running" = yes ] ;; esac ;;
            yum) [ "$2" != -q ] || [ "$makecache" = ok ] ;;
        esac
    }
    docker() { [ "$1" = --version ] && printf 'Docker version %s, build x\n' "$daemon_version"; }
    curl() { case "$*" in *cdn-cgi/trace*) printf '%s' "$trace" ;; *gpg*) echo key ;; *) [ "$probe" = ok ] ;; esac; }
    dpkg() { [ "$1" = --print-architecture ] && echo amd64 || [ "$2" = docker.io ]; }
    reset() { rm -f "$log" "$FIXTURE"/written-*; : > "$log"; }

    for value in 20.10.10 20.10.24+dfsg1 24.0.7 26.1.4; do docker_version_at_least "$value" "$DOCKER_MINIMUM"; done
    for value in 1.13.1 20.10.9 19.03.15 unknown ''; do refute docker_version_at_least "$value" "$DOCKER_MINIMUM"; done

    trace='loc=CN'; probe=ok; [ "$(docker_region)" = cn ]
    trace='loc=US'; [ "$(docker_region)" = global ]
    trace=; probe=fail; [ "$(docker_region)" = cn ]
    probe=ok; [ "$(docker_region)" = global ]
    LOCAL_RUNNER_REGION=cn; [ "$(docker_region)" = cn ]; unset LOCAL_RUNNER_REGION

    # An old Docker without consent: nothing runs except read-only queries.
    LOCAL_RUNNER_OS_RELEASE=$FIXTURE/centos7; DOCKER_OS_RELEASE=$LOCAL_RUNNER_OS_RELEASE
    command() {
        if [ "$1" = -v ]; then case "$2" in docker|dockerd) [ "$installed" = yes ]; return ;; apt-get) [ "$apt" = yes ]; return ;; esac; fi
        builtin command "$@"
    }
    apt=no
    installed=yes; daemon_version=1.13.1; daemon_running=yes; makecache=ok; reset
    if (docker_preflight < /dev/null) > "$FIXTURE/out" 2>&1; then echo 'Upgraded Docker without consent' >&2; exit 1; fi
    assert grep -q 'Docker upgrade declined' "$FIXTURE/out"
    assert grep -q 'this host was not changed' "$FIXTURE/out"
    refute grep -Eq '^(yum (remove|install)|systemctl|install|mv)' "$log"

    # Consent upgrades CentOS 7 from the regional mirror and restarts the daemon.
    reset; trace='loc=CN'
    (
        LOCAL_RUNNER_ASSUME_YES=yes
        docker_preflight > "$FIXTURE/out"
        assert [ "$docker_action" = upgrade ]; assert [ "$docker_family" = el7 ]; assert [ "$docker_vault" = false ]
        daemon_version=26.1.4
        docker_engine_prepare >> "$FIXTURE/out"
    )
    assert grep -q '^yum remove -y docker docker-client' "$log"
    assert grep -q '^yum install -y docker-ce docker-ce-cli containerd.io' "$log"
    assert grep -Fxq 'systemctl restart docker' "$log"
    assert grep -q 'baseurl=https://mirrors.aliyun.com/docker-ce/linux/centos/7/\$basearch/stable' "$FIXTURE/written-docker-ce.repo"
    assert grep -q 'Docker 26.1.4 ready' "$FIXTURE/out"

    # Dead CentOS 7 repositories need a second consent before being repointed.
    reset; installed=no; makecache=fail
    if (LOCAL_RUNNER_ASSUME_YES=; docker_confirm() { return 1; }; docker_preflight) > "$FIXTURE/out" 2>&1; then echo 'Changed repositories without consent' >&2; exit 1; fi
    assert grep -q 'Repository change declined' "$FIXTURE/out"
    reset; trace='loc=DE'
    (
        LOCAL_RUNNER_ASSUME_YES=yes
        docker_preflight > "$FIXTURE/out"
        assert [ "$docker_action" = install ]; assert [ "$docker_vault" = true ]
        installed=yes; daemon_version=26.1.4
        docker_engine_prepare >> "$FIXTURE/out"
    )
    refute grep -q '^yum remove' "$log"
    assert grep -q 'baseurl=https://vault.centos.org/7.9.2009/os/\$basearch/' "$FIXTURE/written-CentOS-Base.repo"
    assert grep -q 'baseurl=https://download.docker.com/linux/centos/7' "$FIXTURE/written-docker-ce.repo"
    assert grep -q '^mv /etc/yum.repos.d/CentOS-\*.repo\|^mkdir -p /etc/yum.repos.d/ghr-backup-' "$log"

    # A current Docker is used as is; a stopped daemon is only started.
    reset; installed=yes; daemon_version=26.1.4; daemon_running=no
    (docker_preflight > /dev/null; assert [ "$docker_action" = start ]; daemon_running=yes; docker_engine_prepare > /dev/null)
    assert grep -Fxq 'systemctl start docker' "$log"
    refute grep -q '^yum' "$log"

    # Debian family uses Docker's apt repository for the distribution codename.
    reset; DOCKER_OS_RELEASE=$FIXTURE/ubuntu1804; installed=no; trace='loc=CN'
    apt=yes
    (docker_preflight > /dev/null; assert [ "$docker_family" = apt ]; installed=yes; daemon_version=26.1.4; daemon_running=yes; docker_engine_prepare > /dev/null)
    assert grep -Fxq 'deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://mirrors.aliyun.com/docker-ce/linux/ubuntu bionic stable' "$FIXTURE/written-docker.list"
    assert grep -q '^apt-get install -y docker-ce' "$log"

    # Distributions without an automatic path stop before changing anything.
    reset; DOCKER_OS_RELEASE=$FIXTURE/suse; installed=no
    if (docker_preflight) > "$FIXTURE/out" 2>&1; then echo 'Accepted manual distribution' >&2; exit 1; fi
    assert grep -q 'Install Docker manually' "$FIXTURE/out"
    [ ! -s "$log" ] || { cat "$log" >&2; exit 1; }
)

# The real installer entry on CentOS 7 asks before upgrading an old Docker, and a
# refusal ends the installation before any account, directory or service change.
cat > "$FIXTURE/bin/sudo" <<'MOCK'
#!/bin/sh
[ "$1" != -v ] || exit 0
exec "$@"
MOCK
cat > "$FIXTURE/bin/docker" <<'MOCK'
#!/bin/sh
case "$1" in version) echo 1.13.1 ;; --version) echo 'Docker version 1.13.1, build 7d71120' ;; info) exit 0 ;; *) echo "docker $*" >> "$FIXTURE/mutated"; exit 1 ;; esac
MOCK
cat > "$FIXTURE/bin/yum" <<'MOCK'
#!/bin/sh
echo "yum $*" >> "$FIXTURE/mutated"; exit 1
MOCK
chmod +x "$FIXTURE/bin/"*
cat > "$FIXTURE/run-install.sh" <<'INSTALL'
#!/bin/bash
set -eu
. "$FIXTURE/install.sh"
uname() { case "$1" in -s) echo Linux ;; -m) echo x86_64 ;; *) echo 3.10.0-1160.el7.x86_64 ;; esac; }
read_linux_release() { cat "$FIXTURE/centos7"; }
getconf() { echo 'glibc 2.17'; }
check_linux_host() { :; }
id() { echo 1001; }
account_setup() { echo account >> "$FIXTURE/mutated"; }
mkdir() { echo "mkdir $*" >> "$FIXTURE/mutated"; command mkdir "$@"; }
install_main auto
INSTALL
result=0
FIXTURE=$FIXTURE PATH="$FIXTURE/bin:$PATH" LOCAL_RUNNER_SOURCE_DIR=$REPO LOCAL_RUNNER_OS_RELEASE=$FIXTURE/centos7 HOME=$FIXTURE/home \
    /bin/bash "$FIXTURE/run-install.sh" > "$FIXTURE/install-output" 2>&1 < /dev/null || result=$?
if [ "$result" != 1 ] || [ -s "$FIXTURE/mutated" ]; then
    cat "$FIXTURE/install-output" >&2; cat "$FIXTURE/mutated" >&2 2>/dev/null || :
    echo "FAIL: declined Docker upgrade changed the host (installer exit $result)" >&2; exit 1
fi
assert grep -q 'CentOS Linux 7' "$FIXTURE/install-output"
assert grep -q 'Docker mode' "$FIXTURE/install-output"
assert grep -q 'Docker upgrade declined' "$FIXTURE/install-output"
assert test ! -e "$FIXTURE/home/.local/share/github-runner"
# Native mode cannot be forced on a host that cannot run the Runner.
result=0
FIXTURE=$FIXTURE PATH="$FIXTURE/bin:$PATH" LOCAL_RUNNER_SOURCE_DIR=$REPO LOCAL_RUNNER_RUNTIME=native HOME=$FIXTURE/home \
    /bin/bash "$FIXTURE/run-install.sh" > "$FIXTURE/install-output" 2>&1 < /dev/null || result=$?
assert test "$result" = 1
assert grep -q 'LOCAL_RUNNER_RUNTIME=native is not possible here' "$FIXTURE/install-output"
assert test ! -s "$FIXTURE/mutated"

# The container launcher: identical host paths, host PID namespace, the Docker socket
# and the account's identity; stop only stops this installation's container.
if [ "$(uname -s)" = Linux ]; then
    root=$FIXTURE/'program files'; work=$FIXTURE/work; home=$FIXTURE/home
    command mkdir -p "$root/bin" "$root/conf" "$work" "$home"
    cp "$REPO/linux/docker.sh" "$root/bin/docker.sh"
    command -v jq > "$root/conf/jq-path"
    jq -n --arg work "$work" '{arch:"x64",work_dir:$work,runtime:"docker",docker_image:"local-github-runner:x64"}' > "$root/conf/settings.json"
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$FIXTURE/docker.sock"
    cat > "$FIXTURE/bin/docker" <<'MOCK'
#!/bin/sh
case "$*" in *'--entrypoint cat '*) for last; do :; done; exec cat "$FIXTURE/image$last" ;; esac
printf '%s\n' "$@" > "$FIXTURE/docker-$1"
case "$1" in inspect) [ -f "$FIXTURE/running" ] ;; esac
MOCK
    export FIXTURE LOCAL_RUNNER_DOCKER_SOCKET=$FIXTURE/docker.sock
    # The container user list: the image's own users and groups (here _apt and staff, which
    # CentOS lacks) plus the account; an image entry with the account's ID gives way.
    command mkdir -p "$FIXTURE/image/etc"
    printf 'root:x:0:0:root:/root:/bin/bash\n_apt:x:42:65534::/nonexistent:/usr/sbin/nologin\nimageuser:x:%s:%s::/home/imageuser:/bin/sh\n' "$(id -u)" "$(id -g)" > "$FIXTURE/image/etc/passwd"
    printf 'root:x:0:\nstaff:x:50:\nimagegroup:x:%s:\nnogroup:x:65534:\n' "$(id -g)" > "$FIXTURE/image/etc/group"
    if PATH="$FIXTURE/bin:$PATH" HOME=$home bash "$root/bin/docker.sh" run 2> "$FIXTURE/out"; then echo 'Ran without the container user list' >&2; exit 1; fi
    assert grep -q 'container user list is missing' "$FIXTURE/out"
    PATH="$FIXTURE/bin:$PATH" bash "$root/bin/docker.sh" identity
    users=$root/conf/container/passwd; groups=$root/conf/container/group
    assert grep -Fxq "$(getent passwd "$(id -u)")" "$users"
    assert grep -q '^_apt:x:42:' "$users"
    refute grep -q '^imageuser:' "$users"
    assert grep -Fxq 'staff:x:50:' "$groups"
    assert grep -Fxq "$(getent group "$(id -g)" | cut -d: -f1):x:$(id -g):" "$groups"
    refute grep -q '^imagegroup:' "$groups"
    assert [ "$(grep -c ":x:$(id -g):" "$groups")" = 1 ]
    assert [ "$(stat -c %a "$users")" = 644 ] && assert [ "$(stat -c %a "$groups")" = 644 ]
    PATH="$FIXTURE/bin:$PATH" HOME=$home bash "$root/bin/docker.sh" run
    args=$FIXTURE/docker-run
    for expected in --rm --pid host --network host "$(id -u):$(id -g)" "$(stat -c %g "$FIXTURE/docker.sock")" \
        "$root:$root" "$work:$work" "$home:$home" "$FIXTURE/docker.sock:$FIXTURE/docker.sock" \
        "$users:/etc/passwd:ro" "$groups:/etc/group:ro" LOCAL_RUNNER_JQ=/usr/bin/jq "local-github-runner-$(id -u)-x64" \
        local-github-runner:x64 "$root/bin/service.sh" serve; do
        assert grep -Fxq -- "$expected" "$args"
    done
    refute grep -Fxq -- /etc/passwd:/etc/passwd:ro "$args"
    assert grep -Fxq -- "rm" "$FIXTURE/docker-rm"
    # A work directory inside the installation is mounted once.
    jq --arg work "$root" '.work_dir=$work' "$root/conf/settings.json" > "$FIXTURE/s" && mv "$FIXTURE/s" "$root/conf/settings.json"
    PATH="$FIXTURE/bin:$PATH" HOME=$home bash "$root/bin/docker.sh" run
    assert [ "$(grep -cFx -- "$root:$root" "$args")" = 1 ]
    LOCAL_RUNNER_DOCKER_USER=123:456 LOCAL_RUNNER_DOCKER_HOME=$home PATH="$FIXTURE/bin:$PATH" bash "$root/bin/docker.sh" verify
    assert grep -Fxq 123:456 "$FIXTURE/docker-run"
    assert grep -Fxq verify "$FIXTURE/docker-run"
    refute grep -Fxq -- --name "$FIXTURE/docker-run"
    rm -f "$FIXTURE/docker-stop"
    PATH="$FIXTURE/bin:$PATH" bash "$root/bin/docker.sh" stop
    assert test ! -e "$FIXTURE/docker-stop"
    touch "$FIXTURE/running"
    PATH="$FIXTURE/bin:$PATH" bash "$root/bin/docker.sh" stop
    assert grep -Fxq "local-github-runner-$(id -u)-x64" "$FIXTURE/docker-stop"
    # Job sudo mounts the installer's root-owned rule into the container only.
    refute grep -q sudoers "$FIXTURE/docker-run"
    jq --argjson uid "$(id -u)" '.job_sudo=true|.owner_uid=$uid' "$root/conf/settings.json" > "$FIXTURE/s" && mv "$FIXTURE/s" "$root/conf/settings.json"
    export LOCAL_RUNNER_DOCKER_SUDOERS_DIR=$FIXTURE/sudoers
    if PATH="$FIXTURE/bin:$PATH" bash "$root/bin/docker.sh" run 2> "$FIXTURE/out"; then echo 'Ran without the sudo rule' >&2; exit 1; fi
    assert grep -q 'Job sudo is on but' "$FIXTURE/out"
    command mkdir -p "$FIXTURE/sudoers"; : > "$FIXTURE/sudoers/local-github-runner-$(id -u)-x64"; : > "$FIXTURE/sudoers/local-github-runner-$(id -u)-x64.shadow"
    PATH="$FIXTURE/bin:$PATH" HOME=$home bash "$root/bin/docker.sh" run
    assert grep -Fxq -- "$FIXTURE/sudoers/local-github-runner-$(id -u)-x64:/etc/sudoers.d/github-runner:ro" "$FIXTURE/docker-run"
    assert grep -Fxq -- "$FIXTURE/sudoers/local-github-runner-$(id -u)-x64.shadow:/etc/shadow:ro" "$FIXTURE/docker-run"
    unset LOCAL_RUNNER_DOCKER_SUDOERS_DIR
    jq 'del(.docker_image)' "$root/conf/settings.json" > "$FIXTURE/s" && mv "$FIXTURE/s" "$root/conf/settings.json"
    if PATH="$FIXTURE/bin:$PATH" bash "$root/bin/docker.sh" run 2> "$FIXTURE/out"; then echo 'Ran without an image' >&2; exit 1; fi
    assert grep -q 'No Docker image configured' "$FIXTURE/out"
fi

# Image build: each region gets its own package and Node.js download hosts, and the
# Dockerfile pins the Node.js archive by SHA-256 for every architecture it accepts.
(
    . "$REPO/linux/docker.sh"
    DOCKER_ROOT=$FIXTURE/build-root; DOCKER_ARCH=x64
    command mkdir -p "$DOCKER_ROOT/bin"; cp "$REPO/linux/Dockerfile" "$DOCKER_ROOT/bin/Dockerfile"
    cp "$REPO/node-shasums.txt" "$DOCKER_ROOT/bin/node-shasums.txt"
    timeout() { shift; "$@"; }
    docker() { [ "$1" != build ] || printf '%s\n' "$@" > "$FIXTURE/docker-build"; }
    for region in cn global; do
        docker_region() { echo "$region"; }
        [ "$(docker_build 2>/dev/null)" = local-github-runner:x64 ]
        assert grep -Fxq "DOCKER_MIRROR=$(docker_package_mirror "$region")" "$FIXTURE/docker-build"
        assert grep -Fxq "NODE_MIRROR=$(docker_node_mirror "$region")" "$FIXTURE/docker-build"
    done
    [ "$(docker_node_mirror cn)" = https://npmmirror.com/mirrors/node ]
    [ "$(docker_node_mirror global)" = https://nodejs.org/dist ]
    # node-shasums.txt is the pin list; the build passes its Linux entries and the
    # Dockerfile's defaults (for direct builds) mirror them.
    version=$(sed -n 's/^[0-9a-f]\{64\}  node-\(v[0-9.]*\)-linux-x64[.]tar[.]gz$/\1/p' "$REPO/node-shasums.txt")
    amd64=$(awk '$2 ~ /-linux-x64[.]tar[.]gz$/ { print $1 }' "$REPO/node-shasums.txt")
    arm64=$(awk '$2 ~ /-linux-arm64[.]tar[.]gz$/ { print $1 }' "$REPO/node-shasums.txt")
    for value in "NODE_VERSION=$version" "NODE_SHA256_AMD64=$amd64" "NODE_SHA256_ARM64=$arm64"; do
        assert grep -Fxq "$value" "$FIXTURE/docker-build"
        assert grep -Fxq "ARG $value" "$REPO/linux/Dockerfile"
    done
    assert [ "$(grep -Ec '^[0-9a-f]{64}  node-'"$version"'-(linux|darwin)-(x64|arm64)[.]tar[.]gz$|^[0-9a-f]{64}  node-'"$version"'-win-(x64|arm64)[.]zip$' "$REPO/node-shasums.txt")" = 6 ]
    assert grep -q 'sha256sum -c -' "$REPO/linux/Dockerfile"
    # gcc and make, as on GitHub-hosted runners; jobs build native sources with cc.
    assert grep -Eq '^ +openssh-client .*\bbuild-essential\b' "$REPO/linux/Dockerfile"
)
printf 'PASS Docker mode: legacy detection, consent before changes, engine install, unit, container launcher and image build\n'
