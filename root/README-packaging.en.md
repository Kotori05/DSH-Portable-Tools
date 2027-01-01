# Packaging DSH Portable

[简体中文](README-packaging.md)

Run `portable.cmd` and choose **3**, or run `portable-tools\package-portable.cmd` from the installation root. Clean packages contain the runtime and tools. Plugin packages also include installed Profile plugins, sanitized manifests, and compatible portable lockfiles when available. Both ZIP variants include the full deployment and packaging tools, the root `portable.cmd` launcher, icons, and locales. The launcher creates the setup shortcut after extraction. Manifest-only mode exports a single JSON file without any tools or runtime, and does not require 7-Zip.

```powershell
.\portable-tools\package-portable.cmd -Variant Clean -DryRun
.\portable-tools\package-portable.cmd -Variant Plugins -NonInteractive -SevenZipDownload Allow
```

The tools use Windows PowerShell 5.1 and search for an installed or cached 7-Zip. Interactive packaging offers to download the official standalone tool when needed. `-SevenZipPath` can select a local copy. Output defaults to `dist`. A custom `-OutputPath` must include the current DSH version and end in `-clean.zip` or `-plugins.zip` as appropriate. Existing ZIPs are preserved.

Choose **7** to repair Web Profile dependencies using a matching pnpm lockfile. On Windows, startup and updates also automatically repair a missing or mismatched Web Profile lockfile and keep a pre-repair backup. Configure and check external MCP services in DSH Connectors. Existing local MCP files can continue to be used independently.

## Credential ZIP

Type `y` at the credential prompt, review the archive paths, and type `INCLUDE`. This creates a separate unencrypted `.credentials.zip`. To create only this private ZIP, choose **3 → 4** in the installed tools menu. It requires no 7-Zip. Select it alongside the JSON manifest when deploying.

- The ZIP preserves `.env`, `data/.env`, `data/.credentials.yaml` and all regular files under `config/` byte for byte, including nested and hidden files, `config/openalex.key` and `config/npmrc`. Review this list for unrelated private files. Empty directories and the transient `config/.portable.lock` and `config/.portable-web.lock` are omitted. Linked paths, collisions and overwrites are rejected.
- User and Profile patches contribute settings for built-in model providers and the default model. API endpoints, protocols, model catalogs, credential references, and the chosen default reasoning effort are restored to their original Profile.
- MCP settings include `mcp-manager` and `@deepseek-ai/dsh-mcp-client` entries declared in top-level `insert` lists. Selected settings must be plain YAML data. Cordis `!!js` expressions, YAML aliases, nested insertions, and unrelated plugin entries require separate migration. Stdio commands, paths, and executables must work on the destination PC. Deployment restores the legacy OpenAlex launcher in a disabled state when its local server entry or guide is missing. After installing the server, point Portable Node.js directly at the server's `dist/index.js` so the server can load its packaged guide.
- For the MCP Connector marketplace, export redacted JSON from **Installed → Configuration backup**, import it in the destination plugin, and fill in placeholders. Reauthorize OAuth connections on the destination.

Keep this ZIP private. The confirmation shows paths only. Restore only trusted configurations. Review the declared skill text before sharing a deployment manifest.

## Local MCP extensions

Use the new tools on the source machine. From the installed root run `runtime\node\node.exe portable-tools\portable-extensions.cjs register-openalex .` to register an existing legacy installation from its npm lock and guide, then run `runtime\node\node.exe portable-tools\portable-extensions.cjs doctor .`. Other local tools can be declared in `portable-extensions.json` at the installation root.

```json
{"schemaVersion":1,"extensions":[{"id":"example","package":"@example/server","version":"1.2.3","entry":"dist/index.js","platforms":["win32","linux"],"skills":["skills/example/SKILL.md"],"mcpServers":["example"],"credentials":["EXAMPLE_KEY"]}]}
```

Each `tools/<id>` project needs an npm v3 lock, one direct dependency and integrity-pinned public npm tarballs. `entry` is relative to the installed package. Export the deployment JSON and private ZIP separately. The v2 manifest carries lock data and explicitly listed skill text (128 KiB per file, 1 MiB per manifest). Without registered extensions the export stays at v1. Runtime archives omit these tools. Manifest deployment rebuilds them before restoring credentials using `npm ci --ignore-scripts`, requiring network access. For a runtime ZIP add `-ExtensionManifestPath .\deployment.json` to `deploy-portable.ps1`. For an existing install run `node portable-tools/portable-extensions.cjs install . deployment.json` with Portable Node. Conflicting local declarations, locks or skill edits are preserved. Upgrades check extensions without bumping their versions.

For stdio, use `node`, arguments `["portable-tools/portable-extensions.cjs","run-local","example"]`, cwd `${credential:DSH_PORTABLE_ROOT}` and credential templates in the environment. Enable `expandTemplates` for direct clients. Existing legacy OpenAlex launchers are migrated on restore and can still use `config/openalex.key`. Missing local files disable affected restored connections. Enable them manually after repair.

## Deployment

Extract the tools release ZIP and open the root `portable.cmd` to enter the deployment menu and create the setup shortcut. In an installed copy, run the root `portable.cmd` and choose **4**. Select a Portable ZIP, an exact DSH version to download, or a JSON deployment manifest. With any mode, you can supply a separate credential ZIP. Put the manifest and `.credentials.zip` beside the setup shortcut to select them by number, or use `B` to browse at either prompt. Press Enter to skip the credential ZIP. At the destination prompt, press Enter to use the extracted tools folder. Use `B` to select another folder or type a path. Deployment accepts an empty folder or a new folder under an existing parent and protects existing installations. After deployment, open `portable.cmd` in the destination folder. For manual ZIP deployment, extract both ZIPs to the same new directory.

The online installer uses a checksum-verified Windows Node ZIP from Node.js and exact DSH from the public npm registry. With an exact DSH version alone, it selects a Windows Node LTS release. Use `-NodeVersion` to pin a different stable release. An incompatible Node/DSH combination stops deployment before publishing the destination directory.

Choose **3 → 3** from a deployed installation to export a JSON manifest. To export directly from an existing installation with a newly extracted Windows tools release, run `package-portable.ps1 -Root 'D:\DSH' -Variant Manifest -OutputPath 'D:\dsh.deploy.json' -NonInteractive`. It records DSH, Node, direct Profile dependency versions or public GitHub commits, and the bundle selection. The new machine resolves transitive dependencies again. Sessions, user patches, plugin settings and secrets are outside the manifest. A local, private or otherwise unpinnable dependency stops export so you can review the Profile. Only import manifests you trust, since the packages they name can be loaded when DSH starts.

```powershell
.\portable-tools\deploy-portable.ps1 -PackagePath 'D:\packages\portable-plugins.zip' -CredentialPath 'D:\packages\portable-plugins.credentials.zip' -Destination 'D:\DSH Portable' -NonInteractive
```

## Network proxy

After choosing online deployment by version or JSON manifest, the first prompt asks whether to use this computer's proxy settings. Updates, dependency repair that needs downloads, and 7-Zip downloads use the same prompt. Press Enter or `Y` to use configured proxy environment variables and Windows proxy settings, or `N` to connect directly. The choice applies to subsequent downloads in the same operation. If a connection through the proxy fails, you can retry explicitly in Direct mode.

For automation, pass `-ProxyMode Configured` or `-ProxyMode Direct` to skip the prompt. `-NonInteractive`, or `-Yes` for the update script, uses the configured proxies if no mode was specified.

## Configuration diagnostics and recovery

Choose **6** or run `portable-tools\diagnose-config.cmd` from the installation root. Startup and upgrades check the user and Web Profile patch layers with the installed DSH parser. They also check the Web Profile package manifest and pnpm workspace configuration. YAML patches accept UTF-8 with or without a BOM and CRLF or LF. The DSH Profile JSON manifest requires UTF-8 without a BOM.

Option **2** saves a byte-for-byte copy of each existing patch under `backup/profile-integrity/`. The updater records this snapshot before applying changes. Patch backups may contain private configuration and should be kept with the local installation. If `data\.cordis.patch.yml` exists, the tools also validate it and back it up separately under the `user-dot` scope. The Portable Web launcher loads it as a `--patch` overlay after the standard user and Profile patches.

Option **3** restores one layer from a verified backup and saves the previous bytes if a patch already exists. The tool also recognizes older upgrade backups. If you have no valid backup, use the reported location to correct a copy in an editor, save it as UTF-8, then supply that copy to the restore command. Suspected encoding damage is advisory. Invalid UTF-8 or a DSH parse failure blocks startup or upgrade.

```powershell
.\portable-tools\diagnose-config.cmd -Action Check -NonInteractive
.\portable-tools\diagnose-config.cmd -Action List -Scope web -NonInteractive
.\portable-tools\diagnose-config.cmd -Action Restore -Scope web -BackupPath 'D:\backup\cordis.patch.yml' -NonInteractive
```
