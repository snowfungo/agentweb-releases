# Agentweb 发行版

这里提供 Agentweb 的[安装包和发布记录](https://github.com/snowfungo/agentweb-releases/releases)。首次安装默认使用稳定版 Full，包含 Web、Host 和配套的 OMP。运行发行版无需 Node.js、npm、Bun 或 GitHub 令牌。已经在使用源码版的用户请先看[迁移与回退](#migration)。

<a id="single-binary"></a>

## 一行安装

用日常运行 Agentweb 的用户登录后执行。默认注册两个当前用户的登录服务，立即启动并检查 Web 和本机 Host 的连接。初次安装后打开 <http://127.0.0.1:30277/>。默认仅允许本机访问。安装器不会修改 shell 配置或系统 PATH。

**macOS 和 Linux** 支持 arm64 和 x64。安装时需要 Python 3.9+、curl、tar 和 OpenSSL 3。macOS 也可通过 Xcode 命令行工具中的 Swift 和 CryptoKit 验签。macOS 需要已登录的图形会话，Linux 需要可用的 systemd 用户实例。

```sh
curl -fsSL https://snowfungo.github.io/agentweb-releases/install.sh | sh
```

**Windows x64** 使用 PowerShell 5.1+、curl.exe 和任务计划程序。安装时需要 OpenSSL 3（Git for Windows 通常自带）或已安装的 Node.js 来验签。

```powershell
& ([scriptblock]::Create((Invoke-RestMethod https://snowfungo.github.io/agentweb-releases/install.ps1)))
```

一行命令会直接执行从官方站点获取的脚本。也可以先保存并审阅 [install.sh](https://snowfungo.github.io/agentweb-releases/install.sh) 或 [install.ps1](https://snowfungo.github.io/agentweb-releases/install.ps1)，再按下表传参。安装器内置 Ed25519 公钥，校验签名后才读取清单内的版本、通道和文件摘要。下载包必须同时通过长度和 SHA-256 校验才会解压。安装器还会校验 OMP、核对版本与协议，并运行 `preflight`。请通过可信渠道取得脚本，镜像上的清单和公钥无法证明安装脚本本身可信。

| 用途 | macOS / Linux | Windows PowerShell |
| --- | --- | --- |
| 初次安装时指定本机端口 | `sh install.sh --port 8080` | `.\install.ps1 -Port 8080` |
| 切换到测试通道 | `sh install.sh --channel beta` | `.\install.ps1 -Channel beta` |
| 切换到稳定通道 | `sh install.sh --channel stable` | `.\install.ps1 -Channel stable` |
| 安装指定版本，例如 0.1.2 | `sh install.sh --version 0.1.2` | `.\install.ps1 -Version 0.1.2` |
| 分开下载 Lite 和同版本 OMP | `sh install.sh --lite` | `.\install.ps1 -Lite` |
| 只解包和验证，手动启动 | `sh install.sh --no-service` | `.\install.ps1 -NoService` |
| 通过内网镜像安装 | `sh install.sh --mirror https://mirror.example.com/agentweb` | `.\install.ps1 -Mirror https://mirror.example.com/agentweb` |
| 安装本地离线包 | `sh install.sh --offline ./bundle` | `.\install.ps1 -Offline .\bundle` |
| 用预先下载的包安装，保留在线更新设置 | `sh install.sh --staged ./bundle` | 仅 macOS / Linux |
| 升级或迁移时等待当前任务结束 | `sh install.sh --wait` | 仅 macOS / Linux |

只解包适用于手动运行或仅运行远程 Host 的设备。使用下表的程序路径。首次连接时执行 `agentweb host login --url https://agentweb.example.com`，将示例地址替换为实际的 HTTPS 入口，从标准输入提供令牌。已有连接时用 `host login --add --url` 增加入口，保留原有连接。运行 `agentweb host` 即会复用当前用户已保存的连接。手动部署需自行设置通道和镜像环境变量。

| 平台 | 程序路径 | 服务状态 |
| --- | --- | --- |
| Linux | `~/.local/share/agentweb/binary/current/agentweb` | `systemctl --user status agentweb agentweb-host` |
| macOS | `~/.local/share/agentweb/binary/current/agentweb` | `launchctl print gui/$(id -u)/io.agentweb` 和 `launchctl print gui/$(id -u)/io.agentweb-host` |
| Windows | `$env:LOCALAPPDATA\agentweb\binary\current\agentweb.exe` | `Get-ScheduledTask -TaskName agentweb,agentweb-host` |

保留 `current` 目录内的配套文件。程序和它的上级目录需要由当前用户拥有并可写。可在终端运行程序的 `--version` 和 `host status` 命令。Linux 日志通过 `journalctl --user -u agentweb -u agentweb-host` 查看，macOS 日志位于 `~/Library/Logs/agentweb/`。Windows 在任务计划程序中查看登录任务的运行结果。

## 在线更新和镜像

在 **设置 → 系统** 检查更新，确认目标版本、涉及的主机和会话，再批准升级。可以在主机页面查看各 Host 和 OMP 的更新状态。操作前等正在进行的任务结束。升级会重启相关进程，浏览器连接会短暂中断。

使用安装脚本升级或迁移时，如果原 Host 正忙，默认中止切换。在 macOS 或 Linux 可加 `--wait`，让 Host 暂停接收新任务，最多等待 30 分钟，超时则不切换。可以与 `--staged`、`--migrate-source` 一起使用。

默认从公开的 GitHub Releases 下载[最新稳定版签名清单](https://github.com/snowfungo/agentweb-releases/releases/latest/download/manifest.json)。测试通道使用 [GitHub Pages 上的 beta 清单](https://snowfungo.github.io/agentweb-releases/channels/beta.json)。指定版本时，直接读取对应 Release 的 `releases/download/v<version>/manifest.json`。安装包始终按已签名的具体版本下载。

在线更新时，直连下载失败的 Host 会使用已保存的连接向 Server 请求清单或安装包。Server 验证后缓存发行文件，Host 收到文件后仍会独立验证。无需额外配置镜像或 GitHub 令牌。首次运行安装脚本时尚未使用 Host 连接，无法直连时可使用下方的本地安装方式。

安装时指定的通道和镜像会写入 Web、Host 的服务配置。也可设置 `AGENTWEB_UPDATE_CHANNEL=stable` 或 `beta`，以及 `AGENTWEB_UPDATE_MIRROR`。命令行参数优先。指定历史版本时去掉标签的 `v`，测试版需同时指定 `beta`。指定版本只选择本次安装目标，后续更新继续跟踪对应通道。手动改回官方源时传 `--mirror ''` 或 `-Mirror ''`。

镜像使用 HTTPS 地址，禁止在地址中嵌入凭据、查询参数或片段。把以下路径原样放到镜像根目录，保留签名信封和文件名。先同步安装包和版本清单，最后再更新通道清单。

```text
channels/stable.json
channels/beta.json
versions/<version>.json
releases/download/v<version>/<filename>
```

安装脚本指定镜像后直接从镜像读取这些文件。在线更新指定镜像后优先访问镜像，镜像不可用时再尝试官方源。请在受限网络中按访问策略配置出口。镜像可以返回旧的有效签名清单，部署固定版本时请同时指定版本号并核对发布记录。

## 离线安装

从同一条 [Release](https://github.com/snowfungo/agentweb-releases/releases) 下载 `manifest.json` 和目标平台的 Full 压缩包，放在同一个 `bundle` 目录。文件名无需修改。把可信的安装脚本一并复制到离线机器。执行上表的离线命令。使用测试包时加 `--channel beta` 或 `-Channel beta`。

| 平台 | Full 压缩包 |
| --- | --- |
| Apple Silicon | `agentweb-darwin-arm64.tar.gz` |
| Intel Mac | `agentweb-darwin-x64.tar.gz` |
| Linux arm64 | `agentweb-linux-arm64.tar.gz` |
| Linux x64 | `agentweb-linux-x64.tar.gz` |
| Windows x64 | `agentweb-windows-x64.zip` |

如需离线使用 Lite，在扩展名前加 `-lite`，并另带同版本的 `ompweb-omp-<平台>`，例如 `agentweb-linux-x64-lite.tar.gz` 和 `ompweb-omp-linux-x64`。Windows 的配套文件为 `ompweb-omp-windows-x64.exe`。安装时追加 `--lite` 或 `-Lite`。

离线安装仍会完成验签。安装器只读取本地发行文件，并为托管服务设置 `AGENTWEB_DISABLE_AUTOUPDATE=1`。这项设置只关闭软件更新，模型、已关联的远程主机等功能仍可能访问网络。以后可再次用本地包安装新版本，或设置环境变量 `AGENTWEB_DISABLE_AUTOUPDATE=0` 后重新执行联网安装命令以开启在线更新。

macOS 和 Linux 也可以用 `sh install.sh --staged ./bundle` 安装同样的本地文件。安装过程与 `--offline` 使用相同的校验和切换流程。服务沿用联网安装的更新设置，默认允许在线更新，已明确禁用更新的配置会保留。`--staged` 与 `--offline` 不能同时使用。

<a id="migration"></a>

## 迁移与回退

### 从源码版迁移

1. 先记录原版、启动命令、端口和数据目录，关闭活跃会话，暂停可能触发新工作的调度。确认同一用户的 `agentweb host status` 显示空闲。如果已有升级事务，先用原安装完成恢复。
2. 在 Web、Host 和其他写入端停止时，对数据目录做一次一致性备份并限制为本人可读。默认目录 `~/.omp/agent` 包含会话、模型配置、认证、`agentweb-settings.json` 与 `agentweb/` 下的 Bot、分组、主机绑定、调度和资料库。使用 `PI_CODING_AGENT_DIR`、`PI_CONFIG_DIR` 或 XDG 数据布局时，备份实际路径及外部会话目录。另存原服务设置、源码目录和原启动环境。保留自定义密码哈希及代理认证设置。
3. 如果原来通过仓库的 `node bin/omp-web.js service install` 托管，恢复原服务到正常运行、空闲的状态。在同一用户下执行以下迁移命令。若指定过 `AGENTWEB_SERVICE_ROOT`，请在同一环境执行。迁移会检查原服务的注册信息和 Host 归属，保留数据目录、监听配置和认证设置。检测到自定义 `AGENTWEB_OMP_BIN` 时会中止，以免静默替换自定义运行时。

```sh
curl -fsSL https://snowfungo.github.io/agentweb-releases/install.sh | sh -s -- --migrate-source
```

```powershell
& ([scriptblock]::Create((Invoke-RestMethod https://snowfungo.github.io/agentweb-releases/install.ps1))) -MigrateSource
```

4. 如果以前在前台运行，先手动停止 Web 和独立 Host，保留原启动命令，用原数据目录、`AGENTWEB_PASSWORD_HASH`、`AGENTWEB_TRUSTED_HEADER_SHA256` 和端口执行普通安装。新服务默认仅监听 `127.0.0.1`。其他服务管理器、托盘和自定义任务需要先导出并停用原有注册，避免两套服务读写同一目录。仅运行远程 Host 的机器使用 `--no-service` 或 `-NoService`，停掉旧 Host 后把原启动命令改为新程序的 `host` 子命令，保留原连接和服务环境。
5. 打开原地址，核对版本、Host 在线状态、OMP 版本、模型、已有会话和 Bot。确认无误后恢复调度。不要同时启动保留的源码版。

### 回退

安装器在停服前验证候选版本。切换时会请求 Host 停止接收新任务，忙碌时中止。新服务启动后会检查 Web 登录入口、Host 连接和 OMP 可用性。激活失败时安装器会尝试恢复原服务。确认主机空闲且当前服务在运行时，也可以用保存的安装脚本手动回退，无需联网。

```sh
sh install.sh --rollback
```

```powershell
.\install.ps1 -Rollback
```

手动回退恢复上一次由安装脚本替换的服务。源码迁移后可恢复原服务定义和原源码版本，需保留原服务目录和 Node 环境。应用内升级不会覆盖安装脚本保存的这份记录。重新执行安装脚本会轮换上一次记录。首次全新安装没有旧服务时，回退会撤销登录服务并保留程序副本。前台或自管 Host 则手动切回原启动命令。

回退只处理程序和服务注册，保留当前用户数据。若旧版无法读取升级后的数据，先停掉所有写入端并另存现状，再按需恢复同版本快照。共享 OMP 会话和认证可能已有新记录，请在覆盖前单独核对。服务切换失败或被中断时，先检查两个服务的注册路径、运行状态和 `binary` 下的保留目录，避免同时启动两个版本。
