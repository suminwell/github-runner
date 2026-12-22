# GitHub Runner

用 Shell / PowerShell 安装和管理 GitHub Actions 自托管 Runner，统一管理命令为 **`ghr`**。自动识别 Linux、macOS、Windows 和 x64 / arm64，每个组织运行一个独立 Runner，由常驻 `service` 管理。

## 一行安装

Linux（普通用户或 root）/ macOS（普通用户），执行：

```sh
curl -fsSL https://raw.githubusercontent.com/suminwell/github-runner/main/install.sh | sh
```

Windows，在管理员 PowerShell 执行：

```powershell
irm https://raw.githubusercontent.com/suminwell/github-runner/main/install.ps1 | iex
```

安装时会询问**程序安装目录**，直接回车使用默认值。该目录只维护 `bin/` 和 `conf/`。job 工作目录、官方 Runner 程序和日志默认保存在**执行安装命令时的当前目录**（工作目录）下的 `jobs/`、`runners/`、`logs/`，这些会随 job 增长的内容都不放在安装目录，系统盘空间不够时可以把工作目录放到数据盘。

| 平台 | 默认程序安装目录 | 开机托管 |
| --- | --- | --- |
| Linux 普通用户 | `~/.local/share/github-runner/linux` | systemd 系统服务，以安装用户运行 |
| Linux root | `/opt/github-runner/linux` | systemd 系统服务，以专用普通账户 `ghrunner` 运行 |
| macOS | `~/.local/share/github-runner/macos` | 用户 LaunchAgent，在安装用户的登录会话（Aqua）中运行；需开启该用户的自动登录 |
| Windows | `C:\ProgramData\local-github-runner\windows` | 计划任务，以 LocalService 运行 |

安装器自动安装或更新 GitHub CLI `gh`（最低 2.62），缺少登录时引导授权，然后下载官方 Actions Runner、校验 SHA-256、配置开机启动。下载失败或取消登录后可直接重试，保留首次安装时的数据目录选择。Linux/macOS 缺少 `jq` 时通过系统包管理器或 Homebrew 安装；Linux 同时安装官方 Runner 所需系统依赖。

macOS 的管理服务装成该用户的 LaunchAgent，运行在用户的登录会话里，而不是系统级的 LaunchDaemon。原因是 iOS 构建等需要签名的任务依赖登录会话里的钥匙串和证书信任服务：LaunchDaemon 即使以该用户身份运行，也拿不到这些服务，导致导入的签名证书被判无效、Xcode 找不到签名身份。

- **锁屏不影响**：锁屏后登录会话仍在，runner 照常接任务；只有注销或重启后无人登录时才会停止。
- **重启后自动恢复**：请为安装用户开启自动登录（系统设置 → 用户与群组 → 自动登录，需输入一次该用户密码）。FileVault 开启时无法自动登录，每次重启后需要有人登录一次。安装器会检查这两项并给出提示。
- **通过 SSH 安装**：如果安装时没有图形登录会话，服务会在该用户下次登录时自动启动。
- **从旧版本升级**：重新运行安装命令，会自动停止并删除旧的 LaunchDaemon。`ghr` 对尚未重装的旧安装仍按 LaunchDaemon 管理。
- **防休眠守护**（`.awake`）仍是 root 守护进程，不受影响。

首次安装需要 GitHub 授权、Unix 普通用户的 sudo 权限或 Windows 管理员权限；Linux root 安装无需 sudo。无交互输入时使用默认安装目录；也可设置 `LOCAL_RUNNER_HOME` 跳过目录询问，安装器会追加平台名。重复安装会保留已有配置、编号和数据。

Linux root 安装自动创建锁定登录的系统账户 `ghrunner`，账户 HOME 为 `/var/lib/github-runner/home`。job 的 HOME 则放在工作目录的 `runners/.home`，并同时设置 `GRADLE_USER_HOME`、`ANDROID_USER_HOME` 指向其中的 `.gradle`、`.android`（Gradle 和 Android 工具不看 HOME），这样 Gradle、Android SDK、npm 等构建缓存不会占满系统盘，并随 `runners/` 一起搬迁和卸载。工作流以该普通账户运行，默认可以免密 sudo（与 GitHub 托管 Runner 一致，可关闭，见下文“job 的 Docker 与 sudo 权限”）。安装、登录 GitHub 和 `ghr` 管理命令仍由 root 执行；普通管理用户使用 `sudo ghr ...`。已有普通用户安装应继续以原用户升级，不会自动转换账户。若机器已有同名的非本项目账户，安装器拒绝复用。

root 安装目录及其父目录必须由 root 拥有，且其他用户不能写入。`bin/` 和 `conf/` 中的脚本、配置和凭据由 root 管理；专用账户只读配置，可写 `bin/.cache/`、`conf/runtime/` 和工作目录下的 `jobs/`、`runners/`、`logs/`。root 安装额外需要 `runuser`、`useradd` 和 POSIX ACL，缺少 `acl` 时会自动安装。即使从 `/root/...` 执行，数据和日志仍默认放在当前目录；安装器给专用账户添加必要的父目录穿越权限和 `data/logs` 写权限，不开放父目录的列表权限，不递归更改已有文件权限。父目录中本来允许读取的文件，在知道路径后可能变得可访问；建议在 `/srv/builds` 等专用构建目录执行安装。需要 root 自动授权的目录及其父目录也须由 root 管理，防止任务替换路径；专用账户本来就能读写的目录可直接使用。已有数据内部若使用其他账户的私有权限，需自行授权。`ghr config --data-dir` 同样处理新目录权限，重启后切换。

卸载最后一个 root 安装时，一并删除专用账户 `ghrunner`、它的 HOME 和 `/var/lib/github-runner`；本机另一种架构的 root 安装还在时保留账户，重新安装复用原 UID。账户记录保存在 root 管理的 `/var/lib/github-runner/account.json`，不随 `config --data-dir` 改变。

符合 [GitHub 官方支持范围](https://docs.github.com/en/actions/reference/runners/self-hosted-runners#linux) 的 Linux（例如 Ubuntu 20.04+、Debian 10+、RHEL/CentOS/Oracle Linux 8+）直接在宿主机运行；新部署建议选择仍在维护的 Ubuntu 24.04、Debian 12 或 RHEL 9。低于这些版本的 glibc 发行版（例如 **CentOS 7**、Ubuntu 18.04）自动改用下面的 **Docker 模式**；Alpine/musl 仍不支持。

安装器在提权、创建账户或停止旧服务之前拒绝不支持的系统。安装依赖后，还会以实际运行账户执行官方 `Runner.Listener --version` 和包内各个 glibc 版 `node --version`，检查 C++、glibc 和运行环境是否真正可用。检查失败时打印完整的版本缺失错误，退出安装并保留配置供修复后重试，不启用新服务；未知发行版也必须通过二进制运行检查。已有旧系统上的失败安装可用 `ghr stop` 停止重试。Linux 管理命令使用兼容 systemd 219 的属性查询和启停方式，供历史安装停止、卸载使用；新安装仍需满足上述系统要求。

Linux 需要 systemd、glibc、Bash、curl、tar、util-linux 的 `flock`，不支持 Alpine；只有 `yum` 的系统（CentOS 7）缺少 `jq` 时，安装器下载固定 SHA-256 的官方静态 jq 1.8.1 到 `bin/tools/`；macOS 使用系统 Bash 3.2、launchd、`shlock`；Windows 使用 Windows PowerShell 5.1 和任务计划程序。无需 Python 或 C# 服务宿主。

**job 常用工具（与 GitHub 托管 Runner 一致）**：GitHub 托管 Runner 自带 `gh`、Node.js 22 和 C 编译工具，workflow 往往直接调用，所以各平台都提供这三样。Node.js 的版本和 SHA-256 只在仓库根目录的 `node-shasums.txt` 里定义（官方 SHASUMS256 中 Linux、macOS、Windows 各两种架构的原始行），中国大陆从 npmmirror 下载，内容与官方一致。服务把下面的工具目录放在 job 的 PATH 最前面，系统里已有的同名工具不受影响；卸载时删除 `bin/` 下的工具。
- Linux Docker 模式：装在镜像里（`gh`、Node.js、`build-essential`）。
- Linux 原生模式：Node.js 装到 `bin/tools/node`，`gh` 使用 `bin/tools` 里的副本，缺少 `cc` 或 `make` 时用系统包管理器安装（apt 装 `build-essential`，dnf/yum 装 `gcc gcc-c++ make`，卸载时保留）。
- macOS：Node.js 装到 `bin/tools/node`，`gh` 来自系统或 `bin/tools`；没有 Xcode Command Line Tools 时用 `softwareupdate` 安装（clang、make，需要 sudo），失败时提示运行 `xcode-select --install`。
- Windows：Node.js 装到 `bin\tools\node`，`gh.exe` 在 `bin\tools`；x64 上安装固定 SHA-256 的 WinLibs MinGW-w64 gcc 14.2.0（UCRT，与托管镜像的 gcc 版本相同，约 250 MB）到 `bin\tools\mingw64`，提供 `gcc`、`g++`、`mingw32-make`。托管镜像另带的 Visual Studio（MSVC）体积数 GB，不自动安装。

## Linux：job 的 Docker 与 sudo 权限

**Docker（默认开启）**：原生模式下，如果安装时检测到 Docker 守护进程，并且 `/var/run/docker.sock` 属于专用组（通常是 `docker`），服务单元会加入 `SupplementaryGroups=<该组>`，job 里 `docker version`、`docker build` 等可以直接使用宿主机 Docker，与 Docker 模式一致。套接字属组是 `root`，或 Docker 已安装但守护进程未运行时，安装输出会说明原因；先装 ghr、后装 Docker 的，装好 Docker 后重新执行一次安装命令即可。不需要时用 `LOCAL_RUNNER_DOCKER_ACCESS=no` 重新安装，服务单元就不再带这个组；之后重复安装沿用该选择，设为 `yes` 可重新开启。Docker 模式本身依赖宿主机 Docker，不能关闭。

**免密 sudo（root 安装和 Docker 模式默认开启）**：job 可以执行 `sudo apt-get install -y ...` 这类命令，与 GitHub 托管 Runner 一致，workflow 需要的软件可以在 job 里自行安装。用 `LOCAL_RUNNER_SUDO=no` 重新安装即可关闭，之后重复安装沿用这个选择；`LOCAL_RUNNER_SUDO=yes` 可重新开启。只有显式设置的选择会被记住，没有设置时始终按默认值。

- 原生模式只在 root 安装时开启：安装器为 `ghrunner` 写入 `/etc/sudoers.d/local-github-runner-<UID>-<架构>`（root 所有，权限 0440），写入前用 `visudo -c` 校验；没有 sudo 时自动安装。若 `/etc/sudoers` 未包含 `/etc/sudoers.d`，默认情况下保持关闭并给出提示。普通用户安装时 job 用的就是你自己的登录账户，开启会让这个账户在任何地方都能免密 sudo，所以默认关闭，`LOCAL_RUNNER_SUDO=yes` 也会被拒绝；需要 sudo 时请改用 root 安装。
- Docker 模式：镜像自带 sudo，规则文件放在 `/etc/github-runner/sudoers/`，只挂载进容器，宿主机的 sudoers 不变。sudo 的账户检查需要 shadow 记录，所以同时挂载一份只含 root 和运行账户（均为锁定密码）的 `/etc/shadow`，宿主机的密码哈希不会进入容器。容器的 `/etc/passwd` 和 `/etc/group` 是镜像自带的用户和组加上运行账户（由安装器写在 `conf/container/`，只读挂载），不挂载宿主机的用户列表，所以软件包脚本需要的 Ubuntu 系统用户和组（例如 `_apt`、`staff`）都在，`sudo apt-get install` 在 CentOS 等宿主机上也能正常安装。
- 关闭或卸载时只删除带有本项目标记的规则文件；同名但不是本项目写入的文件，安装器不会覆盖，会报错退出。

**安全提示**：能访问 Docker 套接字等同于拥有宿主机 root 权限，开启后 `ghrunner` 账户隔离不再构成安全边界；原生模式的免密 sudo 就是宿主机 root。Docker 模式的容器使用宿主机的进程和网络命名空间，并挂载了安装目录、家目录和 Docker 套接字，所以容器内的 root 实际上也能影响宿主机。这几种权限的风险级别相同，只应让受信任的仓库使用这台 Runner。`ghr status` 第一个表格的 `Docker access` 和 `Job sudo` 两行显示当前状态。

## 旧版 Linux：Docker 模式

官方 Runner 基于 .NET 8，并且 Actions 使用 Node 20/24，需要较新的 glibc 和 libstdc++。CentOS 7（glibc 2.17）等旧系统无法直接运行，替换系统库也不能解决。安装器检测到这类系统时自动改用 Docker 模式：

- 宿主机的 systemd 只负责启停一个容器；管理进程、官方 Runner 和所有 job 都在本地构建的 Ubuntu 22.04 镜像 `local-github-runner:<架构>` 中运行，以安装用户或 `ghrunner` 的 UID 运行，不以 root 运行。
- 安装目录、数据目录和 HOME 以**相同路径**挂载进容器，并共享宿主机的进程号空间和网络，所以 `ghr status/stop/logs/config` 等命令用法不变。
- 镜像内带有 git、curl、jq、python3、Docker CLI（含 buildx、compose）、GitHub CLI `gh`、Node.js 22 和 C 编译工具 `build-essential`（gcc、g++、make，与 GitHub 托管 Runner 一致；Node.js 固定版本并按 SHA-256 校验，中国大陆从 npmmirror 下载）等常用工具；宿主机上安装的工具在 job 中不可用。需要更多工具时，可基于 `linux/Dockerfile` 构建自定义镜像，安装时用 `LOCAL_RUNNER_DOCKER_IMAGE=<镜像>` 指定。重复安装会按最新的 `linux/Dockerfile` 重建镜像。
- **job 默认可以使用宿主机的 Docker**（`docker build`、`container:` 和 service 容器都可用），因为路径相同，job 里 `docker run -v "$PWD":/src` 也能挂载正确的目录。代价是：能运行 job 的人通过 Docker 套接字可以获得宿主机 root 权限，`ghrunner` 账户隔离在此模式下不再构成安全边界。只应让受信任的仓库使用这台 Runner。

Docker 需要 20.10.10 或更高版本。安装器在改动任何内容之前完成以下检查和确认：

1. 未安装 Docker：从 Docker 官方源自动安装最新的 docker-ce（CentOS 7 上为 26.1.x，Debian/Ubuntu 系使用对应发行版的仓库）。
2. 已安装旧版本 Docker（例如 CentOS 7 自带的 1.13）：说明升级会替换旧软件包并重启 Docker 守护进程，正在运行的容器会停止，旧存储驱动下的镜像可能不再显示，然后询问是否升级。**不同意则终止安装，主机不做任何改动。**
3. CentOS 7 的官方软件源已下线时：询问是否把 `CentOS-*.repo` 备份到 `/etc/yum.repos.d/ghr-backup-<时间>/`，并把基础源指向 CentOS 7.9.2009 归档源（vault）。不同意同样终止安装。
4. 其他旧发行版没有自动安装 Docker 的路径时，提示手动安装 Docker 后重试。

软件源按机器公网 IP 所在地区自动选择：中国大陆使用阿里云的 docker-ce、CentOS vault 和 Ubuntu 镜像源，其他地区使用官方源。也可用 `LOCAL_RUNNER_REGION=cn` 或 `global` 指定。基础镜像先尝试 `ubuntu:22.04`（会使用 Docker 守护进程已配置的 registry-mirrors），在中国大陆还会依次尝试 `docker.m.daocloud.io` 和 `docker.1ms.run` 的镜像；都不可用时，用 `LOCAL_RUNNER_DOCKER_BASE=<可访问的 ubuntu:22.04 镜像>` 指定。job 自己拉取的镜像不受这些设置影响，大陆主机需要自行给 Docker 配置镜像加速。

无交互输入时不会自动同意升级或修改软件源；无人值守安装可设置 `LOCAL_RUNNER_ASSUME_YES=yes`，表示同意上述全部询问。也可以在受支持的系统上设置 `LOCAL_RUNNER_RUNTIME=docker` 主动使用 Docker 模式；之后重复安装会沿用已记录的模式，设置 `LOCAL_RUNNER_RUNTIME=native` 重新安装可切回原生运行（仅限受支持的系统）。WSL 内不支持 Docker 模式。

`ghr status` 的第一个表格会显示 `Runtime  Docker (...)`。`ghr uninstall` 会删除镜像 `local-github-runner:<架构>`；本机同架构的另一个安装还在用 Docker 模式时保留镜像。Docker 本身和基础镜像 `ubuntu:22.04` 不删除。

## 随时待命：不休眠、合盖继续运行

安装后 Runner 随时在线等待派活。默认在管理服务运行期间阻止系统休眠，笔记本合上盖子也照常接活、网络不断开；服务停止后立即恢复原来的休眠设置，`ghr stop`、异常退出、强制结束、关机都适用，卸载或重装时同样恢复。`ghr status` 第一个表格的 `Sleep prevention` 一行显示当前状态。

| 平台 | 做法 |
| --- | --- |
| macOS | root 守护进程 `com.suminwell.github-runner.<UID>.<架构>.awake`（脚本 `macos/awake.sh`，复制到 `/Library/PrivilegedHelperTools/` 并归 root 所有），管理进程运行时执行 `pmset disablesleep 1`。只有这个系统设置能在合盖后保持运行，`caffeinate` 这类断言合盖即失效 |
| Linux | 与主服务绑定的 `<服务名>-awake.service`，以 root 持有 logind 的 `sleep:idle:handle-lid-switch` 阻止锁，随主服务启停；没有 systemd-logind 的系统（多数容器）不需要也不安装 |
| Windows | SYSTEM 计划任务 `LocalGitHubRunner-<架构>-Awake`（脚本 `windows/awake.ps1`，复制到仅管理员可写的 `%ProgramData%\github-runner\awake\`），阻止空闲休眠，并把当前电源计划的合盖动作设为“不采取任何操作” |
| WSL | `ghr wsl setup` 在 Windows 上安装同样的 SYSTEM 任务，跟随 WSL 宿主任务；宿主任务被移除后，它会自行恢复设置并删除自己 |

- 如果机器原本就设置了不休眠（macOS 的 `SleepDisabled 1`、Windows 原本的合盖动作），停止后恢复为原值，不会被改掉。
- 同一台机器上有多个安装时，只有最后一个停止的安装才恢复设置。
- Runner 不会因空闲、改用电池或运行时间过长而被系统停止。Windows 计划任务改用普通优先级（默认的 7 会拖慢编译），macOS 的 launchd 不再对 Runner 做后台限流。

合盖期间屏幕会关闭，但系统和网络保持运行。用电池时电量会持续消耗；装进包里时散热不好，可能过热，建议合盖跑任务时接上电源并保持通风。不需要这个功能时，用 `LOCAL_RUNNER_PREVENT_SLEEP=no` 重新执行安装命令即可关闭，之后重复安装会沿用这个选择，设为 `yes` 可重新开启；WSL 修改后还需执行一次 `ghr wsl setup`。

不在此范围内：Windows 更新的自动重启（请在 Windows 更新里设置活动时间）、Linux 内存耗尽时内核的 OOM 终止（服务会自动重启，但不调整 OOM 优先级，以免与同机的数据库等服务争抢）。

## WSL2 安装与 Windows 未登录时启动

支持 **WSL2 + systemd**，Runner 名称仍为 `local-linux-<架构>-<序号>`。WSL1 不支持。安装器会在申请 sudo、安装依赖和修改服务之前检查运行条件；不会自动覆盖 `/etc/wsl.conf` 或关闭其他 WSL 任务。

先在 Windows 执行 `wsl --update`，在目标发行版的 `/etc/wsl.conf` 中合并以下内容，保留已有配置：

```ini
[boot]
systemd=true
```

保存正在进行的工作后，在 Windows 执行 `wsl --terminate <发行版名称>`，重新打开该发行版，并使用上面的 Linux 一行安装命令。建议把安装目录、`jobs` 和 `logs` 放在 Linux 文件系统，例如 `/home/你的用户/`；`/mnt/c` 等 Windows 挂载目录的权限语义和构建性能不同。

**systemd 仅负责发行版启动后的 runner 自启，不能保证 Windows 开机启动发行版，也不能单独保持 WSL 存活。**因此安装器会直接从 WSL 调用 Windows PowerShell，自动带入发行版、Linux 用户和安装目录，并在 Windows 本机弹出 UAC 提权及账户密码提示。root 安装时 Windows 任务使用专用 Linux 账户 `ghrunner` 保活，Windows 账户仍是发行版所属的账户；推荐使用默认 `/opt/github-runner/linux`，确保 Windows 可读取桥接脚本。所有 WSL 支持代码都放在 `linux/`；无需进入 `windows/`，也无需另开 PowerShell 手动执行安装命令。

若取消了提示或需要更新任务凭据，在同一个 WSL 发行版内重试：

```sh
ghr wsl setup
```

此步骤使用拥有该发行版的 Windows 账户，输入该 **Windows 账户密码（不是 PIN 或 Linux sudo 密码）**，注册 `LocalGitHubRunner-WSL-<标识>` 计划任务。该账户需要能以自身身份提权完成一次性注册；UAC 若切换成另一个 Windows 账户，脚本会拒绝继续，避免操作错误的发行版。密码通过 COM 接口交给 Windows 任务计划程序管理，不写入 ghr 配置、日志或传到 Linux。任务使用 `Password` 登录方式和普通用户权限，能够在 Windows 重启后、用户尚未登录时运行；开机触发、失败重启和每分钟检查确保恢复，`IgnoreNew` 避免重复启动。前台 `wsl.exe` 进程负责保活，Linux 的 systemd 继续统一管理各组织 runner。

配置完成后仍在 WSL 内使用 `ghr`：`status` 显示 Windows 任务状态，`stop` 禁用该任务并停止 runner，`start`/`restart` 重新启用，`uninstall` 删除本安装拥有的任务。保活进程看到停止标记或安装被删除时自行退出，不调用 `wsl --shutdown`，不停止其他发行版。需要启用 WSL 的 Windows 程序互操作，首次设置时 `powershell.exe` 应在 WSL 的 PATH 中；若关闭了互操作或从缺少互操作环境的 SSH 会话执行，命令会明确报错供重试。

只有 Linux 安装完成、尚未完成 Windows 配合设置时，安装命令会报告未完成，保留 Linux 安装供 `ghr wsl setup` 重试。Windows 密码变更后也使用此命令更新；仅有 PIN、没有可用账户密码，或组织策略禁止批处理登录（“作为批处理作业登录”权限）时，应先处理账户条件。提权窗口内的失败原因会显示在 WSL 终端，提权窗口也会停住等待回车，便于对照。这里的自启不能恢复关机前被中断的 job，也不能让已关机的主机接活；休眠由上面的“随时待命”处理。

**安全边界：**保活依赖 WSL 互操作，而互操作开启时，发行版内任何进程都能启动 `powershell.exe`、`cmd.exe` 等 Windows 程序，并以拥有该发行版的 Windows 账户身份运行，可访问该账户的 Windows 文件、凭据和网络权限。workflow job 也不例外，root 安装的专用账户 `ghrunner` 同样如此；保活任务还会让这一能力在 Windows 用户未登录时持续可用。因此 WSL runner 的隔离程度低于原生 Linux，只应运行受信任仓库的 workflow，并为该 Windows 账户只授予必要权限。WSL 默认追加到 PATH 的 `/mnt/...` Windows 目录不会写入 runner 服务的 PATH，避免 job 误用 Windows 版 `node`、`npm`、`git` 等工具；这只影响命令查找，不构成隔离。

`ghr wsl setup` 更新凭据会保留已有的停止状态。想主动关闭 WSL 时应先执行 `ghr stop`，否则启用中的宿主任务会在下一次检查时重新拉起发行版。

实现依据：[微软 WSL systemd 说明](https://learn.microsoft.com/en-us/windows/wsl/systemd)、[WSL 发行版按 Windows 用户隔离](https://learn.microsoft.com/en-us/windows/wsl/setup/environment)。自动测试覆盖临时文件、模拟任务管理，以及 Windows 上禁用的临时任务的参数回读和真实权限接口，测试后删除任务；不会启动真实 WSL，真实 WSL 无人登录重启仍需在目标 Windows 主机验证。

## 管理命令

安装成功后会显示：

```text
ghr status: 获取runner状态
ghr start: 启动runner
ghr stop: 停止runner
ghr restart: 重启runner
ghr logs [-f]: 查询日志，-f是跟踪最新日志
ghr config [--data-dir]: 显示jobs和logs的父目录
ghr config --data-dir <PATH>: 设置jobs和logs的父目录，路径必须是已存在的空目录，重启后生效
ghr runner: 显示每个组织的runner个数及本机上限（CPU核数的一半）
ghr runner -a|--add: 每个组织增加一个runner，无需重启，超过上限时报错
ghr runner -s|--sub: 每个组织减少一个runner，最少保留1个，多出的runner空闲后移除
ghr uninstall: 卸载runner
```

- `status`：显示平台和架构、安装目录、Runner 程序目录、当前数据和日志目录、管理进程状态与 PID，并逐组织显示本机 Runner 在 GitHub 上的 `online/offline/missing/unknown`、是否忙碌、本地进程状态及 PID，最后汇总数量。网络或权限失败显示 `unknown`，不会误报离线。本地 `restarting` 表示组织管理进程仍在，但监听进程尚未启动或正在重启。
- `start`：启动管理服务并启用开机自动启动。已运行时不会重启，也不会提前应用待生效配置。
- `stop`：关闭自动启动，停止管理服务及各组织的 Runner，保留注册和数据。Linux 会核验原生服务已停止；查询或停止失败会显示错误并返回非零退出码。正在运行的 job 会被中断：Linux/macOS 先发送 TERM，等待官方 Runner 取消 job 并上报（最多 `stop_seconds` 秒）后再强制结束；Windows 直接强制结束。
- `restart`：先停止再启动，并应用保存的目录配置。Runner 个数不需要重启。
- `logs`：显示管理日志最后 200 行；`logs -f` 持续跟踪新增日志，日志轮换后继续跟踪，按 Ctrl+C 结束。
- `config`：显示 `data-dir`（`jobs/` 和 `logs/` 的父目录）；`config --data-dir` 只输出该路径。`config --data-dir <PATH>` 设置新目录，见[修改数据和日志目录](#修改数据和日志目录)。`config` 只接受完整选项名 `--data-dir`，不支持简写或 `--data-dir=<PATH>` 写法；路径包含空格时用引号括起。
- `runner`：显示每个组织的 Runner 个数和本机上限；`runner -a`/`--add` 加一个，`runner -s`/`--sub` 减一个，见[每个组织多个 Runner](#每个组织多个-runner)。
- `uninstall`：停止进程，注销本机记录的 GitHub Runner，移除系统服务（含防休眠守护和 sudo 规则）、`ghr` 命令，以及安装目录的 `bin/`、`conf/`；同时删除本安装用过的每个工作目录下的 `jobs/`、`runners/`、`logs/`，删空的安装目录和工作目录也一并删除，目录里有其他文件时保留。Docker 模式的镜像和 root 安装的 `ghrunner` 账户也会删除，本机还有其他安装在用时保留。若注册成功后尚未保存组织状态就退出，会从本地官方 `.runner` 元数据补查组织和远端身份。身份无法确认或 GitHub 注销失败时保留凭据和状态，修复后再次执行卸载。其他机器的 Runner 不会被删除。

Unix 的入口为 `/usr/local/bin/ghr`，调用安装目录的 `bin/ghr.sh`。Windows 的 `bin/ghr.cmd` 调用 `bin/ghr.ps1`，安装器将其目录加入安装用户的 PATH。若已有终端找不到 `ghr`，重新打开终端；Unix 的 PATH 需要包含 `/usr/local/bin`。Windows 的启停、目录设置、Runner 个数调整和卸载在管理员 PowerShell 中执行。

`ghr status` 输出示例：

```text
GitHub Runner status

ITEM                       VALUE
Platform                   linux / x64
Manager                    running (PID 4321)
Runners per organization   2
Install directory          /home/user/.local/share/github-runner/linux
Runners directory          /srv/builds/runners
Work directory             /srv/builds (active)
Jobs directory             /srv/builds/jobs
Logs directory             /srv/builds/logs
Configured work directory  /srv/builds
Configuration              no pending directory change

ORGANIZATION / RUNNER                GITHUB    BUSY  LOCAL       PID
organization-a
├── local-linux-x64-1                online    true  running     4350
├── local-linux-x64-2                online    false running     4352
├── local-macos-arm64-1              online    false other       -
└── local-windows-x64-1              offline   false other       -
organization-b
├── local-linux-x64-1                offline   false restarting  4360
└── local-linux-x64-2                online    false running     4362

SUMMARY                    VALUE
Organizations              2
Runners                    4
GitHub                     3 online, 1 offline, 0 missing, 0 unknown; 1 busy
Other runners              2 (1 online, 1 offline); 0 busy
Local                      3 running, 1 restarting, 0 stopped/paused

restarting: runner worker is alive; listener is not running yet.
```

修改目录但尚未重启时，会标记 `Configuration: pending` 并列出下次启动使用的数据和日志目录；停止后则标明上次运行的目录。即使尚未注册任何组织，也会保留完整的安装和目录概览。WSL 还会显示 Windows 宿主任务状态。

## 修改数据和日志目录

Linux / macOS：

```sh
mkdir /srv/builds
ghr config --data-dir /srv/builds
ghr restart
```

Windows：

```powershell
New-Item -ItemType Directory "D:\Build Workspace"
ghr config --data-dir "D:\Build Workspace"
ghr restart
```

新目录必须已经存在且为空（包括隐藏文件），否则拒绝设置，避免 Runner 的 `jobs/`、`logs/` 与其他文件混在一起。当前正在使用的目录也不能再次设置。

重启后使用：

```text
指定目录/
├── jobs/
│   └── organization-a/
│       ├── local-linux-x64-1/   # 每个 Runner 一个工作目录，以 Runner 名称命名
│       │   └── repository-one/
│       │       └── repository-one/  # 官方 checkout / GITHUB_WORKSPACE
│       └── local-linux-x64-2/   # ghr runner --add 后新增的 Runner
├── runners/
│   └── organization-a/
│       └── local-linux-x64-1/   # 每个 Runner 一个程序目录，以 Runner 名称命名
│           ├── runner.sh        # 该 Runner 的长期运行脚本
│           └── app/             # 官方 Runner 程序、凭据及 _diag 日志
└── logs/
    └── service.log
```

配置修改仅保存待生效的目录；当前管理服务及任务继续使用原目录。执行 `restart` 或 `stop` 后再 `start` 才切换，`status` 同时显示配置目录和上次启动使用的目录。旧的 job 目录和日志保留原位，不自动搬迁。`logs` 在重启前仍读取原目录的日志。

`bin`、`conf` 固定在安装目录，不随 `config --data-dir` 移动。重启应用新目录时，`runners/` 会随之搬到新目录，已注册的 Runner 不用重新注册；无法搬动时会在新目录以原编号重新注册。`jobs/` 和 `logs/` 保留在原目录。Windows 会给这几个目录添加 LocalService 所需权限。

## 源码与运行目录

每个平台维护职责独立的脚本，没有架构子目录或公共代码目录：

```text
install.sh                      # Linux/macOS 统一入口
install.ps1                     # Windows 统一入口
linux/                          # macos 同结构；windows 对应 .ps1
├── install.sh                  # 安装、更新、开机托管
├── service.sh                  # 发现组织、注册、管理各组织进程
├── runner.sh                   # 单个组织的监听与退出重试
├── ghr.sh                      # 用户管理命令
└── awake.sh                    # 仅 macOS：服务运行期间阻止休眠（root 守护进程）
windows/awake.ps1               # Windows 和 WSL 宿主：服务运行期间阻止休眠（SYSTEM 任务）
.test/                          # Shell / PowerShell 测试
```

安装后的程序目录：

```text
安装目录/
├── bin/
│   ├── install.sh
│   ├── service.sh
│   ├── runner.sh
│   ├── ghr.sh
│   ├── tools/                  # 按需安装的 gh
│   └── .cache/                 # 官方 Runner 下载缓存
├── conf/
│   ├── settings.json
│   ├── organizations.json
│   ├── github-token
│   └── ...                     # 进程记录及运行状态
```

Runner 程序目录 `runners/` 在工作目录下，见[修改数据和日志目录](#修改数据和日志目录)。卸载时删除 `jobs/`、`runners/` 和 `logs/`。

Windows 使用 `.ps1`，并包含 `bin/ghr.cmd` 和每个 Runner 目录下的 `listener.ps1`。服务持续维护每个组织的 Runner：进程异常退出会恢复，系统重启后重新上线。Windows 使用开机触发、失败重启和每分钟检查的计划任务，文件锁与 `IgnoreNew` 避免重复启动。系统重启不会恢复已经中断的 job 进度；macOS FileVault 仍需先解锁启动磁盘。

Linux root 安装另有 `bin/account.sh`（来自 `linux/account.sh`），负责专用账户、目录授权和管理命令的权限切换；可写运行状态位于 `conf/runtime/`。普通用户安装保留原有 `conf/` 布局。Linux 安装还包含 `bin/wsl.sh`（来自 `linux/wsl.sh`，保活与命令桥接）和 `bin/wsl.ps1`（来自 `linux/wsl.ps1`，由 WSL 调用以管理 Windows 宿主任务）。普通 Linux 不配置宿主任务时不会调用 Windows 程序。WSL 完成宿主设置后在 `conf/wsl-host.json`（root 安装为 `conf/runtime/wsl-host.json`）保存非敏感任务信息，切换 `jobs/logs` 不改变此任务。`windows/` 始终只用于原生 Windows Runner 安装。

## Runner 编号与派活

名称为 `local-<OS>-<架构>-<INDEX>`，例如 `local-linux-x64-1`、`local-macos-arm64-2`、`local-windows-x64-1`。序号按组织、OS、架构分别计算：分页查询现有 Runner（包括离线记录），取最大编号加 1，没有则从 1 开始，不填补空缺。同机重复安装、重启保留编号；并发重名会重新查询、递增，不使用 `--replace` 抢占其他机器。

每个 Runner 同时带有完整名称标签和通用架构标签。指定某一台机器：

```yaml
name: Local build
on: workflow_dispatch
jobs:
  build:
    runs-on: [self-hosted, local-linux-x64-1]
    steps:
      - uses: actions/checkout@v4
      - run: echo "Build on my local runner"
```

使用 `[self-hosted, local-linux-x64]` 可让组织内任意 Linux x64 Runner 接活。GitHub 按标签及 Runner Group 访问规则分配任务；单个 Runner 同时运行一个 job，不同组织可以同时派活。

### 每个组织多个 Runner

默认每个组织一个 Runner，同一组织的 job 依次排队。需要同一台机器并行跑多个 job 时：

```sh
ghr runner          # Runners per organization: 1 (maximum 4: 8 CPUs / 2)
ghr runner --add    # 每个组织加一个，简写 -a
ghr runner --sub    # 每个组织减一个，简写 -s
```

- 每个组织最少 1 个，最多为本机逻辑 CPU 数的一半（不足 2 个 CPU 时为 1），例如 4 核最多 2 个、8 线程最多 4 个。已经是 1 个时再减、已到上限时再加，都会提示原因并以非零退出码失败。
- 个数保存在 `conf/settings.json` 的 `runner_count`，运行中的管理服务几秒内生效，不需要重启，也不会中断正在运行的 job。保存的个数超过本机上限时（例如配置拷到核数更少的机器），按上限运行。Linux root 安装和 Windows 需要以 root / 管理员身份执行。
- 调大时按编号规则依次注册新的 Runner，例如 `local-linux-x64-4`、`local-linux-x64-5`，它们与第一个 Runner 标签相同，GitHub 会把排队的 job 分给空闲的那个。
- 每个 Runner 有独立的程序目录 `runners/<组织>/<Runner 名称>` 和工作目录 `jobs/<组织>/<Runner 名称>`，都在工作目录下。Linux root 安装和 Windows 安装中，本机所有 Runner 共用 job 的 HOME `runners/.home`，构建缓存在各 Runner 间复用。
- 调小时，多出的 Runner 空闲后才从 GitHub 注销，并删除它的程序目录和 `jobs/` 下的工作目录；正在跑 job 的会等 job 结束。
- 多个 Runner 共用这台机器的 CPU、内存、端口和 Docker：同时运行的 job 若使用固定端口、固定的容器名或 compose 项目名会互相冲突，可在 workflow 中改用随机端口或 `docker compose -p <唯一名称>`，必须互斥的 job 用 `concurrency:` 控制。

仓库创建、改名后的工作目录由官方 Runner 按实际任务创建；旧目录保留。同名仓库按组织隔离。官方 Runner 会在 `jobs/<组织>/<Runner 名称>/<仓库>/` 下再创建同名 checkout 子目录，并在该 Runner 的工作目录下维护 `_temp`、`_actions`、`_tool` 等目录。组织改名通过稳定的组织 ID 识别，Runner 空闲后以原编号重新注册，并把 `runners/<旧名>/<Runner 名称>` 程序目录迁到新组织名下；`jobs/<旧名>/` 下的工作目录保留原位，新任务使用 `jobs/<新名>/`。编号被其他机器占用而换号时，程序目录随新名称改名。

## 权限、更新与开发

默认每 300 秒查询账号的活跃组织成员关系，为有 Runner 管理权限的组织注册；个人账号仓库不在范围内。对没有权限或持续出错的组织按指数退避重试（从 `poll_seconds` 翻倍到最多 1 小时），失败原因（gh 或官方 config 的最后一行错误，已去除凭据）写入 `logs/service.log`。GitHub API 调用限时 120 秒，Runner 注册限时 180 秒，网络卡死不会阻塞管理循环。首次登录申请 `admin:org,repo`；已有凭据缺少权限时执行 `gh auth refresh -h github.com -s admin:org,repo` 并重新安装，启用 SSO 的组织还需授权。Runner 使用默认 Runner Group，安装器不会放宽组织的仓库访问策略。

编辑 `conf/settings.json` 可设置 `organizations` 白名单（默认 `[]`）、`poll_seconds`（默认 300，最低 10）、`restart_seconds`（默认 30，最低 1）、`stop_seconds`（停止时等待 job 取消的秒数，默认 30，范围 1–60，仅 Linux/macOS）。修改后执行 `ghr restart`。

凭据保存在受权限保护的 `conf/github-token`，不会传给构建子进程或写入日志。同一 OS 身份的任务仍能读取本机文件，只应接入可信组织和 workflow。Windows 上 LocalService 对 `bin\` 只读，只能写入 `conf\`、`bin\.cache` 和工作目录下的 `jobs\`、`runners\`、`logs\`，且 `conf\settings.json`、`conf\github-token` 仅可读，防止任务篡改管理员执行的脚本和配置。Windows 的 job 以 LocalService 运行，它的用户目录在系统盘，所以管理进程把 job 的 `USERPROFILE`、`HOME`、`APPDATA`、`LOCALAPPDATA`、`TEMP`/`TMP` 指向工作目录的 `runners\.home`，并设置 `GRADLE_USER_HOME`、`ANDROID_USER_HOME`、`NUGET_PACKAGES`（Java 和 .NET 直接向系统查询用户目录），Gradle、Android SDK、npm、NuGet 等缓存和临时文件不会占满系统盘，并随 `runners\` 一起搬迁和卸载。Windows LocalService 不具有管理员权限、交互桌面或个人钥匙串；Java、Docker、Xcode 等构建工具链需自行准备。

再次执行安装命令即可更新，请在没有 job 运行时升级。通过 `ghr stop` 停止的安装在升级后仍保持停止，使用 `ghr start` 恢复。重复安装沿用已保存的数据目录，新安装默认使用当前目录。旧版本（`data/` 工作目录、安装目录下的 `runner/` 程序目录及更早的布局）不会自动迁移，请先用旧版本的 `ghr uninstall` 卸载再安装；旧版本留下的 `data/` 目录可自行删除。

本地源码安装：

```sh
gh repo clone suminwell/github-runner
cd github-runner
sh install.sh
```

Windows 管理员 PowerShell 执行 `powershell -ExecutionPolicy Bypass -File .\install.ps1`。`LOCAL_RUNNER_SOURCE_DIR` 可指定源码目录，`LOCAL_RUNNER_BASE_URL` 可指定固定提交的 raw 地址。

开发验证：

```sh
bash .test/shell.sh
bash .test/wsl.sh
bash .test/install-retry.sh
bash .test/linux-compatibility.sh
bash .test/systemd-control.sh
bash .test/uninstall-recovery.sh
bash .test/status.sh
bash .test/awake.sh
# 需要 Docker；只在一次性 Linux 容器内创建账户并验证 root 安装
bash .test/root-install.sh
```

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .test/powershell.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .test/wsl.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .test/install-retry.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .test/uninstall-recovery.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .test/status.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .test/awake.ps1
```

测试使用临时目录、假 GitHub API 和系统服务接口，验证注册编号、Runner 个数、真实子进程恢复、启停、配置生效、日志跟踪和卸载；不安装本机服务，不注册真实 Runner。CI 在 Linux、macOS、Windows 上运行，分别模拟 x64/arm64 配置。root 安装测试在一次性 Debian 容器内使用真实 UID、ACL 和进程，模拟 GitHub、官方 Runner 下载内容及 systemd 接口，覆盖中断重试、普通账户接活、配置保护、启停、重装和卸载。真实组织接单、两种原生硬件及系统重启恢复仍需集成验收。
