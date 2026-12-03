[CmdletBinding()]
param()

$script:EndpointName = 'SurePassID.SiteDeploy'
$script:RunnerComputerName = 'GH-RUNNER-WIN'
# Approved targets and the only account each one accepts.
$script:ApprovedTargets = @{
    'product-sup-01-ovh.surepassid.com' = 'PRODUCT-SUP-01\github-deploy'
}

function Assert-SafeChildName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name) -or $Name -match '[\\/:*?"<>|\x00-\x1f]' -or
        $Name -in @('.', '..') -or $Name -match '[. ]$' -or
        $Name -match '^(?i:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|$)') {
        throw "Invalid file or folder name in the source: '$Name'."
    }
}

function Assert-SafeAncestors {
    param([string]$Path)
    $cursor = [IO.Path]::GetFullPath($Path)
    while ($cursor) {
        $item = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Reparse point rejected.'
        }
        $parent = Split-Path -Parent $cursor
        if ($parent -eq $cursor) {
            break
        }
        $cursor = $parent
    }
}

function Get-SafeSourceItems {
    param([string]$Path)
    foreach ($child in (Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop)) {
        Assert-SafeChildName $child.Name
        if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Reparse point rejected.'
        }
        $child
        if ($child.PSIsContainer) {
            Get-SafeSourceItems $child.FullName
        }
    }
}

function Test-TrueFalse {
    param([string]$Name, [string]$Value)
    if ($Value -cnotin @('true', 'false')) {
        throw "$Name must be exactly 'true' or 'false'."
    }
    return $Value -ceq 'true'
}

function New-SiteConfig {
    if ($env:COMPUTERNAME -ine $script:RunnerComputerName) {
        throw "Site deployment must run on $script:RunnerComputerName, not $env:COMPUTERNAME."
    }
    $computerName = [string]$env:SITE_COMPUTER_NAME
    if (-not $script:ApprovedTargets.ContainsKey($computerName)) {
        throw "computer-name '$computerName' is not an approved site deployment target."
    }
    if ($env:SITE_USERNAME -ine $script:ApprovedTargets[$computerName] -or [string]::IsNullOrWhiteSpace($env:SITE_PASSWORD)) {
        throw "Use the dedicated $($script:ApprovedTargets[$computerName]) account and its password."
    }
    if ($env:SITE_NAME -cnotmatch '^[a-z0-9][a-z0-9-]{0,39}$') {
        throw 'site-name must be lowercase letters, digits and hyphens.'
    }
    if ($env:SITE_RUN_ID -cnotmatch '^[1-9][0-9]*-[1-9][0-9]*$') {
        throw 'run-id must be the numeric run ID, a hyphen, and the numeric attempt.'
    }
    $dryRun = Test-TrueFalse 'dry-run' $env:SITE_DRY_RUN
    $uploadOnly = Test-TrueFalse 'upload-only' $env:SITE_UPLOAD_ONLY
    $restore = [string]$env:SITE_RESTORE
    $source = ''
    if ($restore) {
        if ($restore -cnotin @('list', 'previous') -and
            $restore -cnotmatch ('^' + [regex]::Escape($env:SITE_NAME) + '_\d{4}-\d{2}-\d{2}_\d{6}\.zip$')) {
            throw "restore must be 'list', 'previous', or a backup name such as $($env:SITE_NAME)_2026-12-02_153000.zip."
        }
        if ($uploadOnly -or $dryRun) {
            throw 'restore cannot be combined with dry-run or upload-only.'
        }
        $mode = 'Restore'
    } else {
        if ($dryRun -and $uploadOnly) {
            throw 'dry-run and upload-only cannot both be true.'
        }
        $source = [string]$env:SITE_SOURCE_PATH
        if (-not $source -or $source -notmatch '^[a-zA-Z]:[\\/]' -or
            $source -match '(^|[\\/])\.\.?([\\/]|$)' -or $source -match '[*?"<>|]' -or
            $source.Substring(2).Contains(':')) {
            throw 'source-path must be an absolute local directory path.'
        }
        $source = [IO.Path]::GetFullPath($source).TrimEnd('\', '/')
        if ($source -eq [IO.Path]::GetPathRoot($source).TrimEnd('\', '/') -or
            ($env:GITHUB_WORKSPACE -and $source -eq [IO.Path]::GetFullPath($env:GITHUB_WORKSPACE).TrimEnd('\', '/'))) {
            throw 'source-path cannot be a drive root or the entire workspace.'
        }
        if (-not (Test-Path -LiteralPath $source -PathType Container)) {
            throw "source-path $source does not exist."
        }
        Assert-SafeAncestors $source
        $mode = 'Publish'
        if ($dryRun) {
            $mode = 'DryRun'
        } elseif ($uploadOnly) {
            $mode = 'UploadOnly'
        }
    }
    return [pscustomobject]@{
        ComputerName = $computerName
        SiteName = [string]$env:SITE_NAME
        RunId = [string]$env:SITE_RUN_ID
        Mode = $mode
        Restore = $restore
        Source = $source
    }
}

function Assert-PackageLimits {
    param([long]$PackageBytes, [long]$ExpandedBytes, [long]$EntryCount)
    if ($PackageBytes -le 0 -or $PackageBytes -gt 4GB -or $ExpandedBytes -lt 0 -or $ExpandedBytes -gt 8GB -or
        $EntryCount -le 0 -or $EntryCount -gt 100000) {
        throw 'Package exceeds archive limits (4 GiB ZIP, 8 GiB expanded, 100000 entries).'
    }
}

function Write-SiteArchive {
    param([string]$Source, [IO.Stream]$Stream)
    $items = @(Get-SafeSourceItems $Source)
    $expandedBytes = [long]0
    foreach ($item in $items) {
        if (-not $item.PSIsContainer) {
            $expandedBytes += $item.Length
        }
    }
    Assert-PackageLimits 1 $expandedBytes $items.Count
    $archive = [IO.Compression.ZipArchive]::new($Stream, [IO.Compression.ZipArchiveMode]::Create, $true)
    try {
        foreach ($item in $items) {
            $relative = $item.FullName.Substring($Source.Length + 1).Replace('\', '/')
            if ($item.PSIsContainer) {
                $null = $archive.CreateEntry("$relative/")
            } else {
                $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                    $archive, $item.FullName, $relative, [IO.Compression.CompressionLevel]::Optimal)
            }
        }
    } finally {
        $archive.Dispose()
    }
    $Stream.Position = 0
}

function Get-StreamHash {
    param([IO.Stream]$Stream)
    $Stream.Position = 0
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($algorithm.ComputeHash($Stream)).Replace('-', '')
    } finally {
        $algorithm.Dispose()
        $Stream.Position = 0
    }
}

function Invoke-SiteCommand {
    param($Session, [ValidateSet('New', 'Add', 'Complete', 'Remove', 'List', 'Restore')][string]$Operation,
        [string]$SiteName, [string]$UploadId, [long]$Offset, [string]$Base64, [string]$Sha256,
        [bool]$DryRun, [string]$BackupName)
    switch ($Operation) {
        'New' {
            Invoke-Command -Session $Session -ErrorAction Stop -ScriptBlock { New-SiteUpload -SiteName $using:SiteName }
        }
        'Add' {
            Invoke-Command -Session $Session -ErrorAction Stop -ScriptBlock {
                Add-SiteUploadChunk -UploadId $using:UploadId -Offset $using:Offset -Base64 $using:Base64
            }
        }
        'Complete' {
            if ($DryRun) {
                Invoke-Command -Session $Session -ErrorAction Stop -ScriptBlock {
                    Complete-SiteDeployment -UploadId $using:UploadId -Sha256 $using:Sha256 -DryRun
                }
            } else {
                Invoke-Command -Session $Session -ErrorAction Stop -ScriptBlock {
                    Complete-SiteDeployment -UploadId $using:UploadId -Sha256 $using:Sha256
                }
            }
        }
        'Remove' {
            Invoke-Command -Session $Session -ErrorAction Stop -ScriptBlock { Remove-SiteUpload -UploadId $using:UploadId }
        }
        'List' {
            Invoke-Command -Session $Session -ErrorAction Stop -ScriptBlock { Get-SiteBackup -SiteName $using:SiteName }
        }
        'Restore' {
            if ($BackupName) {
                Invoke-Command -Session $Session -ErrorAction Stop -ScriptBlock {
                    Restore-SiteDeployment -SiteName $using:SiteName -BackupName $using:BackupName
                }
            } else {
                Invoke-Command -Session $Session -ErrorAction Stop -ScriptBlock {
                    Restore-SiteDeployment -SiteName $using:SiteName -Previous
                }
            }
        }
    }
}

function Open-SiteSession {
    param($Config)
    $credential = [Management.Automation.PSCredential]::new($env:SITE_USERNAME,
        (ConvertTo-SecureString $env:SITE_PASSWORD -AsPlainText -Force))
    $session = New-PSSession -ComputerName $Config.ComputerName -Credential $credential `
        -ConfigurationName $script:EndpointName -Authentication Negotiate `
        -SessionOption (New-PSSessionOption -OpenTimeout 30000 -OperationTimeout 900000) -ErrorAction Stop
    if ($session.State -ne 'Opened' -or $session.Availability -ne 'Available') {
        throw 'The restricted endpoint session did not become available.'
    }
    return $session
}

function ConvertTo-StringArray {
    param($Value)
    return , [string[]]@($Value | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
}

function Assert-SiteReceipt {
    param([object[]]$Results, $Config, [string]$Operation)
    if ($Results.Count -ne 1 -or $null -eq $Results[0]) {
        throw 'The endpoint returned an unexpected number of results.'
    }
    $result = $Results[0]
    foreach ($propertyName in @('SiteName', 'Operation', 'ModuleVersion', 'Backup', 'RestoredBackup',
            'Copied', 'Updated', 'Deleted', 'PrunedBackups')) {
        if ($result.PSObject.Properties.Name -notcontains $propertyName) {
            throw "The endpoint receipt is missing $propertyName."
        }
    }
    if ($result.SiteName -cne $Config.SiteName -or $result.Operation -cne $Operation) {
        throw 'The endpoint receipt does not match the requested site or operation.'
    }
    $backupPattern = '^' + [regex]::Escape($Config.SiteName) + '_\d{4}-\d{2}-\d{2}_\d{6}\.zip$'
    if ($Operation -ne 'DryRun' -and [string]$result.Backup -cnotmatch $backupPattern) {
        throw 'The endpoint receipt has no valid backup name.'
    }
    return [pscustomobject]@{
        SiteName = [string]$result.SiteName
        Operation = [string]$result.Operation
        ModuleVersion = [string]$result.ModuleVersion
        Backup = [string]$result.Backup
        RestoredBackup = [string]$result.RestoredBackup
        Copied = ConvertTo-StringArray $result.Copied
        Updated = ConvertTo-StringArray $result.Updated
        Deleted = ConvertTo-StringArray $result.Deleted
        PrunedBackups = ConvertTo-StringArray $result.PrunedBackups
    }
}

function Send-SitePackage {
    param($Config, [IO.Stream]$Stream)
    $sha256 = Get-StreamHash $Stream
    $session = $null
    $uploadId = $null
    $receipt = $null
    $failure = $null
    $cleanupIssues = [Collections.Generic.List[string]]::new()
    $offset = [long]0
    try {
        $session = Open-SiteSession $Config
        $identifiers = @(Invoke-SiteCommand -Session $session -Operation New -SiteName $Config.SiteName)
        if ($identifiers.Count -ne 1 -or $identifiers[0] -isnot [string] -or $identifiers[0] -cnotmatch '^[a-f0-9]{32}$') {
            throw 'The endpoint returned an invalid upload ID.'
        }
        $uploadId = $identifiers[0]
        $buffer = [byte[]]::new(192KB)
        while (($byteCount = $Stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $base64 = [Convert]::ToBase64String($buffer, 0, $byteCount)
            $received = @(Invoke-SiteCommand -Session $session -Operation Add -UploadId $uploadId -Offset $offset -Base64 $base64)
            $offset += $byteCount
            if ($received.Count -ne 1 -or [long]$received[0] -ne $offset) {
                throw 'Upload acknowledgement mismatch; publish was not attempted.'
            }
        }
        if ($offset -ne $Stream.Length) {
            throw 'Incomplete transfer; publish was not attempted.'
        }
        if ($Config.Mode -ne 'UploadOnly') {
            $results = @(Invoke-SiteCommand -Session $session -Operation Complete -UploadId $uploadId -Sha256 $sha256 `
                    -DryRun ($Config.Mode -eq 'DryRun'))
            $receipt = Assert-SiteReceipt $results $Config $Config.Mode
        }
    } catch {
        $failure = $_
    } finally {
        if ($uploadId -and $session -and $session.State -eq 'Opened' -and $session.Availability -eq 'Available') {
            try {
                $null = Invoke-SiteCommand -Session $session -Operation Remove -UploadId $uploadId
            } catch {
                $cleanupIssues.Add("Upload $uploadId could not be removed: $($_.Exception.Message)")
            }
        } elseif ($uploadId) {
            $cleanupIssues.Add("Upload $uploadId was left on the server because the session closed; it expires after 24 hours.")
        }
        if ($session) {
            try {
                Remove-PSSession -Session $session -ErrorAction Stop
            } catch {
                $cleanupIssues.Add("Session cleanup failed: $($_.Exception.Message)")
            }
        }
    }
    if ($failure) {
        throw [InvalidOperationException]::new("$($failure.Exception.Message) $($cleanupIssues -join ' ')".Trim(), $failure.Exception)
    }
    foreach ($issue in $cleanupIssues) {
        Write-Warning $issue
    }
    return [pscustomobject]@{ Receipt = $receipt; Bytes = $offset; Sha256 = $sha256 }
}

function Invoke-SiteRestore {
    param($Config)
    $session = Open-SiteSession $Config
    try {
        if ($Config.Restore -ceq 'list') {
            return , @(Invoke-SiteCommand -Session $session -Operation List -SiteName $Config.SiteName)
        }
        $backupName = ''
        if ($Config.Restore -cne 'previous') {
            $backupName = $Config.Restore
        }
        $results = @(Invoke-SiteCommand -Session $session -Operation Restore -SiteName $Config.SiteName -BackupName $backupName)
        return Assert-SiteReceipt $results $Config 'Restore'
    } finally {
        Remove-PSSession -Session $session -ErrorAction SilentlyContinue
    }
}

function Format-SiteList {
    param([string]$Title, [string[]]$Items)
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("<details><summary>$Title ($($Items.Count))</summary>")
    $lines.Add('')
    if ($Items.Count -eq 0) {
        $lines.Add('_None._')
    }
    foreach ($item in $Items) {
        $lines.Add('- `' + $item.Replace('`', "'") + '`')
    }
    $lines.Add('')
    $lines.Add('</details>')
    return $lines.ToArray()
}

function Write-SiteSummary {
    param($Config, $Receipt, [object[]]$Backups, [long]$Bytes)
    $lines = [Collections.Generic.List[string]]::new()
    $titles = @{ Publish = 'Published'; DryRun = 'Dry run (nothing changed)'; Restore = 'Restored'; UploadOnly = 'Upload test (nothing changed)'; List = 'Backups' }
    $lines.Add("### $($titles[$Config.Mode]): ``$($Config.SiteName)`` on ``$($Config.ComputerName)``")
    $lines.Add('')
    if ($Config.Mode -eq 'List') {
        if ($Backups.Count -eq 0) {
            $lines.Add('No backups yet.')
        } else {
            $lines.Add('| Backup | Created (UTC) | Size | SHA-256 |')
            $lines.Add('| ------ | ------------- | ---- | ------- |')
            foreach ($backup in $Backups) {
                $lines.Add(('| `{0}` | {1} | {2:N1} MB | `{3}` |' -f $backup.Name, $backup.CreatedUtc, ([long]$backup.Bytes / 1MB), $backup.Sha256))
            }
            $lines.Add('')
            $lines.Add('Restore one by running the restore workflow with its name, or with `previous` for the newest.')
        }
    } elseif ($Config.Mode -eq 'UploadOnly') {
        $lines.Add("Uploaded and removed $Bytes bytes. The site was not changed.")
    } else {
        if ($Receipt.RestoredBackup) {
            $lines.Add("Restored from ``$($Receipt.RestoredBackup)``.")
        }
        if ($Receipt.Backup) {
            $lines.Add("The previous content was backed up to ``$($Receipt.Backup)``.")
        }
        if ($Receipt.PrunedBackups.Count -gt 0) {
            $lines.Add("Old backups removed: $(($Receipt.PrunedBackups | ForEach-Object { '`' + $_ + '`' }) -join ', ').")
        }
        # The endpoint calls new files "Copied"; the summary calls them "Added".
        $lines.Add("Added $($Receipt.Copied.Count), updated $($Receipt.Updated.Count), deleted $($Receipt.Deleted.Count). Endpoint module $($Receipt.ModuleVersion).")
        $lines.Add('')
        foreach ($section in @(@('Deleted', $Receipt.Deleted), @('Added', $Receipt.Copied), @('Updated', $Receipt.Updated))) {
            foreach ($line in (Format-SiteList $section[0] $section[1])) {
                $lines.Add($line)
            }
        }
    }
    $text = ($lines -join "`n") + "`n"
    Write-Host $text
    if ($env:GITHUB_STEP_SUMMARY) {
        Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $text -Encoding utf8
    }
}

function Invoke-SiteDeployment {
    $ErrorActionPreference = 'Stop'
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        throw 'The runner needs PowerShell 7.'
    }
    $config = New-SiteConfig
    if ($config.Mode -eq 'Restore') {
        $result = Invoke-SiteRestore $config
        if ($config.Restore -ceq 'list') {
            $config.Mode = 'List'
            Write-SiteSummary $config $null @($result) 0
        } else {
            Write-SiteSummary $config $result @() 0
        }
        return
    }
    $temp = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
    $temp = [IO.Path]::GetFullPath($temp).TrimEnd('\', '/')
    if ($temp -ieq $config.Source -or $temp.StartsWith($config.Source + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The temporary folder must be outside source-path.'
    }
    $archivePath = Join-Path $temp ('site-upload-' + [guid]::NewGuid().ToString('N') + '.zip')
    $stream = [IO.File]::Open($archivePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        Write-SiteArchive $config.Source $stream
        $sent = Send-SitePackage $config $stream
    } finally {
        $stream.Dispose()
        Remove-Item -LiteralPath $archivePath -Force -ErrorAction SilentlyContinue
    }
    Write-SiteSummary $config $sent.Receipt @() $sent.Bytes
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-SiteDeployment
}
