# Packaging DSH Portable

[简体中文](README-packaging.md)

Run `portable.cmd` and choose **3**, or run `package-portable.cmd`. Clean packages contain the runtime and tools. Plugin packages also include installed Profile plugins, sanitized manifests, and compatible portable lockfiles when available. Both variants include the deployed `DSH Portable.exe` launcher.

```powershell
.\package-portable.cmd -Variant Clean -DryRun
.\package-portable.cmd -Variant Plugins -NonInteractive -SevenZipDownload Allow
```

The tools use Windows PowerShell 5.1 and search for an installed or cached 7-Zip. Interactive packaging offers to download the official standalone tool when needed. `-SevenZipPath` can select a local copy. Output defaults to `dist`. A custom `-OutputPath` must include the current DSH version and end in `-clean.zip` or `-plugins.zip` as appropriate. Existing ZIPs are preserved.

## Credential ZIP

To preserve credential configuration, type `y` at the credential prompt, review the file list, and type `INCLUDE`. This creates a separate unencrypted `.credentials.zip`. Supported files, when present, are `.env`, `data/.env`, `data/.credentials.yaml`, `config/openalex.key`, and `config/npmrc`. The ZIP preserves the original relative paths and content. Keep it private. Personal plugin settings, OAuth sessions, and machine-bound logins are outside this bundle.

## Deployment

Open `DSH Portable Setup.exe` or `portable.cmd` and choose **4**. Then choose a Portable ZIP, an exact DSH version to download, or a JSON deployment manifest. With any mode, you can supply a separate credential ZIP. Choose a new directory under an existing parent. After deployment, open `DSH Portable.exe` in the new directory. For manual ZIP deployment, extract both ZIPs to the same new directory.

The online installer uses a checksum-verified Windows Node ZIP from Node.js and exact DSH from the public npm registry. With an exact DSH version alone, it selects a Windows Node LTS release. Use `-NodeVersion` to pin a different stable release. An incompatible Node/DSH combination stops deployment before publishing the destination directory.

Choose **3 → 3** from a deployed installation to export a JSON manifest. It records DSH, Node, direct Profile dependency versions or public GitHub commits, and the bundle selection. The new machine resolves transitive dependencies again. Sessions, user patches, plugin settings and secrets are outside the manifest. A local, private or otherwise unpinnable dependency stops export so you can review the Profile. Only import manifests you trust, since the packages they name can be loaded when DSH starts.

```powershell
.\deploy-portable.ps1 -PackagePath 'D:\packages\portable-plugins.zip' -CredentialPath 'D:\packages\portable-plugins.credentials.zip' -Destination 'D:\DSH Portable' -NonInteractive
```
