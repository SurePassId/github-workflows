[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$manifestPath = Join-Path $PSScriptRoot 'SiteDeployment\SiteDeployment.psd1'
$module = Import-Module $manifestPath -Force -PassThru
$script:passed = 0

try {
    & $module {
        $script:passed = 0
        $script:originals = @{}
        foreach ($name in @('Get-SiteTable', 'Get-SiteStagingRoot', 'Get-SiteTarget', 'Invoke-SiteMirror', 'Get-SiteUtcNow')) {
            $script:originals[$name] = (Get-Item "Function:\$name").ScriptBlock
        }
        function script:Get-SiteTable {
            return [pscustomobject]@{ ComputerName = 'TEST-HOST'; Sites = [ordered]@{ docs = $script:definition } }
        }
        function script:Get-SiteStagingRoot { return $script:staging }
        function script:Get-SiteTarget {
            param([string]$SiteName)
            $definition = Get-SiteDefinition $SiteName
            Assert-SiteTree $definition.Path
            return $definition
        }
        function script:Get-SiteCaller { return $script:caller }
        function script:Get-SiteFreeBytes { param($Path); return $script:freeBytes }
        function script:Open-SitePrivateFile {
            param([string]$Path)
            return [IO.File]::Open($Path, 'CreateNew', 'ReadWrite', 'None')
        }
        function script:Get-SiteUtcNow {
            $script:clock = $script:clock.AddSeconds(1)
            return $script:clock
        }

        function script:Assert-Test {
            param([bool]$Condition, [string]$Message)
            if (-not $Condition) {
                throw "ASSERTION: $Message"
            }
        }
        function script:Assert-Failure {
            param([scriptblock]$Body, [string]$Pattern)
            $failure = $null
            try {
                & $Body | Out-Null
            } catch {
                $failure = $_
            }
            Assert-Test ($null -ne $failure) "Expected failure matching '$Pattern'."
            Assert-Test ($failure.Exception.Message -match $Pattern) "Expected '$Pattern'; got '$($failure.Exception.Message)'."
        }
        function script:Write-TestFile {
            param([string]$Root, [string]$Relative, [string]$Text)
            $path = Join-Path $Root $Relative
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
            [IO.File]::WriteAllText($path, $Text)
        }
        function script:Read-TestFile {
            param([string]$Relative)
            return [IO.File]::ReadAllText((Join-Path $script:site $Relative))
        }
        function script:Test-SiteFile {
            param([string]$Relative)
            return Test-Path -LiteralPath (Join-Path $script:site $Relative)
        }
        function script:New-TestArchive {
            param([hashtable]$Files)
            $stream = [IO.MemoryStream]::new()
            $archive = [IO.Compression.ZipArchive]::new($stream, 'Create', $true)
            try {
                foreach ($name in $Files.Keys) {
                    $entry = $archive.CreateEntry($name)
                    if (-not $name.EndsWith('/')) {
                        $output = $entry.Open()
                        try {
                            $bytes = [Text.Encoding]::UTF8.GetBytes([string]$Files[$name])
                            $output.Write($bytes, 0, $bytes.Length)
                        } finally {
                            $output.Dispose()
                        }
                    }
                }
            } finally {
                $archive.Dispose()
            }
            $stream.Position = 0
            return , $stream
        }
        function script:New-TestUpload {
            param([hashtable]$Files = $script:release)
            $identifier = New-SiteUpload -SiteName 'docs'
            $stream = New-TestArchive $Files
            try {
                $script:packageHash = Get-SiteHash $stream
                $acknowledged = Add-SiteUploadChunk $identifier 0 ([Convert]::ToBase64String($stream.ToArray()))
                Assert-Test ($acknowledged -eq $stream.Length) 'Upload acknowledgement.'
            } finally {
                $stream.Dispose()
            }
            return $identifier
        }
        function script:Get-TestBackupNames {
            return @(Get-ChildItem -LiteralPath $script:backupRoot -File | Where-Object { $_.Name -like 'docs_*' } |
                    Sort-Object Name | ForEach-Object { $_.Name })
        }
        function script:Test-Case {
            param([string]$Name, [scriptblock]$Body)
            $script:fixture = Join-Path ([IO.Path]::GetTempPath()) ('site-deployment-tests-' + [guid]::NewGuid().ToString('N'))
            $script:staging = Join-Path $script:fixture 'staging'
            $script:backupRoot = Join-Path $script:fixture 'iis_sites'
            $script:site = Join-Path $script:backupRoot 'documentation'
            $null = [IO.Directory]::CreateDirectory($script:staging)
            foreach ($file in @(
                    @('index.html', 'old-index'), @('old.html', 'old-page'), @('keep.html', 'same'),
                    @('2019\legacy.html', 'legacy-2019'), @('2023\deep\page.html', 'legacy-2023'),
                    @('status.html', 'legacy-status'), @('guides\2019\page.html', 'nested-year'),
                    @('guides\status.html', 'nested-status'), @('guides\page.html', 'old-guide'))) {
                Write-TestFile $script:site $file[0] $file[1]
            }
            Write-TestFile $script:backupRoot 'downloads\file.txt' 'other-site'
            Write-TestFile $script:backupRoot 'unrelated.zip' 'not-a-backup'
            Write-TestFile $script:backupRoot 'other_2020-01-01_000000.zip' 'other-prefix'
            $script:definition = ConvertTo-SiteDefinition 'docs' @{
                Path = $script:site; Mode = 'StaticMirror'; BackupPrefix = 'docs'
                ProtectedDirectoryPattern = '^20\d{2}$'; ProtectedFiles = @('status.html'); RequiredFiles = @('index.html')
            }
            $script:release = @{
                'index.html' = 'new-index'; 'keep.html' = 'same'; 'new.html' = 'new-page'
                'guides/page.html' = 'new-guide'; 'assets/' = ''; 'assets/site.css' = 'css'
            }
            $script:caller = 'PRODUCT-SUP-01\GITHUB-DEPLOY'
            $script:freeBytes = 100GB
            $script:clock = [datetime]::new(2026, 12, 2, 12, 0, 0, [DateTimeKind]::Utc)
            $script:mirrorFault = ''
            try {
                & $Body
                $script:passed++
                Write-Host "PASS $Name"
            } catch {
                throw "FAIL $Name : $($_.Exception.Message)"
            } finally {
                Set-Item Function:\Invoke-SiteMirror $script:originals['Invoke-SiteMirror']
                Assert-Test ([IO.Path]::GetDirectoryName($script:fixture) -ieq [IO.Path]::GetTempPath().TrimEnd('\')) 'Owned temporary parent.'
                Assert-Test ([IO.Path]::GetFileName($script:fixture) -cmatch '^site-deployment-tests-[a-f0-9]{32}$') 'Owned fixture name.'
                Remove-Item -LiteralPath $script:fixture -Recurse -Force -ErrorAction Stop
            }
        }

        Test-Case 'manifest, role and shipped site table expose exactly the six restricted commands' {
            $moduleInfo = Get-Module SiteDeployment
            Assert-Test ($moduleInfo.ExportedFunctions.Count -eq 6) 'Six exports only.'
            $role = Import-PowerShellDataFile -LiteralPath (Join-Path $moduleInfo.ModuleBase 'RoleCapabilities\SurePassIDSiteDeployer.psrc')
            Assert-Test ($role.ModulesToImport.Count -eq 1 -and $role.ModulesToImport[0] -ceq
                "C:\Program Files\WindowsPowerShell\Modules\SiteDeployment\$($moduleInfo.Version)\SiteDeployment.psd1") 'Role pins the exact versioned manifest.'
            Assert-Test ($script:ModuleVersion -ceq [string]$moduleInfo.Version) 'Receipt version matches the manifest.'
            Assert-Test ($role.VisibleFunctions.Count -eq 6 -and $role.VisibleExternalCommands.Count -eq 0 -and $role.VisibleCmdlets.Count -eq 0) 'No role expansion.'
            foreach ($functionName in $role.VisibleFunctions) {
                Assert-Test ($moduleInfo.ExportedFunctions.ContainsKey($functionName)) "Role function $functionName is exported."
            }
            $table = Read-SiteTable (Join-Path $moduleInfo.ModuleBase 'sites\product-sup-01.psd1')
            $docs = $table.Sites['docs']
            Assert-Test ($table.ComputerName -ceq 'PRODUCT-SUP-01') 'Shipped host.'
            Assert-Test ($docs.Path -ceq 'E:\iis_sites\documentation' -and $docs.BackupRoot -ceq 'E:\iis_sites') 'Shipped docs path and backup location.'
            Assert-Test ((Test-SiteProtectedName $docs '2019') -and (Test-SiteProtectedName $docs 'STATUS.HTML') -and
                -not (Test-SiteProtectedName $docs 'guides') -and -not (Test-SiteProtectedName $docs '201')) 'Shipped protection rule.'
        }
        Test-Case 'site table validation fails closed' {
            $valid = @{ Path = 'E:\iis_sites\documentation'; Mode = 'StaticMirror'; BackupPrefix = 'docs' }
            foreach ($change in @(
                    @{ Key = 'Path'; Value = 'iis_sites\documentation'; Error = 'absolute' },
                    @{ Key = 'Path'; Value = 'E:\iis_sites\..\documentation'; Error = 'absolute' },
                    @{ Key = 'Path'; Value = 'E:\documentation'; Error = 'drive root' },
                    @{ Key = 'Mode'; Value = 'IisApp'; Error = 'unsupported Mode' },
                    @{ Key = 'BackupPrefix'; Value = 'Docs_'; Error = 'BackupPrefix' },
                    @{ Key = 'ProtectedDirectoryPattern'; Value = '20\d{2}'; Error = 'anchored' },
                    @{ Key = 'ProtectedFiles'; Value = @('..\web.config'); Error = 'Invalid file' },
                    @{ Key = 'Surprise'; Value = 'x'; Error = 'unknown setting' })) {
                $entry = $valid.Clone()
                $entry[$change.Key] = $change.Value
                Assert-Failure { ConvertTo-SiteDefinition 'docs' $entry } $change.Error
            }
            Assert-Failure { ConvertTo-SiteDefinition 'Docs' $valid } 'Invalid site name'
            $tablePath = Join-Path $script:fixture 'table.psd1'
            [IO.File]::WriteAllText($tablePath, "@{ ComputerName = 'HOST'; Sites = @{ docs = @{ Path = 'E:\a\docs'; Mode = 'StaticMirror'; BackupPrefix = 'docs' }; other = @{ Path = 'E:\a\other'; Mode = 'StaticMirror'; BackupPrefix = 'docs' } } }")
            Assert-Failure { Read-SiteTable $tablePath } 'reuses'
            Assert-Failure { Read-SiteTable (Join-Path $script:fixture 'missing.psd1') } 'not installed'
        }
        Test-Case 'real staging root refuses any host other than the one in the site table' {
            $script:definition = $script:definition
            Assert-Failure { & $script:originals['Get-SiteStagingRoot'] } 'Windows PowerShell 5.1 on TEST-HOST'
        }
        Test-Case 'dry run reports the plan and changes nothing' {
            $before = @(Get-ChildItem -LiteralPath $script:site -Recurse -Force | ForEach-Object { if ($_.PSIsContainer) { $_.FullName } else { $_.FullName + '|' + $_.LastWriteTimeUtc.Ticks } })
            $identifier = New-TestUpload
            $receipt = Complete-SiteDeployment -UploadId $identifier -Sha256 $script:packageHash -DryRun
            $after = @(Get-ChildItem -LiteralPath $script:site -Recurse -Force | ForEach-Object { if ($_.PSIsContainer) { $_.FullName } else { $_.FullName + '|' + $_.LastWriteTimeUtc.Ticks } })
            Assert-Test (($before -join ';') -ceq ($after -join ';')) 'Site unchanged.'
            Assert-Test (@(Get-TestBackupNames).Count -eq 0) 'No backup on dry run.'
            Assert-Test ($receipt.Operation -ceq 'DryRun' -and $receipt.Backup -ceq '') 'Dry-run receipt.'
            Assert-Test ((@($receipt.Copied) -join ',') -ceq 'assets\site.css,new.html') "Copied list: $($receipt.Copied -join ',')"
            Assert-Test ((@($receipt.Updated) -join ',') -ceq 'guides\page.html,index.html') "Updated list: $($receipt.Updated -join ',')"
            Assert-Test ((@($receipt.Deleted) -join ',') -ceq 'guides\2019\,guides\2019\page.html,guides\status.html,old.html') "Deleted list: $($receipt.Deleted -join ',')"
            Remove-SiteUpload -UploadId $identifier
            Assert-Test (-not (Test-Path -LiteralPath (Join-Path $script:staging $identifier))) 'Upload removed after dry run.'
        }
        Test-Case 'publish mirrors content, never touches top-level legacy items, and backs up the whole folder first' {
            $keepTime = (Get-Item -LiteralPath (Join-Path $script:site 'keep.html')).LastWriteTimeUtc
            $identifier = New-TestUpload
            $receipt = Complete-SiteDeployment -UploadId $identifier -Sha256 $script:packageHash
            Assert-Test ((Read-TestFile 'index.html') -ceq 'new-index' -and (Read-TestFile 'new.html') -ceq 'new-page' -and
                (Read-TestFile 'guides\page.html') -ceq 'new-guide' -and (Read-TestFile 'assets\site.css') -ceq 'css') 'New content published.'
            Assert-Test (-not (Test-SiteFile 'old.html') -and -not (Test-SiteFile 'guides\2019') -and -not (Test-SiteFile 'guides\status.html')) 'Stale and nested look-alike items removed.'
            Assert-Test ((Read-TestFile '2019\legacy.html') -ceq 'legacy-2019' -and (Read-TestFile '2023\deep\page.html') -ceq 'legacy-2023' -and
                (Read-TestFile 'status.html') -ceq 'legacy-status') 'Top-level legacy items untouched.'
            Assert-Test ((Get-Item -LiteralPath (Join-Path $script:site 'keep.html')).LastWriteTimeUtc -eq $keepTime) 'Unchanged file keeps its timestamp.'
            Assert-Test ($receipt.Operation -ceq 'Publish' -and $receipt.Backup -ceq 'docs_2026-12-02_120001.zip') "Backup in receipt: $($receipt.Backup)"
            Assert-Test (@(Get-TestBackupNames).Count -eq 1) 'One backup.'
            $stream = [IO.File]::OpenRead((Join-Path $script:backupRoot $receipt.Backup))
            try {
                $archive = [IO.Compression.ZipArchive]::new($stream, 'Read')
                $entries = @($archive.Entries | ForEach-Object { $_.FullName })
                $archive.Dispose()
            } finally {
                $stream.Dispose()
            }
            Assert-Test ($entries -contains '2019/legacy.html' -and $entries -contains 'status.html' -and $entries -contains 'old.html') 'Backup holds the whole folder, legacy included.'
            Assert-Test (-not (Test-Path -LiteralPath (Get-SiteJournalPath 'docs'))) 'Journal cleared.'
            Assert-Test ((Get-Content -LiteralPath (Join-Path $script:backupRoot 'downloads\file.txt') -Raw).Trim() -ceq 'other-site') 'Other site untouched.'
        }
        Test-Case 'refusals leave the site unchanged' {
            $identifier = New-TestUpload @{ 'new.html' = 'x' }
            Assert-Failure { Complete-SiteDeployment -UploadId $identifier -Sha256 $script:packageHash } 'missing index.html'
            foreach ($files in @(@{ 'index.html' = 'x'; '2020/page.html' = 'x' }, @{ 'index.html' = 'x'; 'Status.html' = 'x' }, @{ 'index.html' = 'x'; '2021' = 'file' })) {
                $identifier = New-TestUpload $files
                Assert-Failure { Complete-SiteDeployment -UploadId $identifier -Sha256 $script:packageHash } 'protected name'
            }
            $identifier = New-TestUpload
            Assert-Failure { Complete-SiteDeployment -UploadId $identifier -Sha256 ('A' * 64) } 'hash mismatch'
            $script:caller = 'PRODUCT-SUP-01\SOMEONE-ELSE'
            Assert-Failure { Complete-SiteDeployment -UploadId $identifier -Sha256 $script:packageHash } 'different authenticated caller'
            $script:caller = 'PRODUCT-SUP-01\GITHUB-DEPLOY'
            Assert-Failure { New-SiteUpload -SiteName 'downloads' } 'not in the site table'
            Assert-Failure { New-SiteUpload -SiteName '..\docs' } 'ValidatePattern|does not match'
            $script:freeBytes = 1
            Assert-Failure { Complete-SiteDeployment -UploadId $identifier -Sha256 $script:packageHash } 'Not enough free space'
            Assert-Test ((Read-TestFile 'index.html') -ceq 'old-index' -and (Test-SiteFile 'old.html')) 'Site unchanged.'
            Assert-Test (@(Get-TestBackupNames).Count -eq 0) 'No backups.'
        }
        Test-Case 'unsafe archives are rejected before extraction' {
            foreach ($files in @(@{ '../escape.html' = 'x' }, @{ 'a/./b.html' = 'x' }, @{ 'CON.html' = 'x' })) {
                $stream = New-TestArchive $files
                try {
                    Assert-Failure { Get-SiteArchiveInfo $stream } 'Unsafe archive path'
                } finally {
                    $stream.Dispose()
                }
            }
        }
        Test-Case 'only the newest three of this site''s backups are kept' {
            foreach ($stamp in @('2026-01-01_000000', '2026-01-02_000000', '2026-01-03_000000')) {
                Write-TestFile $script:backupRoot "docs_$stamp.zip" 'old-backup'
            }
            $identifier = New-TestUpload
            $receipt = Complete-SiteDeployment -UploadId $identifier -Sha256 $script:packageHash
            Assert-Test ((Get-TestBackupNames) -join ',' -ceq 'docs_2026-01-02_000000.zip,docs_2026-01-03_000000.zip,docs_2026-12-02_120001.zip') "Kept: $((Get-TestBackupNames) -join ',')"
            Assert-Test ((@($receipt.PrunedBackups) -join ',') -ceq 'docs_2026-01-01_000000.zip') 'Pruned list in receipt.'
            foreach ($other in @('unrelated.zip', 'other_2020-01-01_000000.zip', 'downloads\file.txt')) {
                Assert-Test (Test-Path -LiteralPath (Join-Path $script:backupRoot $other)) "$other untouched."
            }
        }
        Test-Case 'a failed mirror restores the previous content and keeps the backup' {
            function script:Invoke-SiteMirror {
                param($Definition, $Plan, $Source, $Destination)
                if ($script:mirrorFault -ne 'done') {
                    $script:mirrorFault = 'done'
                    Remove-Item -LiteralPath (Join-Path $Destination 'index.html') -Force
                    [IO.File]::WriteAllText((Join-Path $Destination 'partial.html'), 'partial')
                    throw 'Simulated copy fault.'
                }
                & $script:originals['Invoke-SiteMirror'] $Definition $Plan $Source $Destination
            }
            $identifier = New-TestUpload
            Assert-Failure { Complete-SiteDeployment -UploadId $identifier -Sha256 $script:packageHash } 'previous content was restored'
            Assert-Test ((Read-TestFile 'index.html') -ceq 'old-index' -and -not (Test-SiteFile 'partial.html') -and (Test-SiteFile 'old.html')) 'Previous content restored.'
            Assert-Test ((Read-TestFile 'status.html') -ceq 'legacy-status' -and (Read-TestFile '2019\legacy.html') -ceq 'legacy-2019') 'Legacy untouched.'
            Assert-Test (@(Get-TestBackupNames).Count -eq 1) 'Backup kept.'
            Assert-Test (-not (Test-Path -LiteralPath (Get-SiteJournalPath 'docs'))) 'Site not blocked after a successful automatic restore.'
        }
        Test-Case 'restore previous returns the pre-publish content and never restores legacy items' {
            $identifier = New-TestUpload
            $published = Complete-SiteDeployment -UploadId $identifier -Sha256 $script:packageHash
            Write-TestFile $script:site 'status.html' 'live-status-changed-later'
            Write-TestFile $script:site '2019\legacy.html' 'live-legacy-changed-later'
            $receipt = Restore-SiteDeployment -SiteName 'docs' -Previous
            Assert-Test ($receipt.Operation -ceq 'Restore' -and $receipt.RestoredBackup -ceq $published.Backup) 'Restored the publish backup.'
            Assert-Test ((Read-TestFile 'index.html') -ceq 'old-index' -and (Read-TestFile 'old.html') -ceq 'old-page' -and
                (Read-TestFile 'guides\2019\page.html') -ceq 'nested-year' -and -not (Test-SiteFile 'new.html')) 'Pre-publish content back.'
            Assert-Test ((Read-TestFile 'status.html') -ceq 'live-status-changed-later' -and
                (Read-TestFile '2019\legacy.html') -ceq 'live-legacy-changed-later') 'Live legacy items kept, not restored.'
            Assert-Test ($receipt.Backup -ceq 'docs_2026-12-02_120002.zip' -and @(Get-TestBackupNames).Count -eq 2) 'Restore backed up the current state first.'
            $undo = Restore-SiteDeployment -SiteName 'docs' -BackupName $receipt.Backup
            Assert-Test ((Read-TestFile 'index.html') -ceq 'new-index' -and $undo.RestoredBackup -ceq 'docs_2026-12-02_120002.zip') 'A restore can be undone.'
        }
        Test-Case 'restore refuses unknown, foreign and malformed backup names' {
            Assert-Failure { Restore-SiteDeployment -SiteName 'docs' -Previous } 'no backups'
            Assert-Failure { Restore-SiteDeployment -SiteName 'docs' -BackupName 'docs_2026-01-01_000000.zip' } 'does not exist'
            Assert-Failure { Restore-SiteDeployment -SiteName 'docs' -BackupName 'other_2020-01-01_000000.zip' } 'does not exist'
            Assert-Failure { Restore-SiteDeployment -SiteName 'docs' -BackupName '..\docs_2026-01-01_000000.zip' } 'ValidatePattern|does not match'
            Assert-Test ((Read-TestFile 'index.html') -ceq 'old-index') 'Site unchanged.'
        }
        Test-Case 'an interrupted publish blocks new uploads until restore previous recovers it' {
            $identifier = New-TestUpload
            $published = Complete-SiteDeployment -UploadId $identifier -Sha256 $script:packageHash
            Write-SiteJournal (Get-SiteJournalPath 'docs') ([pscustomobject]@{
                    Version = 1; SiteName = 'docs'; Operation = 'Publish'; UploadId = ''; Phase = 'Replacing'
                    BackupName = $published.Backup; CreatedUtc = [datetime]::UtcNow.ToString('o')
                }) -New
            Assert-Failure { New-SiteUpload -SiteName 'docs' } 'unfinished publish'
            $receipt = Restore-SiteDeployment -SiteName 'docs' -Previous
            Assert-Test ($receipt.RestoredBackup -ceq $published.Backup -and (Read-TestFile 'index.html') -ceq 'old-index') 'Journal backup restored.'
            Assert-Test (-not (Test-Path -LiteralPath (Get-SiteJournalPath 'docs'))) 'Site unblocked.'
        }
        Test-Case 'an interrupted backup is discarded without touching the site' {
            Write-TestFile $script:backupRoot 'docs_2026-12-01_000000.zip' 'complete-older-backup'
            Write-TestFile $script:backupRoot 'docs_2026-12-02_000000.zip' 'partial'
            Write-SiteJournal (Get-SiteJournalPath 'docs') ([pscustomobject]@{
                    Version = 1; SiteName = 'docs'; Operation = 'Publish'; UploadId = ''; Phase = 'Prepared'
                    BackupName = 'docs_2026-12-02_000000.zip'; CreatedUtc = [datetime]::UtcNow.ToString('o')
                }) -New
            Assert-Failure { Restore-SiteDeployment -SiteName 'docs' -BackupName 'docs_2026-12-02_000000.zip' } 'does not exist'
            Assert-Test (-not (Test-Path -LiteralPath (Get-SiteJournalPath 'docs'))) 'Prepared journal cleared.'
            Assert-Test ((Read-TestFile 'index.html') -ceq 'old-index') 'Site unchanged.'
        }
        Test-Case 'backup listing is newest first with hashes' {
            foreach ($stamp in @('2026-01-01_000000', '2026-01-03_000000', '2026-01-02_000000')) {
                Write-TestFile $script:backupRoot "docs_$stamp.zip" $stamp
            }
            $list = @(Get-SiteBackup -SiteName 'docs')
            Assert-Test (($list | ForEach-Object { $_.Name }) -join ',' -ceq 'docs_2026-01-03_000000.zip,docs_2026-01-02_000000.zip,docs_2026-01-01_000000.zip') 'Newest first.'
            Assert-Test ($list[0].CreatedUtc -ceq '2026-01-03 00:00:00Z' -and $list[0].Sha256 -cmatch '^[A-F0-9]{64}$' -and $list[0].Bytes -gt 0) 'Listing details.'
        }
        return $script:passed
    } | ForEach-Object { $script:passed = $_ }
    Write-Host "RESULT: $script:passed isolated SiteDeployment tests passed; IIS, host checks and private ACL creation mocked."
} finally {
    Remove-Module $module -Force
}
