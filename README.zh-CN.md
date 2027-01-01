<p align="center"><img src="root/assets/project.png" alt="DSH-Portable-Tools" width="160"></p>

# DSH-Portable-Tools

[English](README.md)

用于部署、启动、更新和打包 DeepSeek Harness 便携版的工具。Windows 支持 Windows PowerShell 5.1，Linux 支持带 glibc 的 x86-64 和 ARM64 系统，包括 WSL2 Ubuntu。

## 选择发行包

| 发行包 | 平台 | 入口 |
|---|---|---|
| `DSH-Portable-Tools-windows.zip` | Windows | `DeepSeekHarness/portable.cmd` |
| `DSH-Portable-Tools-linux.tar.gz` | Linux、WSL2 Ubuntu | `DeepSeekHarness/portable-tools/linux/portable.sh` |

两个发行包分别解压出名为 `DeepSeekHarness` 的文件夹，各自包含对应平台的部署工具。首次在线部署会下载相应平台的 Node.js 和 DSH。从 [GitHub Releases](../../releases/latest) 下载。

## Linux 与 WSL2 Ubuntu

在 Linux shell 中运行 `bash portable-tools/linux/portable.sh` 打开菜单，也可以在命令后加子命令直接执行。菜单可启动 Web、更新、打包、部署及自检。在线部署使用 Bash、`curl`、GNU `tar` 和常规系统工具，运行及更新需要 `flock`，启动、自检、清单导入及离线归档需要 Python 3。WSL2 可从 `/mnt/c` 等 Windows 盘运行解压后的工具，建议把**安装目录**放在 Ubuntu 的 `$HOME` 下。Windows 盘挂载未启用 Linux 权限元数据时，DSH 无法将凭据限制为仅所有者可读写，启动前会给出提示。

```bash
# 在解压得到的 DeepSeekHarness 文件夹中运行
bash portable-tools/linux/portable.sh deploy "$HOME/DeepSeekHarness" --version 0.2.2-rc.5

# 使用安装目录里的脚本
portable="$HOME/DeepSeekHarness/portable-tools/linux/portable.sh"
bash "$portable" doctor
bash "$portable" start --port 3080
```

启动时会显示等待进度，Web 就绪后打印浏览器地址。按 Ctrl+C 可退出。WSL2 未指定端口时自动选择空闲端口，也可显式指定 `--port 3081`。WSL2 启用本机端口转发时，可以在 Windows 浏览器打开同一地址。启动默认等候 120 秒，WSL 的 Windows 挂载盘上等候 240 秒。可通过 `DSH_PORTABLE_START_TIMEOUT` 调整秒数，`0` 表示持续等待。`doctor` 会核对运行时、Profile 锁文件、Bundle、pnpm 路径和 peer 依赖。部署显示各阶段进度，失败时打印保留下来的诊断日志路径。

| 操作 | 命令 |
|---|---|
| 指定 Node.js 版本 | `bash portable-tools/linux/portable.sh deploy "$HOME/DeepSeekHarness" --version 0.2.2-rc.5 --node 24.22.1` |
| 从部署清单安装 | `bash portable-tools/linux/portable.sh deploy "$HOME/DeepSeekHarness" --manifest release.deploy.json` |
| 复用已有的 Linux 便携 Node.js | 在部署命令末尾加 `--node-dir /path/to/wsl-node`。工具会检查架构和所需版本，再复制到安装目录 |
| 运行 DSH CLI | `bash "$portable" dsh --version` |
| 更新 DSH 或同时更新 Node.js | 停止 DSH 后运行 `bash "$portable" update 0.2.2-rc.5`，需要时加 `--node 24.22.1` |
| 导出跨平台部署清单 | `bash "$portable" manifest > release.deploy.json` |
| 打包离线安装 | `bash "$portable" package portable.tar.gz`，需要带 Profile 插件时加 `--with-plugins` |
| 恢复离线安装 | `bash portable-tools/linux/portable.sh restore portable.tar.gz "$HOME/dsh-restored"` |

在线部署可使用尚不存在的路径或空目录。离线恢复要求目标路径尚不存在。在线部署默认选用匹配本机架构的 Node.js LTS，并校验官方 SHA-256。精确版本可通过 `--node` 固定。Linux 离线归档用于相同 CPU 架构的 Linux 或 WSL2 机器，包含运行时和工具；带插件的归档还包含 Profile 依赖及其安装元数据。迁移到不同操作系统或 CPU 架构时使用部署清单，它会重新安装目标平台的依赖。部署清单和 Linux 归档都不包含凭据、聊天记录或工作区文件。Linux 联网遵循 shell 的 `HTTPS_PROXY`、`HTTP_PROXY` 和 `NO_PROXY` 设置。

更新 Linux 工具时，先退出 DSH，再将新发行包中的 `portable-tools` 合并到当前安装目录。`start` 会在启动前打印 ROOT、DSH_HOME、Node、pnpm、Web Profile 配置、锁文件和存储路径的检查结果。完整的安装与 peer 依赖检查可用 `doctor`。

## Windows 首次部署

1. 下载 Windows ZIP，将整个 ZIP 解压。打开解压得到的 `DeepSeekHarness` 文件夹，双击 `portable.cmd`。它会打开工具菜单，并在当前目录生成带自定义图标的 `DSH Portable Setup.lnk`。
2. 在部署菜单选择来源。把清单 JSON 和可选的 `.credentials.zip` 放在解压后的 `DeepSeekHarness` 根目录，即可按编号选择。也可输入 `B` 打开 Windows 文件选择窗口，或直接输入路径。密钥 ZIP 可按回车跳过。

   | 选项 | 部署来源 |
   |---|---|
   | 1 | 已打包的纯净版或含插件版 ZIP |
   | 2 | 指定 DSH 版本，例如 `0.2.2-rc.5`。脚本在线下载 Node 和 DSH |
   | 3 | 部署清单 JSON。脚本按清单中的版本在线安装 |

3. 到「选择部署目录」时，按回车即可装到解压得到的 `DeepSeekHarness` 文件夹。也可输入 `B` 选择空目录，或手动填写一个新目录。已有运行时或用户数据的安装目录不能用作部署目标。
4. 部署完成后，在安装目录双击 `portable.cmd`，按 **1** 启动 DSH Web。快捷方式首次运行会应用自定义图标，CMD 退出前会暂停，方便查看结果。

## 更新已有安装中的工具

退出 DSH 并关闭便携工具菜单。解压新工具 ZIP，把其中的 `portable-tools` 文件夹合并到现有 DSH 安装根目录，替换同名工具文件。更新后运行一次 `portable-tools\portable.cmd`，会更新原有快捷方式。移动安装目录后，在新位置运行一次 `portable.cmd` 即可重新生成快捷方式。需要更新 DSH 或插件时，选择 **2**。

### 锁文件自动修复

Windows 版每次启动 DSH、扫描插件更新前和完成插件更新后都会检查 Web Profile 的 `pnpm-lock.yaml`。如果它和 `package.json` 不一致或缺失，工具会先使用与当前清单匹配的 `node_modules\.pnpm\lock.yaml` 或升级/修复备份锁文件；都不可用时，再使用当前已安装的依赖让 pnpm 只重建锁文件（保留已安装版本），并用冻结安装同步虚拟存储。锁修复直接调用便携 pnpm，不经过 DSH 的插件兼容性检查，因此升级前尚未替换的旧插件不会导致维护操作被拒绝。只需修锁时，更新会在插件扫描前直接完成修复，随后逐个更新插件；确实需要整批恢复时，才使用扫描选出的精确兼容版本。修复前会把 Profile 文件保存到 `backup\pnpm-lock-repair\` 或 `backup\pnpm-store-repair\`，校验失败会恢复原文件。正常的启动检查可用菜单 **5**；它只检查，不修改文件。

### 插件更新与安全审查期

更新开始前，如果某些第三方插件的版本查询失败，程序会在应用更新前询问是否重新检测这些插件。更新某个插件时，如果 pnpm 的 `minimumReleaseAge` 安全审查期拦截了最新兼容版本，程序会自动检查低于被拦截版本、高于当前已安装版本且兼容目标 DSH 的上一个版本，并询问是否改用该版本：`y` 仅此插件回退，`a` 是 Yes to all（本次运行的后续安全审查期回退不再逐个询问），`r` 重试当前被拦截版本，`n` 保留当前版本。便携更新器以严格安全审查模式调用 pnpm，不会让 pnpm 自动写入 `minimumReleaseAgeExclude`。使用 `-Yes` 的非交互更新同样不会询问或接受回退。未获批准的依赖构建脚本不会自动执行，但 pnpm 会把它们记为 `allowBuilds` 的待决定项而不再让更新中止；可稍后在 DSH 插件页面或 `pnpm approve-builds` 中审批。

## 打包与迁移

从已安装的便携版菜单选 **3**，然后选择包的类型。

| 选项 | 产物 | 迁移用法 |
|---|---|---|
| 1 | 纯净版 ZIP，包含 DSH、Node 和完整部署及打包工具 | 在目标机直接解压并运行根目录的 `portable.cmd`，也可用部署菜单的 **1** 导入 |
| 2 | 含插件版 ZIP，另包含已安装的 Profile 插件和可移植的配置 | 与纯净版 ZIP 的用法相同，解压后的安装也能再次打包 |
| 3 | 单个部署清单 JSON，记录 DSH、Node 和受支持的 Profile 依赖版本 | 在目标机解压工具发行 ZIP，从首次部署菜单选 **3** 导入 JSON |
| 4 | 独立密钥及设置 ZIP，含模型 API 地址和 DSH 自带 MCP 管理器配置 | 按清单或 ZIP 部署时同时选择 `.credentials.zip` |

私密备份递归包含 `config/` 普通文件，包括 `openalex.key` 和子目录，跳过两个运行锁。外部 MCP 和技能请先按[扩展登记说明](root/README-packaging.md#迁移本地-mcp-和技能)登记，再分别导出清单和密钥 ZIP。Linux/WSL 在安装根目录使用 `runtime/node/bin/node portable-tools/portable-extensions.cjs register-openalex .` 登记旧 OpenAlex，运行 `bash portable-tools/linux/portable.sh credentials ~/private.zip` 导出未加密私密包。`deploy` 或 `restore` 可加 `--credentials ~/private.zip`，本地归档恢复可加 `--extensions deployment.json`。已有安装用 `portable.sh extensions deployment.json` 补装。请先审阅技能正文和配置，密钥包只在自己的设备间传输。

**Windows 工作区写入诊断**。在出现问题的 DSH 工作区写入会话中，从工作区根目录运行 `& '安装目录\portable-tools\Test-DshWorkspace.ps1' -Projects '项目1','项目2' -Probe`，替换为实际路径。省略 `-Projects` 只检查根目录，省略 `-Probe` 只读取令牌、SID 和完整性标签。探测只创建并清理临时测试文件和目录，不更改权限。请勿使用管理员或完全权限会话代替受限会话。

打包运行时 ZIP 需要 7-Zip。单独导出清单或密钥包均无需 7-Zip。也可以在打包运行时 ZIP 时输入 `y` 和 `INCLUDE`，同时生成密钥包。密钥 ZIP 未加密，请单独保管。[完整打包与迁移说明](root/README-packaging.md)

## 联网代理

在线部署、更新、需要联网的依赖修复，以及下载 7-Zip 时，工具会先询问是否使用本机代理。回车或输入 `Y` 使用已配置的代理，输入 `N` 直接连接。已有 7-Zip 时打包、导入本地 ZIP 和仅导出 JSON 都可离线操作。命令行可用 `-ProxyMode Configured` 或 `-ProxyMode Direct` 指定本次联网方式。详细参数见[打包与迁移说明](root/README-packaging.md#联网代理)。

## 已安装版菜单

| 选项 | 功能 |
|---|---|
| 1 | 启动 DSH Web |
| 2 | 更新 DSH 或 Profile 插件 |
| 3 | 打包纯净版、含插件版或仅导出部署清单 |
| 4 | 从 ZIP、指定 DSH 版本或部署清单部署 |
| 5 | 检查启动条件 |
| 6 | 诊断和恢复配置 |
| 7 | 修复 Web Profile 依赖 |

系统界面是中文时默认使用简体中文，其他语言默认使用英文。可在启动前设置 `DSH_PORTABLE_LANG=zh-CN` 或 `DSH_PORTABLE_LANG=en`。遇到乱码或配置解析失败时，选 **6** 查看受影响的文件和解析位置，也可从验证通过的备份分别恢复用户级和 Web Profile 级补丁。[配置诊断与恢复](root/README-packaging.md#配置诊断与恢复)

## 构建工具发行包

在仓库根目录运行以下命令。Windows ZIP 由 Windows PowerShell 5.1 构建，Linux tarball 可在 Linux、WSL2 或 Windows 上用 Python 3 构建。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File launcher/build-release-zip.ps1
```

```bash
python3 launcher/build-release-tar.py
```

产物位于 `dist/`。推送 Git 标签时，GitHub Actions 构建 Windows ZIP 和 Linux tarball，并添加到对应 Release。手动运行工作流也可以构建并下载产物。

要验证 Linux 在线部署、Web 启动、清单导出和离线恢复，可在能访问 Node.js 和 npm 下载源的 Linux 或 WSL2 中运行 `bash tests/portable-linux-smoke.sh`。
