<p align="center"><img src="root/assets/project.png" alt="DSH-Portable-Tools" width="160"></p>

# DSH-Portable-Tools

[简体中文](README.zh-CN.md)

Windows tools for starting, updating, packaging, and deploying a portable DeepSeek Harness installation. The tools run on Windows PowerShell 5.1. Packaging uses 7-Zip. Deployment uses Windows' built-in ZIP support.

## Install or update the tools

1. Extract the tools release ZIP. Use `DSH Portable Setup.exe` inside `root` to deploy a prepared Portable ZIP to a new directory.
2. For an existing installation, copy the contents of `root` beside its `dsh.cmd`. Use `portable.cmd` or the launcher to open the menu.
3. After deployment, double-click `DSH Portable.exe` in the new directory. The installation launcher and this project use the gift-box icon.

The menu opens in Simplified Chinese on Windows configured with a Chinese UI language and in English otherwise. Set `DSH_PORTABLE_LANG` to `en` or `zh-CN` before launch to override it for that session. External commands such as pnpm, Git and DSH emit their own diagnostics.

## Menu

| Option | Action |
|---|---|
| 1 | Start DSH Web |
| 2 | Update DSH or Profile plugins |
| 3 | Package a Portable ZIP or export a deployment manifest |
| 4 | Deploy from ZIP, a specific DSH version, or a deployment manifest |
| 5 | Check startup requirements |

A new machine can deploy directly from the tools release. Open option 4, choose an exact DSH version, and select a new directory. Online deployment downloads Node from Node.js and DSH from the public npm registry. To reproduce an installed profile, export its JSON manifest with option 3 and select it under option 4 on the new machine. The manifest pins Node, DSH and supported direct Profile dependencies. For offline transfer, use a main ZIP made with option 3. See the [packaging guide](root/README-packaging.en.md) for scope and command-line options.

The optional `.credentials.zip` is unencrypted. Packaging requires `y` and `INCLUDE` confirmations and preserves the original file paths. Keep it private.

## Build the launchers

Run `powershell.exe -NoProfile -ExecutionPolicy Bypass -File launcher/build.ps1` from the repository root. The build uses the Windows .NET Framework compiler and the two PNGs in `root/assets` to produce the two embedded Windows icons and launchers.
