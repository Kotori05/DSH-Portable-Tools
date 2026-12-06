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

Open `DSH Portable Setup.exe` or `portable.cmd` and choose **4**. Select the main ZIP, optionally select the credential ZIP, and choose a new directory under an existing parent. After deployment, open `DSH Portable.exe` in the new directory. For manual deployment, extract both ZIPs to the same new directory.

```powershell
.\deploy-portable.ps1 -PackagePath 'D:\packages\portable-plugins.zip' -CredentialPath 'D:\packages\portable-plugins.credentials.zip' -Destination 'D:\DSH Portable' -NonInteractive
```
