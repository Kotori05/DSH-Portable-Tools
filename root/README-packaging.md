# Portable DSH 打包

运行 `portable.cmd`，选 **3** 打包。也可直接运行 `package-portable.cmd`。控制台会先让你选择纯净版或含插件包版。

依赖 Windows PowerShell 5.1+，不依赖 Python 或全局 Node。自动从 PATH、7-Zip 注册表安装位置、Program Files 和本地工具缓存查找 7-Zip。

未找到 7-Zip 时，会询问是否自动下载，默认 **N**。选 **Y** 后，从 [7-Zip 官方下载页](https://www.7-zip.org/download.html) 获取官方 GitHub Release 的 `7zr.exe` 和 Extra 工具包，用前者解压出支持 ZIP 的 `7za.exe`，缓存到 `tools\7zip-portable\7za.exe`。无需系统安装或管理员权限，下次复用缓存。拒绝或下载失败则退出。仅下载工具时需要网络。

- **Clean / 纯净版**（回车默认）：DSH、Node、pnpm 和启动维护脚本，不含用户插件。
- **Plugins / 含插件包版**：额外包含各已安装 Profile 的插件代码、启用清单和通过检查的恢复锁文件。OpenAlex 安装完整时一并打包。仅有有效 npm 项目清单和锁文件时，包内仍可用 `npm ci` 恢复。

```powershell
# 仅检查文件与大小，不生成文件
.\package-portable.cmd -Variant Clean -DryRun
.\package-portable.cmd -Variant Plugins -DryRun

# 指定输出文件或 7-Zip 路径（cmd 入口同样支持这些参数）
.\package-portable.cmd -Variant Clean -OutputPath "D:\output\DSH-0.2.1-rc.4-clean.zip" -SevenZipPath "D:\Program Files\7-Zip\7z.exe"

# 无交互自动化，明确允许缺少 7-Zip 时下载（Never 则禁止下载）
.\package-portable.cmd -Variant Plugins -NonInteractive -SevenZipDownload Allow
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

`-NonInteractive` 要求明确指定 `-Variant Clean` 或 `-Variant Plugins`。缺少 7-Zip 且未明确允许下载时，会失败退出。`-DryRun` 不写文件，也不会下载工具。

## 包含与排除

使用允许列表，只收录：

- `dsh.cmd`、`start.cmd`、启动辅助脚本、pnpm 修复脚本和 DSH 升级脚本。
- 本打包脚本、本文档、`package.json` 和存在时的 `package-lock.json`。
- `node_modules`：已安装的 DSH、pnpm 和运行依赖。
- `runtime\node`：随包 Node、npm、Corepack 及其依赖和许可证。

两种版本都排除根目录 `config`、工作目录、`cache`、`logs`、`backup`、`scripts`、原始 Node ZIP 和未列入清单的工具，以及 `data` 下的凭据、账户、历史会话、附件、皮肤、存储和个人设置。纯净版不读取 `data` 或 OpenAlex 项目。

含插件包版收录 `data\profiles\<profile>\node_modules` 的已安装代码，并生成 Profile 的依赖清单、`dsh.profile.bundles` 启用列表和通用 hoisted 工作区配置。与依赖清单匹配、通过公开来源和可移植性检查的 pnpm 锁文件会一并生成。若锁文件缺失、与清单不符，或依赖来自本地路径或私有源，打包时会提示该 Profile 缺少锁定恢复文件。旧 `.modules.yaml`、pnpm 工作区状态、原有 Profile 配置、`.plugin-manager` 和构建授权均排除在外。

含插件包版在 `tools\openalex` 下只收录通过检查的 npm 项目清单、锁文件和完整的已安装依赖树。可选的密钥包可另外带上 `config\openalex.key`。插件设置、MCP 连接配置及其他工具由目标环境配置。

运行依赖内部额外过滤 `.env` / `.env.*`、`.credentials` / `.credentials.*`、`credentials` 及其 JSON/YAML/TOML/INI/CONF/TXT 文件、`.npmrc` / `npmrc`、`.netrc`、SSH/AWS/Azure/GPG 配置目录、私钥/证书容器常见扩展名、版本控制目录、`.cache`、日志和临时文件。不按 `credentials.js` 这类库文件名删除依赖。遇到符号链接或 junction 会中止，避免跟随链接带入外部文件；当前支持独立安装的依赖树，不支持直接打包带链接的 pnpm 布局。

这里的“最小可用”指不携带个人数据、工作文件、缓存和重复安装包；保留已安装依赖树和 Node 发行文件，避免盲目裁剪造成动态加载、原生模块或后续升级失败。脚本不扫描所有源文件中的任意自定义密钥；如果曾直接把密钥写进程序或依赖源码，需先移除。

## 单独打包密钥配置

选择纯净版或含插件包版后，密钥提示默认选 **N**。输入 **`y`** 后会列出将要归档的相对路径和输出位置，输入 **`INCLUDE`** 才会生成同名的 `.credentials.zip`。两次确认都在打包前完成。拒绝第二次确认会继续生成主包。非交互和 `-DryRun` 跳过这一选项。

密钥包仅收录以下已存在的文件，保留目录结构和原始内容：

- `data/.credentials.yaml` 和 `data/.env`，供 DSH 读取模型和工具凭据。
- 根目录 `.env`，供从 Portable 根目录启动时读取。
- `config/openalex.key` 和 `config/npmrc`，供 OpenAlex 和 Portable npm 使用。

**密钥 ZIP 未加密。** 控制台只显示文件名，不显示文件内容。请私下保存和传输这份 ZIP，公开分发时只使用主包。OAuth 会话、机器绑定的登录状态、个人插件存储及自定义密钥文件需另行配置。

## 部署与解压使用

在目标机运行 `portable.cmd`，选 **4** 后选择部署方式。**1** 从主 ZIP 解包，**2** 从公网下载并安装指定 DSH 版本，**3** 按 JSON 清单部署。三个模式均支持可选的密钥 ZIP，目标目录必须尚不存在。也可以把主 ZIP 和密钥 ZIP 依次解压到同一个新目录。解压完成后运行新目录中的 `portable.cmd` 选 **1** 启动 Web，或运行 `dsh.cmd --help` 使用 CLI。部署和运行无需预装 Node 或 7-Zip。

首次部署时，从修订包的 `root` 启动选单即可使用在线部署。脚本从 Node.js 下载并校验 Windows ZIP，再从公共 npm 注册表安装指定 DSH 版本。默认选择匹配系统架构的 Windows Node LTS，也可传入 `-NodeVersion` 固定稳定版。

在原设备上选 **3 → 3** 导出 JSON 清单，再在新设备选 **4 → 3** 导入。清单记录 DSH 和 Node 版本、Profile 的直接依赖版本或公开 GitHub 提交及插件启用列表。部署时重新解析间接依赖。清单不携带会话、用户补丁、插件设置或密钥。遇到本地、私有或无法固定版本的依赖时，导出会提示对应的包。请仅使用信任来源的清单。

```powershell
.\package-portable.cmd -Variant Manifest -NonInteractive
.\deploy-portable.ps1 -Version 0.2.2-rc.5 -Destination 'D:\DSH Portable' -NonInteractive
.\deploy-portable.ps1 -ManifestPath '.\DSH-deploy.json' -Destination 'D:\DSH Restored' -NonInteractive
```
