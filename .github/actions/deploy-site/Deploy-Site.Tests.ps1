[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
. (Join-Path $PSScriptRoot 'Deploy-Site.ps1')

$script:passed = 0
$environmentNames = @('COMPUTERNAME', 'SITE_COMPUTER_NAME', 'SITE_USERNAME', 'SITE_PASSWORD', 'SITE_NAME', 'SITE_RUN_ID',
    'SITE_SOURCE_PATH', 'SITE_DRY_RUN', 'SITE_UPLOAD_ONLY', 'SITE_RESTORE', 'RUNNER_TEMP', 'GITHUB_WORKSPACE', 'GITHUB_STEP_SUMMARY')
$savedEnvironment = @{}
foreach ($environmentName in $environmentNames) {
    $savedEnvironment[$environmentName] = [Environment]::GetEnvironmentVariable($environmentName)
}

function Assert-True {
    param([bool]$Value, [string]$Message)
    if (-not $Value) {
        throw "ASSERTION: $Message"
    }
}

function Assert-Throws {
    param([scriptblock]$Body, [string]$Pattern)
    $caught = $null
    try {
        & $Body | Out-Null
    } catch {
        $caught = $_
    }
    Assert-True ($null -ne $caught) "Expected failure matching '$Pattern'."
    Assert-True ($caught.Exception.Message -match $Pattern) "Expected '$Pattern', got '$($caught.Exception.Message)'."
}

function New-PSSession {
    param($ComputerName, $Credential, $ConfigurationName, $Authentication, $SessionOption, $ErrorAction)
    $script:events.Add('session-open')
    Assert-True ($ComputerName -ceq 'product-sup-01-ovh.surepassid.com') 'Approved target.'
    Assert-True ($ConfigurationName -ceq 'SurePassID.SiteDeploy') 'Restricted endpoint.'
    Assert-True ($Authentication -eq 'Negotiate') 'Negotiate authentication.'
    Assert-True ($Credential.UserName -ceq 'PRODUCT-SUP-01\github-deploy') 'Dedicated account.'
    return $script:session
}

function Remove-PSSession {
    param($Session, $ErrorAction)
    $script:events.Add('session-close')
}

function Invoke-SiteCommand {
    param($Session, $Operation, $SiteName, $UploadId, $Offset, $Base64, $Sha256, $DryRun, $BackupName)
    $script:events.Add($Operation)
    switch ($Operation) {
        'New' {
            return $script:uploadId
        }
        'Add' {
            Assert-True ($Offset -eq $script:remote.Length) 'Sequential offset.'
            $bytes = [Convert]::FromBase64String($Base64)
            $script:remote.Write($bytes, 0, $bytes.Length)
            return [long]$script:remote.Length
        }
        'Complete' {
            $script:completeArguments = @{ Sha256 = $Sha256; DryRun = $DryRun }
            if ($script:fault -eq 'complete') {
                throw 'Package is missing index.html; nothing was changed.'
            }
            $operation = if ($DryRun) { 'DryRun' } else { 'Publish' }
            $backup = if ($DryRun) { '' } else { 'docs_2026-12-02_120000.zip' }
            $site = if ($script:fault -eq 'wrong-site') { 'other' } else { 'docs' }
            return New-FakeReceipt $site $operation $backup ''
        }
        'Remove' {
            return
        }
        'List' {
            return @(
                [pscustomobject]@{ Name = 'docs_2026-12-02_120000.zip'; CreatedUtc = '2026-12-02 12:00:00Z'; Bytes = 2MB; Sha256 = 'A' * 64 },
                [pscustomobject]@{ Name = 'docs_2026-12-01_120000.zip'; CreatedUtc = '2026-12-01 12:00:00Z'; Bytes = 2MB; Sha256 = 'B' * 64 })
        }
        'Restore' {
            $script:restoreBackupName = $BackupName
            return New-FakeReceipt 'docs' 'Restore' 'docs_2026-12-02_130000.zip' 'docs_2026-12-02_120000.zip'
        }
    }
}

function New-FakeReceipt {
    param($Site, $Operation, $Backup, $Restored)
    return [pscustomobject]@{
        SiteName = $Site; Operation = $Operation; ModuleVersion = '1.0.0'; UploadId = $script:uploadId
        Backup = $Backup; RestoredBackup = $Restored
        Copied = [Collections.ArrayList]@('new.html'); Updated = [Collections.ArrayList]@('index.html')
        Deleted = $null; PrunedBackups = [Collections.ArrayList]@()
    }
}

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    $script:fixture = Join-Path ([IO.Path]::GetTempPath()) ('site-client-tests-' + [guid]::NewGuid().ToString('N'))
    $source = Join-Path $script:fixture 'workspace\product-docs-html'
    $null = New-Item -ItemType Directory -Path (Join-Path $source 'guides'), (Join-Path $script:fixture 'temp')
    $payload = [byte[]]::new(450000)
    [Random]::new(7).NextBytes($payload)
    [IO.File]::WriteAllBytes((Join-Path $source 'guides\big.bin'), $payload)
    [IO.File]::WriteAllText((Join-Path $source 'index.html'), 'index')
    $env:COMPUTERNAME = 'GH-RUNNER-WIN'
    $env:SITE_COMPUTER_NAME = 'product-sup-01-ovh.surepassid.com'
    $env:SITE_USERNAME = 'PRODUCT-SUP-01\github-deploy'
    $env:SITE_PASSWORD = 'isolated-test-value'
    $env:SITE_NAME = 'docs'
    $env:SITE_RUN_ID = '100-1'
    $env:SITE_SOURCE_PATH = $source
    $env:SITE_DRY_RUN = 'false'
    $env:SITE_UPLOAD_ONLY = 'false'
    $env:SITE_RESTORE = ''
    $env:RUNNER_TEMP = Join-Path $script:fixture 'temp'
    $env:GITHUB_WORKSPACE = Join-Path $script:fixture 'workspace'
    $env:GITHUB_STEP_SUMMARY = Join-Path $script:fixture 'summary.md'
    $script:session = [pscustomobject]@{ State = 'Opened'; Availability = 'Available' }
    $script:events = [Collections.Generic.List[string]]::new()
    $script:remote = [IO.MemoryStream]::new()
    $script:uploadId = '1234567890abcdef1234567890abcdef'
    $script:fault = ''
    $script:completeArguments = $null
    $script:restoreBackupName = $null
    try {
        & $Body
        $script:passed++
        Write-Host "PASS $Name"
    } catch {
        throw "FAIL $Name : $($_.Exception.Message)"
    } finally {
        $script:remote.Dispose()
        Assert-True ([IO.Path]::GetFileName($script:fixture) -cmatch '^site-client-tests-[a-f0-9]{32}$') 'Owned fixture.'
        Remove-Item -LiteralPath $script:fixture -Recurse -Force
    }
}

function Get-Summary {
    return [IO.File]::ReadAllText($env:GITHUB_STEP_SUMMARY)
}

try {
    Test-Case 'input validation fails closed before any connection' {
        foreach ($case in @(
                @{ Variable = 'COMPUTERNAME'; Value = 'DEVELOPMENT-PC'; Error = 'GH-RUNNER-WIN' },
                @{ Variable = 'SITE_COMPUTER_NAME'; Value = 'sandbox-app'; Error = 'not an approved' },
                @{ Variable = 'SITE_USERNAME'; Value = 'PRODUCT-SUP-01\Administrator'; Error = 'dedicated' },
                @{ Variable = 'SITE_PASSWORD'; Value = ' '; Error = 'dedicated' },
                @{ Variable = 'SITE_NAME'; Value = '..\docs'; Error = 'site-name' },
                @{ Variable = 'SITE_RUN_ID'; Value = '../1'; Error = 'run-id' },
                @{ Variable = 'SITE_DRY_RUN'; Value = 'yes'; Error = 'dry-run' },
                @{ Variable = 'SITE_SOURCE_PATH'; Value = 'C:\'; Error = 'drive root' },
                @{ Variable = 'SITE_SOURCE_PATH'; Value = '\\server\share'; Error = 'absolute local' },
                @{ Variable = 'SITE_SOURCE_PATH'; Value = 'C:\work\..\x'; Error = 'absolute local' },
                @{ Variable = 'SITE_RESTORE'; Value = 'docs_latest.zip'; Error = "restore must be" },
                @{ Variable = 'SITE_RESTORE'; Value = 'other_2026-12-02_120000.zip'; Error = "restore must be" })) {
            $saved = [Environment]::GetEnvironmentVariable($case.Variable)
            [Environment]::SetEnvironmentVariable($case.Variable, $case.Value)
            Assert-Throws { New-SiteConfig } $case.Error
            [Environment]::SetEnvironmentVariable($case.Variable, $saved)
        }
        $env:SITE_SOURCE_PATH = $env:GITHUB_WORKSPACE
        Assert-Throws { New-SiteConfig } 'entire workspace'
        $env:SITE_SOURCE_PATH = Join-Path $script:fixture 'workspace\product-docs-html'
        $env:SITE_DRY_RUN = 'true'
        $env:SITE_UPLOAD_ONLY = 'true'
        Assert-Throws { New-SiteConfig } 'cannot both'
        $env:SITE_UPLOAD_ONLY = 'false'
        $env:SITE_RESTORE = 'previous'
        Assert-Throws { New-SiteConfig } 'cannot be combined'
        Assert-True ($script:events.Count -eq 0) 'No connection attempted.'
    }
    Test-Case 'publish uploads the exact package, completes, removes the upload and writes the summary' {
        Invoke-SiteDeployment
        Assert-True (($script:events -join ',') -cmatch '^session-open,New,(Add,){3}Complete,Remove,session-close$') "Event order: $($script:events -join ',')"
        Assert-True ($script:completeArguments.DryRun -eq $false) 'Live publish.'
        $script:remote.Position = 0
        Assert-True ((Get-StreamHash $script:remote) -ceq $script:completeArguments.Sha256) 'Server receives the hashed package.'
        $archive = [IO.Compression.ZipArchive]::new($script:remote, 'Read', $true)
        $entries = @($archive.Entries | ForEach-Object { $_.FullName })
        $archive.Dispose()
        Assert-True (($entries | Sort-Object) -join ',' -ceq 'guides/,guides/big.bin,index.html') "Package entries: $($entries -join ',')"
        $summary = Get-Summary
        Assert-True ($summary -match 'Published' -and $summary -match 'docs_2026-12-02_120000\.zip' -and
            $summary -match 'Added 1, updated 1, deleted 0' -and $summary -match '<summary>Added \(1\)</summary>') "Summary: $summary"
        Assert-True (@(Get-ChildItem -LiteralPath $env:RUNNER_TEMP).Count -eq 0) 'Local ZIP removed.'
    }
    Test-Case 'dry run asks the endpoint for a plan only' {
        $env:SITE_DRY_RUN = 'true'
        Invoke-SiteDeployment
        Assert-True ($script:completeArguments.DryRun -eq $true) 'DryRun passed to the endpoint.'
        Assert-True ((Get-Summary) -match 'Dry run \(nothing changed\)') 'Dry-run summary.'
    }
    Test-Case 'upload-only never completes' {
        $env:SITE_UPLOAD_ONLY = 'true'
        Invoke-SiteDeployment
        Assert-True ('Complete' -notin $script:events -and 'Remove' -in $script:events) 'Upload removed without completion.'
        Assert-True ((Get-Summary) -match 'not changed') 'Upload-only summary.'
    }
    Test-Case 'a failed publish still removes the upload and closes the session' {
        $script:fault = 'complete'
        Assert-Throws { Invoke-SiteDeployment } 'missing index\.html'
        Assert-True ($script:events[-2] -ceq 'Remove' -and $script:events[-1] -ceq 'session-close') "Cleanup: $($script:events -join ',')"
    }
    Test-Case 'a receipt for another site is rejected' {
        $script:fault = 'wrong-site'
        Assert-Throws { Invoke-SiteDeployment } 'does not match'
    }
    Test-Case 'restore previous, a named backup, and list use the restore commands without uploading' {
        $env:SITE_RESTORE = 'previous'
        Invoke-SiteDeployment
        Assert-True ($script:restoreBackupName -ceq '' -and 'New' -notin $script:events) 'Previous restore without upload.'
        Assert-True ((Get-Summary) -match 'Restored from `docs_2026-12-02_120000\.zip`') 'Restore summary.'
        $env:SITE_RESTORE = 'docs_2026-12-01_120000.zip'
        Invoke-SiteDeployment
        Assert-True ($script:restoreBackupName -ceq 'docs_2026-12-01_120000.zip') 'Named restore.'
        $env:SITE_RESTORE = 'list'
        Invoke-SiteDeployment
        Assert-True ((Get-Summary) -match '\| `docs_2026-12-01_120000\.zip` \| 2026-12-01 12:00:00Z \| 2\.0 MB') 'Backup table.'
    }
    Write-Host "RESULT: $script:passed isolated deploy-site client tests passed; WinRM and the endpoint mocked."
} finally {
    foreach ($environmentName in $environmentNames) {
        [Environment]::SetEnvironmentVariable($environmentName, $savedEnvironment[$environmentName])
    }
}
