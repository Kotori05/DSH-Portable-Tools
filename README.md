<p align="center"><img src="root/assets/project.png" alt="DSH-Portable-Tools" width="160"></p>

# DSH-Portable-Tools

[简体中文](README.zh-CN.md)

Tools for deploying, starting, updating, and packaging a portable DeepSeek Harness installation. The Windows tools run on Windows PowerShell 5.1. The Linux tools support glibc-based x86-64 and ARM64 systems, including WSL2 Ubuntu.

## Choose a release asset

| Asset | Platform | Entry point |
|---|---|---|
| `DSH-Portable-Tools-windows.zip` | Windows | `DeepSeekHarness/portable.cmd` |
| `DSH-Portable-Tools-linux.tar.gz` | Linux and WSL2 Ubuntu | `DeepSeekHarness/portable-tools/linux/portable.sh` |

Each archive extracts to its own `DeepSeekHarness` folder and contains deployment tools. The first online deployment downloads Node.js and DSH for the current platform. [GitHub Releases](../../releases/latest)

## Linux and WSL2 Ubuntu

Run `bash portable-tools/linux/portable.sh` in a terminal for the menu, or supply a subcommand to run it directly. The menu can start Web, update, package, deploy, and diagnose an installation. Online deployment uses Bash, `curl`, GNU `tar`, and standard system utilities. Running and updating an installation uses `flock`. Web startup, diagnostics, manifest import, and archive operations use Python 3. On WSL2, the extracted tools can reside on a Windows drive such as `/mnt/c`. Place the **installation directory** under your Ubuntu `$HOME`. Windows mounts without Linux permissions metadata cannot store DSH credentials with owner-only permissions.

```bash
# From the extracted DeepSeekHarness directory
bash portable-tools/linux/portable.sh deploy "$HOME/DeepSeekHarness" --version 0.2.2-rc.5

# Use the script in the installation directory
portable="$HOME/DeepSeekHarness/portable-tools/linux/portable.sh"
bash "$portable" doctor
bash "$portable" start --port 3080
```

The launcher reports startup progress and prints the Web URL when ready. Press Ctrl+C to stop. On WSL2, startup picks a free port by default. Pass `--port 3081` to select a specific port. With WSL2 localhost forwarding enabled, the URL also works from a Windows browser. The startup deadline is 120 seconds by default and 240 seconds on Windows-mounted WSL drives. Set `DSH_PORTABLE_START_TIMEOUT` to change it or `0` to wait indefinitely. `doctor` checks the runtime, Profile lockfiles, bundles, pnpm paths, and peer dependencies. Deployment reports its current phase and prints the retained diagnostic log path on failure.

| Action | Command |
|---|---|
| Pin the Node.js version at deployment | `bash portable-tools/linux/portable.sh deploy "$HOME/DeepSeekHarness" --version 0.2.2-rc.5 --node 24.22.1` |
| Deploy from a manifest | `bash portable-tools/linux/portable.sh deploy "$HOME/DeepSeekHarness" --manifest release.deploy.json` |
| Reuse a portable Linux Node.js runtime | Add `--node-dir /path/to/wsl-node` to the deploy command. The tools verify the architecture and required version, then copy it into the installation |
| Run the DSH CLI | `bash "$portable" dsh --version` |
| Update DSH and optionally Node.js | Stop DSH, then run `bash "$portable" update 0.2.2-rc.5`, adding `--node 24.22.1` to change Node.js |
| Export a cross-platform manifest | `bash "$portable" manifest > release.deploy.json` |
| Package an offline installation | `bash "$portable" package portable.tar.gz`, adding `--with-plugins` to include Profile plugins |
| Restore an offline installation | `bash portable-tools/linux/portable.sh restore portable.tar.gz "$HOME/dsh-restored"` |

Online deployment accepts a new path or an empty directory. Offline restore creates a new directory. Online deployment selects a Node.js LTS for the current CPU architecture and verifies the official SHA-256 checksum. Use `--node` to pin a specific version. An offline archive contains the Linux runtime and tools for the same CPU architecture. A plugin archive also includes Profile dependencies and their installation metadata. Use a deployment manifest to reinstall dependencies on a different operating system or architecture. Manifests and Linux deployment archives exclude credentials, chat history, and workspace files. Linux downloads use the shell’s `HTTPS_PROXY`, `HTTP_PROXY`, and `NO_PROXY` settings.

To update the Linux tools, stop DSH and merge the new release’s `portable-tools` directory into the installation directory. `start` reports ROOT, DSH_HOME, Node, pnpm, Web Profile configuration, its lockfile, and store paths before launch. Run `doctor` for full installation and peer dependency diagnostics.

## First deployment on Windows

1. Download the Windows ZIP and extract the entire archive. Open the extracted `DeepSeekHarness` folder and double-click `portable.cmd`. It opens the tools menu and creates `DSH Portable Setup.lnk` with the bundled icon at the current location.
2. Choose a deployment source. Put the manifest JSON and optional `.credentials.zip` in the extracted `DeepSeekHarness` folder to select them by number. Type `B` to open the Windows file picker, or enter a path directly. Press Enter to skip the credential ZIP.

   | Option | Deployment source |
   |---|---|
   | 1 | A Clean or Plugins Portable ZIP |
   | 2 | An exact DSH version such as `0.2.2-rc.5`. The tools download Node and DSH |
   | 3 | A deployment manifest JSON. The tools install the versions recorded there |

3. At the destination prompt, press Enter to install in the extracted `DeepSeekHarness` folder. You can also type `B` to pick an empty folder or enter a new path. Deployment preserves existing installations and user data.
4. In the installation folder, open `portable.cmd` and choose **1** to start DSH Web. The shortcut applies its custom icon on first use, and CMD pauses before exit so you can read the result.

## Update the tools on an existing installation

Close DSH and its portable tools menu. Extract the new tools ZIP, then merge its `portable-tools` folder into the existing DSH installation root and replace matching tool files. Reopen the menu with `portable-tools\portable.cmd` once to refresh the existing shortcut. If you move the installation, run `portable.cmd` once from the new location to regenerate it. Choose **2** when you want to update DSH or its Profile plugins.

### Automatic lockfile repair

The Windows launcher checks the Web Profile's `pnpm-lock.yaml` on every start, before scanning plugin updates, and after plugin updates. If it is missing or does not match `package.json`, the tools first use a matching `node_modules\.pnpm\lock.yaml` or an upgrade/repair backup lockfile. If neither is usable, pnpm rebuilds only the lockfile from the currently installed dependency tree, keeping installed versions, and a frozen install synchronizes pnpm's virtual-store snapshot. Lock repair invokes Portable pnpm directly instead of DSH's plugin compatibility gate, so old plugins that have not been replaced yet cannot reject the maintenance operation. A lock-only mismatch is repaired before scanning, after which plugins are updated one by one; bulk recovery with exact compatible versions is reserved for cases that actually need it. Profile files are backed up under `backup\pnpm-lock-repair\` or `backup\pnpm-store-repair\` before repair, and are restored if verification fails. Menu option **5** remains a read-only startup check.

### Plugin updates and minimum release age

If a third-party version lookup fails during plugin scanning, the updater asks before applying updates whether to retry the failed checks. When pnpm's `minimumReleaseAge` policy blocks the newest compatible version of a plugin, the updater finds the closest earlier compatible version that is newer than the installed one and asks whether to update to it: `y` accepts for this plugin only, `a` is Yes to all for later release-age fallbacks in the same run, `r` retries the blocked version, and `n` retains the installed version. Portable pnpm runs in strict release-age mode, so it will not add `minimumReleaseAgeExclude` entries on its own. Non-interactive `-Yes` updates neither prompt nor accept fallbacks. Unapproved dependency build scripts are not executed, but pnpm records them as pending `allowBuilds` decisions instead of aborting the update; approve them later in the DSH Plugins page or with `pnpm approve-builds`.

## Package or move an installation

Open the menu in an installed copy, choose **3**, then choose a package type.

| Option | Output | How to use it on the destination PC |
|---|---|---|
| 1 | Clean ZIP with DSH, Node, and the full deployment and packaging tools | Extract and run the root `portable.cmd`, or import the ZIP with deployment option **1** |
| 2 | Plugins ZIP with the same tools plus installed Profile plugins and portable metadata | Use it the same way as a Clean ZIP. The extracted installation can package itself again |
| 3 | One deployment manifest JSON with DSH, Node, and supported Profile dependency versions | Extract the tools release ZIP and import the JSON with first-run deployment option **3** |
| 4 | Private credentials and settings ZIP with model API endpoints and built-in MCP manager configuration | Select the `.credentials.zip` alongside the manifest or runtime ZIP during deployment |

Private backups now include regular files recursively under `config/`, including `openalex.key`, except for two runtime locks. [Register external MCP tools and skills](root/README-packaging.en.md#local-mcp-extensions) before exporting a manifest and private ZIP. On Linux/WSL, run `runtime/node/bin/node portable-tools/portable-extensions.cjs register-openalex .` at the source root for legacy OpenAlex. Run `bash portable-tools/linux/portable.sh credentials ~/private.zip` to export unencrypted settings. Pass `--credentials ~/private.zip` to `deploy` or `restore`. For local archive restores add `--extensions deployment.json`, or use `portable.sh extensions deployment.json` to repair an installation. Review selected skill text and keep private backups secure.

**Windows workspace diagnostics**. In the affected DSH workspace-write shell, run `& 'C:\path\to\portable-tools\Test-DshWorkspace.ps1' -Projects 'project1','project2' -Probe` from the workspace root. Substitute actual paths. Omit `-Projects` to inspect only the root. Omit `-Probe` for read-only token, SID and integrity checks. The optional probe creates and removes temporary files and directories without changing permissions.

Runtime ZIP packaging uses 7-Zip. The manifest and private settings ZIP can be exported separately without 7-Zip. To generate the private ZIP alongside a runtime ZIP, confirm `y` and `INCLUDE` during packaging. Keep the unencrypted ZIP private. [Packaging and migration guide](root/README-packaging.en.md)

## Network proxy

Online deployment, updates, dependency repair that needs downloads, and the 7-Zip download ask whether to use this computer's proxy settings. Press Enter or type `Y` to use the configured proxies, or type `N` to connect directly. Importing a local ZIP, packaging with an existing 7-Zip copy, and exporting a JSON manifest work offline. Use `-ProxyMode Configured` or `-ProxyMode Direct` to choose a mode on the command line. [Proxy options](root/README-packaging.en.md#network-proxy)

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

## Build the release assets

From the repository root, build the Windows ZIP with Windows PowerShell 5.1. Build the Linux tarball with Python 3 on Linux, WSL2, or Windows.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File launcher/build-release-zip.ps1
```

```bash
python3 launcher/build-release-tar.py
```

The builders write the Windows ZIP and Linux tarball to `dist/`. The GitHub Actions release workflow builds the assets on tagged pushes and attaches them to the matching Release. A manual workflow run builds downloadable workflow artifacts.

To exercise Linux deployment, Web startup, manifest export, and offline package restore, run `bash tests/portable-linux-smoke.sh` on Linux or WSL2 with access to the Node.js and npm download servers.
