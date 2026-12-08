<p align="center"><img src="root/assets/project.png" alt="DSH-Portable-Tools" width="160"></p>

# DSH-Portable-Tools

[简体中文](README.zh-CN.md)

Windows tools for deploying, starting, updating, and packaging a portable DeepSeek Harness installation. The tools run on Windows PowerShell 5.1.

## First deployment

1. Download **`DSH-Portable-Tools.zip`** from [GitHub Releases](../../releases/latest) and extract the entire archive. Open the extracted `DeepSeekHarness` folder and double-click `DSH Portable Setup.lnk`. You can also run `portable-tools\portable.cmd` directly.
2. Choose a deployment source, then enter the path for the new installation. Choose a new folder under an existing parent. For example, if the tools are in `D:\Downloads\DeepSeekHarness`, you can deploy to `D:\Apps\DeepSeekHarness` if `D:\Apps` already exists.

   | Option | Deployment source |
   |---|---|
   | 1 | A Clean or Plugins Portable ZIP |
   | 2 | An exact DSH version such as `0.2.2-rc.5`. The tools download Node and DSH |
   | 3 | A deployment manifest JSON. The tools install the versions recorded there |

3. In the new installation folder, open `portable.cmd` and choose **1** to start DSH Web. On first use, the setup shortcut applies its custom icon from the extracted folder.

## Update the tools on an existing installation

Close DSH and its portable tools menu. Extract the new tools ZIP, then merge its `portable-tools` folder into the existing DSH installation root and replace matching tool files. You can also copy `DSH Portable Setup.lnk` to the installation root. Reopen the menu with the shortcut or `portable-tools\portable.cmd`. Choose **2** when you want to update DSH or its Profile plugins.

## Package or move an installation

Open the menu in an installed copy, choose **3**, then choose a package type.

| Option | Output | How to use it on the destination PC |
|---|---|---|
| 1 | Clean ZIP with DSH, Node, and the full deployment and packaging tools | Extract and run the root `portable.cmd`, or import the ZIP with deployment option **1** |
| 2 | Plugins ZIP with the same tools plus installed Profile plugins and portable metadata | Use it the same way as a Clean ZIP. The extracted installation can package itself again |
| 3 | One deployment manifest JSON with DSH, Node, and supported Profile dependency versions | Extract the tools release ZIP and import the JSON with first-run deployment option **3** |

Runtime ZIP packaging uses 7-Zip. The menu offers to download a standalone copy if needed. Manifest export writes its JSON directly. To transfer credential configuration, confirm `y` and `INCLUDE` during ZIP packaging and supply the resulting `.credentials.zip` separately during deployment. Keep that unencrypted archive private. [Packaging and migration guide](root/README-packaging.en.md)

## Installed tools menu

| Option | Action |
|---|---|
| 1 | Start DSH Web |
| 2 | Update DSH or Profile plugins |
| 3 | Package a Portable ZIP or export a deployment manifest |
| 4 | Deploy from ZIP, an exact DSH version, or a deployment manifest |
| 5 | Check startup requirements |
| 6 | Diagnose and restore configuration |
| 7 | Repair Web Profile dependencies |

The menu uses Simplified Chinese when Windows uses a Chinese UI language, and English otherwise. Set `DSH_PORTABLE_LANG` to `en` or `zh-CN` before launch to override the default. For garbled text or configuration parsing errors, choose **6** to find the affected file and location or recover user and Web Profile patches from validated backups. [Configuration diagnostics and recovery](root/README-packaging.en.md#configuration-diagnostics-and-recovery)

## Build the tools ZIP

Run `powershell.exe -NoProfile -ExecutionPolicy Bypass -File launcher/build-release-zip.ps1` from the repository root to create `dist/DSH-Portable-Tools.zip`.
