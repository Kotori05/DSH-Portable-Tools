<p align="center"><img src="root/assets/project.png" alt="DSH-Portable-Tools" width="160"></p>

# DSH-Portable-Tools

[English](README.md)

用于启动、更新、打包和部署 DeepSeek Harness 便携版的 Windows 工具。支持 Windows PowerShell 5.1。打包使用 7-Zip，部署使用系统提供的 ZIP 支持。

## 安装和使用

1. 解压工具发行包。首次部署时运行 `root` 中带便携盒图标的 `DSH Portable Setup.exe`，从选单进入部署。
2. 已有便携版时，将 `root` 的内容复制到与 `dsh.cmd` 同级的目录。可通过启动器或 `portable.cmd` 打开选单。
3. 部署完成后，打开新目录中带发光礼盒图标的 `DSH Portable.exe`。

系统界面是中文时，默认使用简体中文。其他语言默认使用英文。启动前可将 `DSH_PORTABLE_LANG` 设为 `zh-CN` 或 `en`，覆盖本次选单语言。pnpm、Git、DSH 等外部程序使用各自的语言设置。

| 选项 | 功能 |
|---|---|
| 1 | 启动 DSH Web |
| 2 | 更新 DSH 或 Profile 插件 |
| 3 | 打包纯净版、含插件版或仅导出部署清单 |
| 4 | 从 ZIP、指定 DSH 版本或部署清单部署 |
| 5 | 检查启动条件 |

新设备可以直接运行工具发行包，选 **4** 后输入精确的 DSH 版本，在线下载 Node 和 DSH 到新目录。要恢复现有 Profile，用选项 **3** 导出 JSON 部署清单，再到新设备用选项 **4** 导入。清单固定 Node、DSH 及支持的 Profile 直接依赖版本。离线迁移可继续用选项 **3** 生成主 ZIP。密钥 ZIP 使用原始相对路径，需依次输入 `y` 和 `INCLUDE` 才会生成。密钥 ZIP 未加密，请单独保管。详细参数见[打包文档](root/README-packaging.md)。

在仓库根目录运行 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File launcher/build.ps1` 可重新构建图标和启动器。
