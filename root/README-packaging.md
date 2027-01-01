# Portable DSH 打包

运行 `portable.cmd`，选 **3**。也可从安装根目录直接运行 `portable-tools\package-portable.cmd`。

依赖 Windows PowerShell 5.1+，不依赖 Python 或全局 Node。自动从 PATH、7-Zip 注册表安装位置、Program Files 和本地工具缓存查找 7-Zip。

未找到 7-Zip 时，会询问是否自动下载，默认 **N**。选 **Y** 后，从 [7-Zip 官方下载页](https://www.7-zip.org/download.html) 获取官方 GitHub Release 的 `7zr.exe` 和 Extra 工具包，用前者解压出支持 ZIP 的 `7za.exe`，缓存到 `portable-tools\tools\7zip-portable\7za.exe`。无需系统安装或管理员权限，下次复用缓存。拒绝或下载失败则退出。仅下载工具时需要网络。

- **Clean / 纯净版**（回车默认）：DSH、Node、pnpm 和启动维护脚本，不含用户插件。
- **Plugins / 含插件包版**：额外包含各已安装 Profile 的插件代码、启用清单和通过检查的恢复锁文件。需要恢复插件依赖时，可从选单 **7** 使用 Profile 锁文件。Windows 版每次启动和更新时会自动修复与 `package.json` 不一致或缺失的 Web Profile 锁文件，并保留修复前备份。
- **Manifest / 仅配置清单**：只生成部署用的 JSON，不包含便携工具或运行时，也不需要 7-Zip。

```powershell
# 仅检查文件与大小，不生成文件
.\portable-tools\package-portable.cmd -Variant Clean -DryRun
.\portable-tools\package-portable.cmd -Variant Plugins -DryRun

# 指定输出文件或 7-Zip 路径（cmd 入口同样支持这些参数）
.\portable-tools\package-portable.cmd -Variant Clean -OutputPath "D:\output\DSH-0.2.1-rc.4-clean.zip" -SevenZipPath "D:\Program Files\7-Zip\7z.exe"

# 无交互自动化，明确允许缺少 7-Zip 时下载（Never 则禁止下载）
.\portable-tools\package-portable.cmd -Variant Plugins -NonInteractive -SevenZipDownload Allow
```

默认输出到 `dist`，版本号读取已安装的 `@deepseek-ai/dsh/package.json`，时间格式为 `yyyyMMdd-HHmmss`：

```text
DeepSeekHarness-portable-<DSH版本>-<时间>-clean.zip
DeepSeekHarness-portable-<DSH版本>-<时间>-plugins.zip

例如：
DeepSeekHarness-portable-0.2.1-rc.4-20261110-120000-clean.zip
DeepSeekHarness-portable-0.2.1-rc.4-20261110-120000-plugins.zip
```

自定义 `-OutputPath` 时，文件名也必须包含当前 DSH 版本，并以对应的 `-clean.zip` / `-plugins.zip` 结尾。不会覆盖已有文件。压缩后先做 7-Zip 完整性检查，再核对 ZIP 文件列表与允许列表完全一致；成功后才生成最终文件名。失败会返回非零退出码并清理本次临时文件。

`-NonInteractive` 要求明确指定 `-Variant Clean`、`-Variant Plugins` 或 `-Variant Manifest`。缺少 7-Zip 且未明确允许下载时，会失败退出。`-DryRun` 不写文件，也不会下载工具。

## 包含与排除

使用允许列表，只收录：

- 根目录的 `portable.cmd` 和文件夹图标配置。解压后首次运行 `portable.cmd` 会创建部署快捷方式。
- `portable-tools` 中的部署、打包、启动、诊断、修复和更新脚本，以及配套语言文件、图片、图标和文档。解压后可直接使用这些工具再次部署或打包，不必另下载工具发行包。
- `package.json` 和存在时的 `package-lock.json`。
- `node_modules`：已安装的 DSH、pnpm 和运行依赖。
- `runtime\node`：随包 Node、npm、Corepack 及其依赖和许可证。

两种版本都排除根目录 `config`、工作目录、`cache`、`logs`、`backup`、`scripts`、原始 Node ZIP 和未列入清单的工具，以及 `data` 下的凭据、账户、历史会话、附件、皮肤、存储和个人设置。纯净版排除用户数据。

含插件包版收录 `data\profiles\<profile>\node_modules` 的已安装代码，并生成 Profile 的依赖清单、`dsh.profile.bundles` 启用列表和通用 hoisted 工作区配置。与依赖清单匹配、通过公开来源和可移植性检查的 pnpm 锁文件会一并生成。若锁文件缺失、与清单不符，或依赖来自本地路径或私有源，打包时会提示该 Profile 缺少锁定恢复文件。旧 `.modules.yaml`、pnpm 工作区状态、原有 Profile 配置、`.plugin-manager` 和构建授权均排除在外。

Web Profile 的文件按用途迁移：

| 文件 | 迁移处理 |
|---|---|
| `cordis.patch.yml` | 独立密钥包导出模型提供商、默认模型和受支持的 MCP 设置 |
| `cordis.yml` | DSH 启动时生成的空组合入口，由目标机重建 |
| `package.json` | 含插件 ZIP 和 JSON 清单保存依赖与启用列表，在目标机重建 |
| `pnpm-lock.yaml` | 含插件 ZIP 收录通过检查的锁文件。JSON 清单部署时重新解析间接依赖 |
| `pnpm-workspace.yaml` | 生成目标机用的工作区配置。源机的脚本授权和发行时间例外需按目标机需求配置 |
| `.plugin-manager` | 插件管理诊断日志和进程状态，留在源机 |
| `node_modules` | 含插件 ZIP 携带已安装文件。JSON 清单部署在线安装 |

运行依赖内部额外过滤 `.env` / `.env.*`、`.credentials` / `.credentials.*`、`credentials` 及其 JSON/YAML/TOML/INI/CONF/TXT 文件、`.npmrc` / `npmrc`、`.netrc`、SSH/AWS/Azure/GPG 配置目录、私钥/证书容器常见扩展名、版本控制目录、`.cache`、日志和临时文件。不按 `credentials.js` 这类库文件名删除依赖。遇到符号链接或 junction 会中止，避免跟随链接带入外部文件；当前支持独立安装的依赖树，不支持直接打包带链接的 pnpm 布局。

这里的“最小可用”指不携带个人数据、工作文件、缓存和重复安装包；保留已安装依赖树和 Node 发行文件，避免盲目裁剪造成动态加载、原生模块或后续升级失败。脚本不扫描所有源文件中的任意自定义密钥；如果曾直接把密钥写进程序或依赖源码，需先移除。

## 单独打包密钥配置

选择纯净版或含插件包版后，密钥提示默认选 **N**。输入 **`y`** 后会列出将要归档的相对路径和输出位置，输入 **`INCLUDE`** 才会生成同名的 `.credentials.zip`。两次确认都在打包前完成。拒绝第二次确认会继续生成主包。非交互和 `-DryRun` 跳过这一选项。

只需要迁移设置时，选择主菜单 **3 → 4** 单独导出 `.credentials.zip`，无需 7-Zip。清单部署时同时选择清单 JSON 和这个 ZIP。

- `data/.credentials.yaml`、`data/.env`、根目录 `.env` 和整个 `config/` 下的普通文件逐字节备份，包括 `config/openalex.key`、`config/npmrc`、子目录和隐藏文件。跳过 `config/.portable.lock` 和 `config/.portable-web.lock`，不记录空目录。请检查文件列表，防止带走无关隐私文件。拒绝链接、目录联接、路径冲突和覆盖已有文件。
- DSH 用户层和各 Profile 的补丁导出内置模型提供商及默认模型设置。模型的 API 地址、协议、模型列表、密钥引用和默认推理强度随对应 Profile 一起恢复。
- MCP 设置包括 `mcp-manager` 和补丁顶层 `insert` 中直接声明的 `@deepseek-ai/dsh-mcp-client`。支持普通 YAML 数据。`!!js`、YAML 别名、嵌套插入及其他插件条目需另行迁移。stdio 服务的命令、路径和本机程序需在目标机可用。旧版 OpenAlex 本地启动器缺少服务入口或指南文件时，部署会保留其配置并标记为停用。重新安装服务后，可改用便携 Node.js 直接运行服务器的 `dist/index.js`，使服务器从自己的 npm 包加载指南。
- 「MCP 连接器」市场插件的已配置连接使用「已安装 → 配置备份」导出脱敏 JSON，在目标机重新导入并填写占位符。OAuth 项需重新授权。

**密钥 ZIP 未加密。** 确认画面只显示归档路径。请私下保存和传输这份 ZIP。含扩展的 JSON 会携带所选技能正文，分享前请检查是否含私有内容。只恢复可信来源的包和配置。

## 迁移本地 MCP 和技能

Windows 和 Linux 共用安装根目录的 `portable-extensions.json`。旧 OpenAlex 安装可在源机安装根目录用新版工具执行以下命令。它从 `tools/openalex/package-lock.json` 读取确切版本，登记 `skills/openalex-guide/SKILL.md`，不执行旧配置中的命令。

```powershell
.\runtime\node\node.exe .\portable-tools\portable-extensions.cjs register-openalex .
.\runtime\node\node.exe .\portable-tools\portable-extensions.cjs doctor .
```

其他扩展可按如下结构登记。每个 ID 对应一个 `tools/<id>` npm 项目，使用 npm v3 锁文件、单个直接依赖和带完整性校验的公共 npm 包。`entry` 相对于该 npm 包。`skills` 逐项指定技能文本文件，`mcpServers` 对应客户端 ID 或服务器名，`credentials` 只列引用名。

```json
{"schemaVersion":1,"extensions":[{"id":"example","package":"@example/server","version":"1.2.3","entry":"dist/index.js","platforms":["win32","linux"],"skills":["skills/example/SKILL.md"],"mcpServers":["example"],"credentials":["EXAMPLE_KEY"]}]}
```

登记后重新导出部署 JSON 和私密 ZIP。未登记的安装仍导出 v1。v2 清单含锁定依赖和技能文本（每文件最多 128 KiB，整个清单最多 1 MiB）。工具目录不会直接进入运行时主包。用清单部署时会在恢复凭据前运行 `npm ci --ignore-scripts`，需要联网，不支持依赖安装脚本的工具。若使用本地运行时 ZIP，在 `deploy-portable.ps1` 命令加 `-ExtensionManifestPath .\deployment.json`。已有安装可用 `node portable-tools/portable-extensions.cjs install . deployment.json` 补装，须使用便携 Node。遇到不同版本、锁文件或已修改的技能会保留本地文件并报错。升级时检查本机依赖，不自动升级外部包。

已登记的旧 OpenAlex 启动器恢复时改用本机 `node`、参数 `["portable-tools/portable-extensions.cjs","run-local","openalex"]` 和工作目录 `${credential:DSH_PORTABLE_ROOT}`。其他 stdio 服务可按同一方式配置，替换最后一个 ID。直接声明的客户端需启用 `expandTemplates`，通过 `env` 映射 `${credential:EXAMPLE_KEY}`。OpenAlex 另兼容 `config/openalex.key`。恢复时缺少入口或技能的相关连接保留为停用，补装后再手动启用。只恢复自己信任的清单和连接配置。

## 部署与解压使用

在目标机解压工具发行 ZIP，双击根目录的 `portable.cmd`，即可进入部署菜单并创建快捷方式。已有安装可运行根目录的 `portable.cmd` 并选择 **4**。**1** 从主 ZIP 解包，**2** 从公网下载并安装指定 DSH 版本，**3** 按 JSON 清单部署。把清单 JSON 和可选的 `.credentials.zip` 放在解压后的工具根目录，即可按编号选择，也可输入 `B` 打开 Windows 文件选择窗口或直接输入路径。密钥 ZIP 可按回车跳过。到目标目录这一步，按回车可使用解压后的工具根目录，也可输入 `B` 选择空目录或直接填写新路径。已有安装会受到保护。手动部署时，也可以把主 ZIP 和密钥 ZIP 依次解压到同一个新目录。部署完成后从目标目录运行 `portable.cmd`，选 **1** 启动 Web，或调用 `portable-tools\dsh.cmd --help` 使用 CLI。部署和运行无需预装 Node 或 7-Zip。

在线部署会从 Node.js 下载并校验 Windows ZIP，再从公共 npm 注册表安装指定 DSH 版本。默认选择匹配系统架构的 Windows Node LTS，也可传入 `-NodeVersion` 固定稳定版。

在原设备上选 **3 → 3** 导出 JSON 清单，再在新设备的首次部署菜单选 **3** 导入。也可从新解压的 Windows 工具包运行 `package-portable.ps1 -Root 'D:\DSH' -Variant Manifest -OutputPath 'D:\dsh.deploy.json' -NonInteractive`，直接读取已有安装。清单记录 DSH 和 Node 版本、Profile 的直接依赖版本或公开 GitHub 提交及插件启用列表。部署时重新解析间接依赖。清单不携带会话、用户补丁、插件设置或密钥。遇到本地、私有或无法固定版本的依赖时，导出会提示对应的包。请仅使用信任来源的清单。

```powershell
.\portable-tools\package-portable.cmd -Variant Manifest -NonInteractive
.\portable-tools\deploy-portable.ps1 -Version 0.2.2-rc.5 -Destination 'D:\DSH Portable' -NonInteractive
.\portable-tools\deploy-portable.ps1 -ManifestPath '.\DSH-deploy.json' -Destination 'D:\DSH Restored' -NonInteractive
```

## 联网代理

选择「在线下载并部署指定 DSH 版本」或「按 JSON 清单部署」后，第一项询问是本次是否使用本机代理。更新、需要下载依赖的修复、以及需要下载 7-Zip 的打包也使用相同选项。回车或 `Y` 使用代理环境变量和 Windows 代理配置，`N` 直接连接。这个选择会沿用到同一次操作中的后续下载。选择代理后遇到连接失败时，可明确选择直连重试。

用 PowerShell 脚本自动化时，可加 `-ProxyMode Configured` 或 `-ProxyMode Direct` 跳过询问。`-NonInteractive`、以及更新脚本的 `-Yes`，未指定代理模式时沿用本机配置。

## 配置诊断与恢复

在选单选 **6**，或从安装根目录运行 `portable-tools\diagnose-config.cmd`。启动前、升级前和升级后会使用当前安装的 DSH 解析器检查用户级与 Web Profile 级补丁，并检查 Web Profile 清单与 pnpm 工作区配置。补丁 YAML 支持带 BOM 和不带 BOM 的 UTF-8、CRLF 和 LF。DSH 的 Profile JSON 清单要求 UTF-8 无 BOM。

诊断菜单选 **2** 可将两个现有补丁按原始字节分别备份到 `backup/profile-integrity/`。升级脚本也会在应用变更前创建该备份。补丁备份可能含私有配置，请在本地保管。如果存在 `data\.cordis.patch.yml`，工具也会检查它并以 `user-dot` 单独备份和恢复。便携版 Web 启动器会把它作为 `--patch` 传给 DSH，在默认用户级和 Profile 级补丁之后加载。

选 **3** 可从验证通过的备份恢复其中一层，工具会先保存恢复前的原始字节，也支持旧升级目录中的补丁备份。没有可用备份时，可按报告的行列手动修正一份副本，用 UTF-8 保存后作为恢复来源。疑似乱码会提示核对。无效 UTF-8 或解析失败会阻止启动或升级。

```powershell
.\portable-tools\diagnose-config.cmd -Action Check -NonInteractive
.\portable-tools\diagnose-config.cmd -Action List -Scope web -NonInteractive
.\portable-tools\diagnose-config.cmd -Action Restore -Scope web -BackupPath 'D:\备份\cordis.patch.yml' -NonInteractive
```
