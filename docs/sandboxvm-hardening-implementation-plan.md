# Sandbox VM deployment

Updated: 2026-11-30.

This document describes how API, MFA and SAML2 deploy to `sandbox-app` today.
The original 1,670-line hardening plan (phases, review findings and evidence)
was trimmed; read it in the git history at commit `a4d1609`.

## Status

API, MFA and SAML2 deploy to `dev`, `alpha` and `sandbox` through GitHub Actions.

| App | Repository | Sites |
| --- | --- | --- |
| API | `SurePassIdApiServer` | `api-<env>.surepassid.com` |
| MFA | `SurePassIdLegacyMfaServer` | `mfa-<env>.surepassid.com` |
| SAML2 | `SAML2_IdP` | `saml2-<env>.surepassid.com` |

The callers on `release/2026.4` pin the reusable workflow to
`505eb2a340c7980740c42e104a6523a37a023deb`. That workflow pins the
`deploy-iis-site` action to `035aafcec81af492af217d3d601e78a4f34b7c91`.
`sandbox-app` runs SandboxDeployment module 2.1.0.

## Design decisions

- **Configuration comes from the application repository.** Each repository
  keeps `environment-files/<env>/web.config` (API uses
  `appsettings.mfa-<env>.json`). There are no `SANDBOX_CONFIGURATION_*`
  secret bundles and no keep-list for API, MFA or SAML2.
- **Secrets come from Azure Key Vault at runtime**, not from the repository.
  MFA and SAML2 use `AzureKeyVaultConfigBuilder`:
  - `AzureKeyVault` (`mode="Greedy"`, prefix `kv-`) fills `kv-*` appSettings
    and connection strings.
  - `AzureKeyVaultTokens` (`mode="Expand"`) fills `${kv-Smtp-*}` tokens on
    `<smtp>`.
  - Vaults: `kv-mfa-dev-eus`, `kv-mfa-alpha-eus`, `kv-mfa-sandbox-eus-001`
    (SAML2 shares the MFA vault per environment).
  - API reads `AzureKeyVault:KeyVaultName` (`kv-fido2-<env>-eus`).
- **The MFA license lives outside the site folder**, because a deployment
  replaces the whole site. `MfaServerLicence.FilePath = E:\iis_sites\licenses`
  and `MfaServerLicence.Filename = site.lic`. Dev, alpha and sandbox share one
  license; each MFA pool needs read access to it.
- **No HTTP health checks.** A deployment never probes the application and never
  rolls back because the application is unhealthy. A failed release stays in
  place so the problem can be investigated. Do not reintroduce health gating
  for these environments.

## Deployment flow

1. Push a signed `deploy2<env>-<suffix>` tag (for example with
   `scripts/tag-deploy.ps1 -Environment dev` in the SurePassIdAppSuite
   repository), or run the caller's `deploy-sandboxvm.yaml` manually with
   `DEPLOYMENT_ENVIRONMENT`.
2. The caller calls
   [build-deploy-sandboxvm.yaml](../.github/workflows/build-deploy-sandboxvm.yaml)
   on runner label `[self-hosted, windows-build-vm]` (runner
   `gh-runner-windows`, machine `GH-RUNNER-WIN`). The workflow:
   - mints a read-only GitHub App token and checks out submodules;
   - builds and publishes the app;
   - copies `environment-files/<env>/` into the output;
   - validates the staged configuration (see below);
   - calls the [deploy-iis-site](../.github/actions/deploy-iis-site/action.yaml)
     action.
3. The action connects from `GH-RUNNER-WIN` to `sandbox-app` over WinRM
   (Negotiate) to the JEA endpoint `SurePassID.SandboxDeploy`. It uploads the
   package in 192 KiB chunks (`New-SandboxUpload`, `Add-SandboxUploadChunk`),
   then calls `Complete-SandboxDeployment`.
4. The server stops the site and pool, waits for workers to exit, backs up the
   site to `E:\iis_sites\<env>\<site>_<UTC>.zip`, replaces the content and starts
   the site. The receipt reports `HealthCheckMode = Deferred`.
5. The action removes the upload. The workflow creates the release tag
   `<env>-<assembly version>`. It fails if that tag already points to a
   different commit.

Deployments are serialized per app and environment. Pushing several deploy
tags for one commit queues several runs; cancel the extras.

API runs Postman tests after an `alpha` deployment only; `dev` and `sandbox`
report "Postman tests skipped".

## Configuration validation

The "Validate staged deployment configuration" step rejects:

- a missing `web.config` (MFA, SAML2);
- `configSource`, `appSettings/@file` and `configProtectionProvider`;
- DTDs;
- duplicate MFA appSettings keys (later duplicates silently override earlier
  ones, so resolve the intended value before deploying).

MFA's `.gitignore` ignores `web.config`. Add environment files with
`git add -f`. Never commit plain-text secrets; use `kv-` keys or `${kv-*}`
tokens.

## Credentials

| Name | Kind | Use |
| --- | --- | --- |
| `SUBMODULE_APP_CLIENT_ID` | Organization variable | Client ID of the "SurePassID Submodule Reader" GitHub App |
| `SUBMODULE_APP_PRIVATE_KEY` | Secret | App private key; mints per-job read-only checkout tokens |
| `SANDBOX_VM_HOSTNAME`, `SANDBOX_VM_USERNAME`, `SANDBOX_VM_PASSWORD` | Secrets | WinRM connection to the JEA endpoint |
| `POSTMAN_API_KEY` | Secret | Postman CLI login for API alpha tests |

The checkout token is scoped to the caller and its submodule repositories,
expires within an hour, and is revoked after the job. To replace the App private
key: generate a new key, update the secret, verify a run, then revoke the old
key. Revoke an exposed key immediately.

## Server components

Source is in [server/](../server/):

- `SandboxDeployment/SandboxDeployment.psm1` and `.psd1`: deployment module.
- `SandboxDeployment/RoleCapabilities/SurePassIDSandboxDeployer.psrc`: JEA role.
- `Repair-SandboxDeployment.ps1`: operator recovery.
- `Install-SandboxDeployment.ps1`: installer for the 2.0.0 package (its
  package hash is pinned to 2.0.0).

Installed layout on `sandbox-app`:

- `C:\Program Files\WindowsPowerShell\Modules\SandboxDeployment\<version>\`
  holds the module. 2.0.0 is retained next to 2.1.0.
- `C:\Program Files\WindowsPowerShell\Modules\SandboxDeployment\RoleCapabilities\`
  holds the role. JEA discovers roles only there, not under the version folder.
- The role imports the module by its absolute versioned `.psd1` path. Do not use
  a `RequiredVersion` module specification; constrained initialization cannot
  run `Test-ModuleManifest`.
- Uploads and recovery journals are in `C:\ProgramData\SurePassID-SandboxDeploy`
  (SYSTEM and Administrators only).

To install a new module version: copy the version folder, update the role's
manifest path, back up the old role and module files, and confirm a constrained
endpoint session initializes. Then repin the action and workflow.

The module only deploys the sites in `Get-SandboxSiteMap`
(`<app>-<env>.surepassid.com` at `E:\iis_sites\<env>\<site>`). Each site must
use its own pool with the same name, have no child applications, and have only
allowlisted virtual directories. MFA allows `/.well-known`
(`E:\iis_sites\well-known-common\<env>`) and three `*-ota-provision`
subfolders. API (.NET) pools run with Load User Profile enabled so ASP.NET Core
data protection keys persist across recycles.

## Failures and recovery

- If stopping, backing up, replacing or starting the site fails, the server
  restores the backup automatically and reports the failure.
- If restoring also fails, a recovery journal
  (`<site>.recovery.json` in the staging folder) blocks further deployments to
  that site. Run `server\Repair-SandboxDeployment.ps1 -SiteName <site>
  -UploadId <id> -ExpectedJournalSha256 <hash>` on `sandbox-app`.
- A cancelled run can leave an upload folder in the staging folder. Confirm no
  deployment is running, then remove that folder.
- `<site>.lock` and `<upload id>.upload.lock` files in the staging folder are
  persistent lock anchors; one upload lock is added per upload. They are empty
  and harmless. Delete upload locks only when nothing is deploying.
- Each deployment leaves a backup zip next to the site. Remove old backups
  manually.
- `appcmd list wp` returns exit code 1 with an empty `<appcmd>` element when a
  pool has no workers; the module treats that as an empty list.

## Tests

From the repository root (the action suites run under PowerShell 7 and 5.1;
the server suites target Windows PowerShell 5.1):

```powershell
pwsh -NoProfile -File .github\actions\deploy-iis-site\Deploy-IisSite.Tests.ps1
pwsh -NoProfile -File .github\actions\deploy-iis-site\SandboxPayload.Tests.ps1
powershell -NoProfile -File server\SandboxDeployment.Tests.ps1
powershell -NoProfile -File server\SandboxJeaInitialization.Tests.ps1
powershell -NoProfile -File server\Install-SandboxDeployment.Tests.ps1
powershell -NoProfile -File server\SandboxRoleDiscovery.Tests.ps1
```

The suites use mocks and fixtures; they do not touch IIS or WinRM.

## Open items

- Public DNS for some `*-<env>.surepassid.com` names still points to the old
  Azure `sandboxvm`. `sandbox-app` has `hosts` entries for all of them, so
  requests made on the server (for example MFA → API, SAML2 → MFA) stay local.
  Requests from anywhere else, including the GitHub runner's Postman tests,
  follow public DNS until it is switched.

- Replace the invalid `POSTMAN_API_KEY` (API alpha Postman tests fail at login).
- About 40 old branches of PushServer, IdentityProvider and older MFA/API
  callers reference this workflow `@main`. They fail fast on the missing
  `SUBMODULE_APP_*` inputs. Pin and migrate each app when it moves to
  `sandbox-app`.
- MFA code paths that ignore `MfaServerLicence.FilePath` still read or write
  `bin\site.lic` (license monitor, About → License update, `default2.aspx`).
