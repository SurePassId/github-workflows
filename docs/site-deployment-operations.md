# SiteDeployment operations guide

`SiteDeployment` publishes static sites to IIS through a restricted WinRM (JEA) endpoint. Its
first site is `docs` (`https://docs.surepassid.com/`) on `PRODUCT-SUP-01`, published by
`SurePassID-Marketing/Product-Documentation`. This guide covers running it on the server. For
publishing and restoring from GitHub, see that repository's `README-TASKS.md`.

## Contents

- [How it fits together](#how-it-fits-together)
- [Install](#install)
- [Upgrade the module](#upgrade-the-module)
- [Change the site table](#change-the-site-table)
- [Add a site](#add-a-site)
- [Backups](#backups)
- [Restore on the server](#restore-on-the-server)
- [Change the github-deploy password](#change-the-github-deploy-password)
- [Troubleshooting](#troubleshooting)

## How it fits together

| Part | Where | What it does |
| ---- | ----- | ------------ |
| `deploy-site` action | [.github/actions/deploy-site/](../.github/actions/deploy-site/) | Runs on `GH-RUNNER-WIN`. Zips the generated site, uploads it in chunks, and calls the endpoint. Writes the receipt (added, updated, deleted, backup) to the run summary. |
| Endpoint `SurePassID.SiteDeploy` | `PRODUCT-SUP-01` | JEA `RestrictedRemoteServer` endpoint mapped only to `PRODUCT-SUP-01\github-deploy`, run as a virtual account. Exposes six commands: `New-SiteUpload`, `Add-SiteUploadChunk`, `Complete-SiteDeployment`, `Remove-SiteUpload`, `Get-SiteBackup` and `Restore-SiteDeployment`. |
| Module | [server/SiteDeployment/](../server/SiteDeployment/) | Installed to `C:\Program Files\WindowsPowerShell\Modules\SiteDeployment\<version>\`. Role capability in the module-root `RoleCapabilities\` folder. |
| Site table | [server/SiteDeployment/sites/](../server/SiteDeployment/sites/) | One file per server. Installed as `SiteTable.psd1` beside the module. The only place that names sites, folders and protected items; the client cannot override it. |
| Installer | [server/Install-SiteDeployment.ps1](../server/Install-SiteDeployment.ps1) | Readiness checks, install, `-Upgrade` and `-UpdateSiteTable`. |

A publish (`StaticMirror` mode) checks the upload's SHA-256 and archive limits (4 GiB ZIP,
8 GiB expanded, 100,000 entries), expands it to private staging, rejects unsafe paths,
reparse points, a missing required file and any protected name, then compares it with the
live folder by content hash. With `-DryRun` it stops there and reports. Otherwise it writes a
ZIP backup of the whole site folder, mirrors the changes (unchanged files keep their
timestamps), and prunes old backups. IIS is not stopped. Protected top-level items, such as
the `docs` site's `20##` folders and `status.html`, are never created, changed, deleted or
restored.

> Module code runs inside the restricted session. It must not call commands the session
> replaces with limited proxies (`Select-Object`, `Measure-Object`, `Get-Command`, ...) or
> Windows PowerShell 5.1 script-function cmdlets such as `Import-PowerShellDataFile`.
> [SiteJeaInitialization.Tests.ps1](../server/SiteJeaInitialization.Tests.ps1) enforces both.

## Install

On the server, in an **elevated, 64-bit Windows PowerShell 5.1** window (`powershell.exe`, not
`pwsh`):

1. Create the local account `github-deploy` with a unique password. Do not add it to
   Administrators or Remote Management Users; the endpoint grants its access. Add it to
   **Deny log on locally** and **Deny log on through Remote Desktop Services**
   (`secpol.msc` > Local Policies > User Rights Assignment).
2. Download the files below from one commit of this repository and check each SHA-256
   against the git blob (`git cat-file blob <commit>:<path>`); do not hash a Windows working
   tree, whose line endings differ:
   - `server/Install-SiteDeployment.ps1`
   - `server/SiteDeployment/SiteDeployment.psd1`
   - `server/SiteDeployment/SiteDeployment.psm1`
   - `server/SiteDeployment/RoleCapabilities/SurePassIDSiteDeployer.psrc`
   - `server/SiteDeployment/sites/<server>.psd1`
3. Run the installer with the runner's address so it adds a firewall rule limited to it.
   `-SiteTablePath` defaults to `sites\product-sup-01.psd1` in the package; pass it for any
   other server:

   ```powershell
   & .\server\Install-SiteDeployment.ps1 -AllowFromAddress 10.10.40.10
   ```

   It changes nothing until every readiness check passes: elevation, edition, computer name,
   WinRM listener, the account and its rights, each site folder used by exactly one IIS site
   with no child applications, and enough free space for a backup.
4. Restart WinRM to activate the endpoint: `Restart-Service WinRM`. Other remote sessions on
   the server disconnect.
5. If nothing but the runner uses WinRM on the server, disable Windows' built-in rules so only the
   installer's rule admits connections:
   `Disable-NetFirewallRule -Name WINRM-HTTP-In-TCP, WINRM-HTTP-In-TCP-PUBLIC`. On a server whose
   network profile is Public, the second rule otherwise admits the whole local subnet.
   `Enable-PSRemoting` and `winrm quickconfig` turn them back on. Done on `PRODUCT-SUP-01`
   on 2026-12-03.

The runner also needs: WinRM TCP 5985 to the server through the network firewall, the
server's name in its WinRM `TrustedHosts`, and, on the Proxmox host `ns107549`, the
`runner-winrm-ct-zone` raw conntrack rules for `10.10.40.10 <-> 10.10.20.10:5985`. Without those
rules WinRM fails intermittently even though TCP connects (see the Azure-VM-Migration
networking incident notes).

## Upgrade the module

After a change to the module is merged, raise `ModuleVersion` in `SiteDeployment.psd1`,
`$script:ModuleVersion` in `SiteDeployment.psm1` and the path in `SurePassIDSiteDeployer.psrc`
together. Then download the merged files as in [Install](#install) and run:

```powershell
& .\server\Install-SiteDeployment.ps1 -Upgrade -Confirm:$false
```

The new version is installed beside the old one, the installed site table is carried over,
and the role is switched only after the new version loads in a restricted session. No WinRM
restart is needed; new sessions use the new version. Delete the old version folder later. The
next publish's receipt shows the endpoint module version.

## Change the site table

Edit `server/SiteDeployment/sites/<server>.psd1` through a pull request. After it is merged,
download the same five files as in [Install](#install) from the merge commit (the installer
checks the whole package) and run:

```powershell
& .\server\Install-SiteDeployment.ps1 -UpdateSiteTable -Confirm:$false
```

Only the installed `SiteTable.psd1` is replaced; the old one is saved beside it. Settings per
site:

| Setting | Meaning |
| ------- | ------- |
| `Path` | The live folder. Exactly one IIS site must use it as its physical path. |
| `Mode` | `StaticMirror`, the only mode. |
| `BackupPrefix` | Backup file names start with it. |
| `ProtectedDirectoryPattern` | Regex for top-level folder names that are never touched. |
| `ProtectedFiles` | Top-level file names that are never touched. |
| `RequiredFiles` | Files every package must contain, such as `index.html`. |

To keep a root item that a dry run lists as deleted (for example a site-verification file),
add it to `ProtectedFiles` and update the table before publishing.

## Add a site

1. Add an entry to the server's site table and apply it with `-UpdateSiteTable`.
2. For a new server, add a site table file for it, install as above, and add the server's
   WinRM name and endpoint account to the allowlist in
   [Deploy-Site.ps1](../.github/actions/deploy-site/Deploy-Site.ps1), which refuses any other
   host.
3. In the publishing repository, call `deploy-site` pinned to a full commit SHA on `main` with
   the new `site-name`, from a job on `GH-RUNNER-WIN` in a protected environment.

## Backups

- Location: the parent folder of the site's `Path`, for example
  `E:\iis_sites\docs_2026-12-03_010649.zip` (UTC time).
- Taken before every publish and every restore; the newest three per site are kept, and
  older ones are pruned after each successful operation.
- Each backup holds the whole site folder, protected items included (about 210 MB for
  `docs`), so a restore puts back exactly what was there.
- Listing from GitHub: the restore workflow with `list` shows name, time, size and SHA-256.

Upload staging and the recovery journal live in `C:\ProgramData\SurePassID-SiteDeploy`
(SYSTEM and Administrators only). Upload IDs expire after 24 hours.

## Restore on the server

Use the repository's restore workflow when GitHub is available. Without it, as an
administrator on the server in elevated Windows PowerShell 5.1:

```powershell
Import-Module 'C:\Program Files\WindowsPowerShell\Modules\SiteDeployment\<version>\SiteDeployment.psd1'
Get-SiteBackup -SiteName docs | Format-Table Name, CreatedUtc, Bytes
Restore-SiteDeployment -SiteName docs -Previous
Restore-SiteDeployment -SiteName docs -BackupName docs_2026-12-03_010649.zip
```

A restore backs up the current state first and leaves protected items alone. If a publish
was interrupted (for example by a reboot), the site is blocked until
`Restore-SiteDeployment -SiteName docs -Previous` completes; the recovery journal records which
backup to use.

## Change the github-deploy password

1. On the server: `Set-LocalUser -Name github-deploy -Password (Read-Host -AsSecureString)`.
2. Update the secret in each publishing repository, for example:

   ```powershell
   gh secret set SITE_DEPLOY_PASSWORD --env docs-production --repo SurePassID-Marketing/Product-Documentation
   ```

3. Run the publish workflow with `upload-only` to confirm the new password.

`SANDBOX-APP` has its own `github-deploy` account and password; they are unrelated.

## Troubleshooting

| Symptom | Cause and fix |
| ------- | ------------- |
| `The term '<command>' is not recognized` or `A parameter cannot be found that matches parameter name '<name>'` from the endpoint | Module code called a command the restricted session lacks or proxies. Fix the module, raise its version, and upgrade. |
| WinRM by name fails some of the time while TCP 5985 connects | Proxmox conntrack collision; check the `runner-winrm-ct-zone` rules on `ns107549`. |
| `Access is denied` connecting to the endpoint | Wrong password, or the account is not the one mapped in the endpoint. Check `Get-PSSessionConfiguration -Name SurePassID.SiteDeploy`. |
| The receipt says the site is blocked | An earlier operation was interrupted. Restore with `previous`. |
| A publish failed partway through copying | The endpoint restored the previous content from the backup it had just taken; the error says so. |
