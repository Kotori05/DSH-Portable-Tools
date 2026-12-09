<p align="center"><img src="root/assets/project.png" alt="DSH-Portable-Tools" width="160"></p>

# DSH-Portable-Tools

[English](README.md)

Windows 上用于部署、启动、更新和打包 DeepSeek Harness 便携版的工具，支持 Windows PowerShell 5.1。

## 首次部署

1. 从 [GitHub Releases](../../releases/latest) 下载 **`DSH-Portable-Tools.zip`**，将整个 ZIP 解压。打开解压得到的 `DeepSeekHarness` 文件夹，双击 `DSH Portable Setup.lnk`。也可直接运行里面的 `portable-tools\portable.cmd`。
2. 在部署菜单选择来源。把清单 JSON 和可选的 `.credentials.zip` 放在解压后的 `DeepSeekHarness` 根目录，即可按编号选择。也可输入 `B` 打开 Windows 文件选择窗口，或直接输入路径。密钥 ZIP 可按回车跳过。

   | 选项 | 部署来源 |
   |---|---|
   | 1 | 已打包的纯净版或含插件版 ZIP |
   | 2 | 指定 DSH 版本，例如 `0.2.2-rc.5`。脚本在线下载 Node 和 DSH |
   | 3 | 部署清单 JSON。脚本按清单中的版本在线安装 |

3. 到「选择部署目录」时，按回车即可装到解压得到的 `DeepSeekHarness` 文件夹。也可输入 `B` 选择空目录，或手动填写一个新目录。已有运行时或用户数据的安装目录不能用作部署目标。
4. 部署完成后，在安装目录双击 `portable.cmd`，按 **1** 启动 DSH Web。快捷方式首次运行会应用自定义图标，CMD 退出前会暂停，方便查看结果。

## 更新已有安装中的工具

退出 DSH 并关闭便携工具菜单。解压新工具 ZIP，把其中的 `portable-tools` 文件夹合并到现有 DSH 安装根目录，替换同名工具文件。可把 `DSH Portable Setup.lnk` 一并复制到安装根目录。随后从快捷方式或 `portable-tools\portable.cmd` 打开菜单。需要更新 DSH 或插件时，选择 **2**。

## 打包与迁移

从已安装的便携版菜单选 **3**，然后选择包的类型。

| 选项 | 产物 | 迁移用法 |
|---|---|---|
| 1 | 纯净版 ZIP，包含 DSH、Node 和完整部署及打包工具 | 在目标机直接解压并运行根目录的 `portable.cmd`，也可用部署菜单的 **1** 导入 |
| 2 | 含插件版 ZIP，另包含已安装的 Profile 插件和可移植的配置 | 与纯净版 ZIP 的用法相同，解压后的安装也能再次打包 |
| 3 | 单个部署清单 JSON，记录 DSH、Node 和受支持的 Profile 依赖版本 | 在目标机解压工具发行 ZIP，从首次部署菜单选 **3** 导入 JSON |
| 4 | 独立密钥及设置 ZIP，含模型 API 地址和 DSH 自带 MCP 管理器配置 | 按清单或 ZIP 部署时同时选择 `.credentials.zip` |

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

在仓库根目录运行 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File launcher/build-release-zip.ps1`，产物为 `dist/DSH-Portable-Tools.zip`。
