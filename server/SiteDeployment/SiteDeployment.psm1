Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

$script:ModuleVersion = '1.0.2'
$script:BackupKeepCount = 3
$script:SiteModes = @('StaticMirror')
$script:SiteNamePattern = '^[a-z0-9][a-z0-9-]{0,39}$'

#region Site table

function Get-SiteTablePath {
    return Join-Path $PSScriptRoot 'SiteTable.psd1'
}

function Assert-SiteChildName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name) -or $Name -match '[\\/:*?"<>|\x00-\x1f]' -or
        $Name -in @('.', '..') -or $Name -match '[. ]$' -or
        $Name -match '^(?i:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|$)') {
        throw "Invalid file or folder name in the site table: '$Name'."
    }
}

function ConvertTo-SiteDefinition {
    param([string]$Name, $Entry)
    if ($Name -cnotmatch $script:SiteNamePattern) {
        throw "Invalid site name in the site table: '$Name'."
    }
    if ($Entry -isnot [hashtable]) {
        throw "Site '$Name' must be a hashtable."
    }
    foreach ($key in $Entry.Keys) {
        if ($key -notin @('Path', 'Mode', 'BackupPrefix', 'ProtectedDirectoryPattern', 'ProtectedFiles', 'RequiredFiles')) {
            throw "Site '$Name' has an unknown setting '$key'."
        }
    }
    $path = [string]$Entry['Path']
    if ($path -notmatch '^[A-Za-z]:\\[^*?"<>|:]+$' -or $path -match '(^|\\)\.\.?(\\|$)' -or
        [IO.Path]::GetFullPath($path).TrimEnd('\') -cne $path) {
        throw "Site '$Name' needs an absolute, normalized local Path without a trailing backslash."
    }
    $backupRoot = [IO.Path]::GetDirectoryName($path)
    if ([string]::IsNullOrEmpty($backupRoot) -or $backupRoot.TrimEnd('\') -eq [IO.Path]::GetPathRoot($path).TrimEnd('\')) {
        throw "Site '$Name' must not be a drive root or a direct child of one."
    }
    $mode = [string]$Entry['Mode']
    if ($mode -cnotin $script:SiteModes) {
        throw "Site '$Name' has an unsupported Mode '$mode'."
    }
    $prefix = [string]$Entry['BackupPrefix']
    if ($prefix -cnotmatch $script:SiteNamePattern) {
        throw "Site '$Name' needs a BackupPrefix of lowercase letters, digits and hyphens."
    }
    $pattern = ''
    if ($Entry.ContainsKey('ProtectedDirectoryPattern') -and $Entry['ProtectedDirectoryPattern']) {
        $pattern = [string]$Entry['ProtectedDirectoryPattern']
        try {
            $null = [regex]::new($pattern)
        } catch {
            throw "Site '$Name' has an invalid ProtectedDirectoryPattern."
        }
        if (-not $pattern.StartsWith('^') -or -not $pattern.EndsWith('$')) {
            throw "Site '$Name' ProtectedDirectoryPattern must be anchored with ^ and `$."
        }
    }
    $protectedFiles = @()
    if ($Entry.ContainsKey('ProtectedFiles')) {
        $protectedFiles = @($Entry['ProtectedFiles'] | ForEach-Object { [string]$_ })
    }
    $requiredFiles = @()
    if ($Entry.ContainsKey('RequiredFiles')) {
        $requiredFiles = @($Entry['RequiredFiles'] | ForEach-Object { [string]$_ })
    }
    foreach ($childName in @($protectedFiles + $requiredFiles)) {
        Assert-SiteChildName $childName
    }
    return [pscustomobject]@{
        Name = $Name
        Path = $path
        Mode = $mode
        BackupPrefix = $prefix
        BackupRoot = $backupRoot
        ProtectedDirectoryPattern = $pattern
        ProtectedFiles = $protectedFiles
        RequiredFiles = $requiredFiles
    }
}

function Read-SiteDataFile {
    # Import-PowerShellDataFile is a script function in Windows PowerShell 5.1, which a restricted
    # JEA session does not load, so parse the data file the same way it does.
    param([string]$Path)
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        throw "The site table is not valid: $($parseErrors[0].Message)"
    }
    $statements = @($ast.EndBlock.Statements)
    $data = $ast.Find({ param($node) $node -is [Management.Automation.Language.HashtableAst] }, $false)
    if ($statements.Count -ne 1 -or $null -eq $data) {
        throw 'The site table must contain exactly one hashtable.'
    }
    return $data.SafeGetValue()
}

function Read-SiteTable {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw 'The site table is not installed. Run Install-SiteDeployment.ps1.'
    }
    $data = Read-SiteDataFile $Path
    if ([string]$data['ComputerName'] -notmatch '^[A-Za-z0-9-]{1,15}$') {
        throw 'The site table needs a ComputerName.'
    }
    if ($data['Sites'] -isnot [hashtable] -or $data['Sites'].Count -eq 0) {
        throw 'The site table needs at least one site.'
    }
    $sites = [ordered]@{}
    $paths = @{}
    $prefixes = @{}
    foreach ($siteName in @($data['Sites'].Keys | Sort-Object)) {
        $definition = ConvertTo-SiteDefinition $siteName $data['Sites'][$siteName]
        if ($paths.ContainsKey($definition.Path.ToUpperInvariant()) -or $prefixes.ContainsKey($definition.BackupPrefix)) {
            throw "Site '$siteName' reuses another site's Path or BackupPrefix."
        }
        $paths[$definition.Path.ToUpperInvariant()] = $true
        $prefixes[$definition.BackupPrefix] = $true
        $sites[$siteName] = $definition
    }
    return [pscustomobject]@{ ComputerName = [string]$data['ComputerName']; Sites = $sites }
}

function Get-SiteTable {
    return Read-SiteTable (Get-SiteTablePath)
}

function Get-SiteDefinition {
    param([string]$SiteName)
    if ($SiteName -cnotmatch $script:SiteNamePattern) {
        throw 'Invalid site name.'
    }
    $table = Get-SiteTable
    if (-not $table.Sites.Contains($SiteName)) {
        throw "Site '$SiteName' is not in the site table."
    }
    return $table.Sites[$SiteName]
}

#endregion

#region Host, staging and locks

function Assert-SiteTree {
    param([string]$Path, [switch]$AncestorsOnly)
    $cursor = [IO.Path]::GetFullPath($Path)
    while ($cursor) {
        $attributes = [IO.File]::GetAttributes($cursor)
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Reparse points are forbidden.'
        }
        $cursor = [IO.Path]::GetDirectoryName($cursor)
    }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer -and -not $AncestorsOnly) {
        foreach ($child in (Get-ChildItem -LiteralPath $Path -Recurse -Force)) {
            if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Reparse points are forbidden.'
            }
        }
    }
}

function Get-SiteStagingRoot {
    $table = Get-SiteTable
    if ($env:COMPUTERNAME -ine $table.ComputerName -or $PSVersionTable.PSEdition -ne 'Desktop') {
        throw "Site deployment requires Windows PowerShell 5.1 on $($table.ComputerName)."
    }
    $root = Join-Path $env:ProgramData 'SurePassID-SiteDeploy'
    Assert-SiteTree $root -AncestorsOnly
    $acl = Get-Acl -LiteralPath $root
    if (-not $acl.AreAccessRulesProtected) {
        throw 'The staging root must have a protected SYSTEM/Administrators-only ACL.'
    }
    foreach ($rule in $acl.Access) {
        if ($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
            $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -notin @('S-1-5-18', 'S-1-5-32-544')) {
            throw 'The staging root grants access outside SYSTEM/Administrators; operator review is required.'
        }
    }
    return $root
}

function Get-SiteTarget {
    param([string]$SiteName)
    $definition = Get-SiteDefinition $SiteName
    $null = Get-SiteStagingRoot
    Import-Module WebAdministration -ErrorAction Stop
    $matching = @(Get-Website | Where-Object {
            [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables([string]$_.PhysicalPath)).TrimEnd('\') -ieq $definition.Path
        })
    if ($matching.Count -ne 1) {
        throw "Exactly one IIS site must use $($definition.Path); found $($matching.Count)."
    }
    $iisSiteName = [string]$matching[0].Name
    if (@(Get-WebApplication -Site $iisSiteName | Where-Object { $_.Path -cne '/' }).Count -or
        @(Get-WebVirtualDirectory -Site $iisSiteName | Where-Object { $_.Path -cne '/' }).Count) {
        throw "IIS site '$iisSiteName' has child applications or virtual directories, which a mirror would damage."
    }
    Assert-SiteTree $definition.Path
    return $definition
}

function Get-SiteCaller {
    $sender = Get-Variable -Name PSSenderInfo -ValueOnly -ErrorAction Ignore
    if ($null -ne $sender) {
        $caller = [string]$sender.UserInfo.Identity.Name
    } else {
        $caller = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    }
    if ([string]::IsNullOrWhiteSpace($caller)) {
        throw 'Authenticated upload owner is unavailable.'
    }
    return $caller.ToUpperInvariant()
}

function Open-SiteLock {
    param([string]$Name)
    if ($Name -cnotmatch '^[a-f0-9]{32}\.upload\.lock$') {
        if (-not $Name.EndsWith('.lock', [StringComparison]::Ordinal) -or
            -not (Get-SiteTable).Sites.Contains($Name.Substring(0, $Name.Length - 5))) {
            throw 'Invalid lock identity.'
        }
    }
    $path = Join-Path (Get-SiteStagingRoot) $Name
    if (Test-Path -LiteralPath $path) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw 'Lock anchor must be an ordinary file.'
        }
        Assert-SiteTree $path -AncestorsOnly
    }
    return [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None')
}

function Get-SiteJournalPath {
    param([string]$SiteName)
    return Join-Path (Get-SiteStagingRoot) "$SiteName.recovery.json"
}

function Assert-SiteUnblocked {
    param([string]$SiteName)
    if (Test-Path -LiteralPath (Get-SiteJournalPath $SiteName)) {
        throw "Site '$SiteName' has an unfinished publish or restore. Run the restore workflow with 'previous' to recover it."
    }
}

#endregion

#region Uploads

function Get-SiteUpload {
    param([string]$UploadId, [switch]$AllowExpired)
    if ($UploadId -cnotmatch '^[a-f0-9]{32}$') {
        throw 'Invalid upload ID.'
    }
    $directory = Join-Path (Get-SiteStagingRoot) $UploadId
    Assert-SiteTree $directory
    $metadata = Get-Content -LiteralPath (Join-Path $directory 'metadata.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($propertyName in @('Version', 'Owner', 'SiteName', 'CreatedUtc')) {
        if ($metadata.PSObject.Properties.Name -notcontains $propertyName) {
            throw 'Invalid upload metadata; operator inspection required.'
        }
    }
    if ($metadata.Version -ne 1 -or $metadata.SiteName -isnot [string] -or
        -not (Get-SiteTable).Sites.Contains($metadata.SiteName)) {
        throw 'Invalid upload metadata version or site.'
    }
    if ([string]$metadata.Owner -cne (Get-SiteCaller)) {
        throw 'Upload belongs to a different authenticated caller.'
    }
    if (-not $AllowExpired -and [datetime]::Parse($metadata.CreatedUtc).ToUniversalTime() -lt [datetime]::UtcNow.AddHours(-24)) {
        throw 'Upload expired; completion is forbidden.'
    }
    return [pscustomobject]@{ Directory = $directory; SiteName = [string]$metadata.SiteName; UploadId = $UploadId }
}

function New-SiteUpload {
    param([Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,39}$')][string]$SiteName)
    $null = Get-SiteTarget $SiteName
    $siteLock = Open-SiteLock "$SiteName.lock"
    try {
        Assert-SiteUnblocked $SiteName
        $uploadId = [guid]::NewGuid().ToString('N')
        $directory = Join-Path (Get-SiteStagingRoot) $uploadId
        if (Test-Path -LiteralPath $directory) {
            throw 'Upload ID collision; nothing was reused.'
        }
        $null = [IO.Directory]::CreateDirectory($directory)
        @{ Version = 1; SiteName = $SiteName; Owner = Get-SiteCaller; CreatedUtc = [datetime]::UtcNow.ToString('o') } |
            ConvertTo-Json | Set-Content -LiteralPath (Join-Path $directory 'metadata.json') -Encoding UTF8
        $stream = [IO.File]::Open((Join-Path $directory 'package.zip'), 'CreateNew', 'Write', 'None')
        $stream.Dispose()
        return $uploadId
    } finally {
        $siteLock.Dispose()
    }
}

function Add-SiteUploadChunk {
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{32}$')][string]$UploadId,
        [Parameter(Mandatory)][ValidateRange(0, 4294967296)][long]$Offset,
        [Parameter(Mandatory)][ValidateLength(1, 262144)][string]$Base64
    )
    $uploadLock = Open-SiteLock "$UploadId.upload.lock"
    try {
        $upload = Get-SiteUpload $UploadId
        $bytes = [Convert]::FromBase64String($Base64)
        if ($bytes.Length -eq 0) {
            throw 'Empty chunks are forbidden.'
        }
        $stream = [IO.File]::Open((Join-Path $upload.Directory 'package.zip'), 'Open', 'Write', 'None')
        try {
            if ($stream.Length -ne $Offset) {
                throw 'Upload offset mismatch; do not retry blindly.'
            }
            if ($Offset + $bytes.Length -gt 4GB) {
                throw 'Upload exceeds 4 GiB.'
            }
            $stream.Position = $Offset
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
            return [long]$stream.Length
        } finally {
            $stream.Dispose()
        }
    } finally {
        $uploadLock.Dispose()
    }
}

function Remove-SiteUpload {
    param([Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{32}$')][string]$UploadId)
    $uploadLock = Open-SiteLock "$UploadId.upload.lock"
    try {
        $directory = Join-Path (Get-SiteStagingRoot) $UploadId
        if (-not (Test-Path -LiteralPath $directory)) {
            return
        }
        $null = Get-SiteUpload $UploadId -AllowExpired
        Assert-SiteTree $directory
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction Stop
    } finally {
        $uploadLock.Dispose()
    }
}

#endregion

#region Archives

function Get-SiteHash {
    param([IO.Stream]$Stream)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        $Stream.Position = 0
        return [BitConverter]::ToString($algorithm.ComputeHash($Stream)).Replace('-', '')
    } finally {
        $algorithm.Dispose()
        $Stream.Position = 0
    }
}

function Assert-SiteArchiveLimits {
    param([long]$PackageBytes, [long]$ExpandedBytes, [long]$EntryCount)
    if ($PackageBytes -le 0 -or $PackageBytes -gt 4GB -or $ExpandedBytes -lt 0 -or
        $ExpandedBytes -gt 8GB -or $EntryCount -le 0 -or $EntryCount -gt 100000) {
        throw 'Package exceeds archive limits (4 GiB ZIP, 8 GiB expanded, 100000 entries).'
    }
}

function Get-SiteArchiveInfo {
    param([IO.Stream]$Stream, [switch]$Backup)
    $archive = [IO.Compression.ZipArchive]::new($Stream, 'Read', $true)
    try {
        $names = [Collections.Generic.Dictionary[string, bool]]::new([StringComparer]::OrdinalIgnoreCase)
        $expandedBytes = 0L
        $fileCount = 0
        $topNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        if (-not $Backup) {
            Assert-SiteArchiveLimits $Stream.Length 0 $archive.Entries.Count
        }
        foreach ($entry in $archive.Entries) {
            $name = $entry.FullName.Replace('\', '/')
            $segments = $name.TrimEnd('/').Split('/')
            foreach ($segment in $segments) {
                if ($segment -in @('', '.', '..') -or $segment -match '[:<>"|?*\x00-\x1f]' -or
                    $segment -match '[. ]$' -or $segment -match '^(?i:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|$)') {
                    throw 'Unsafe archive path.'
                }
            }
            $unixType = ([long]$entry.ExternalAttributes -band 0xF0000000L)
            if ($unixType -notin @(0L, 0x80000000L, 0x40000000L) -or
                ($entry.ExternalAttributes -band [int][IO.FileAttributes]::ReparsePoint)) {
                throw 'Archive links and special files are forbidden.'
            }
            $isDirectory = $name.EndsWith('/')
            if ($isDirectory -and $entry.Length) {
                throw 'Directory entry contains data.'
            }
            $key = $name.TrimEnd('/')
            if ($names.ContainsKey($key)) {
                throw 'Duplicate archive path.'
            }
            $names.Add($key, $isDirectory)
            $null = $topNames.Add($segments[0])
            $expandedBytes += $entry.Length
            if (-not $Backup) {
                Assert-SiteArchiveLimits $Stream.Length $expandedBytes $archive.Entries.Count
            }
            if (-not $isDirectory) {
                $fileCount++
            }
        }
        foreach ($name in $names.Keys) {
            $parent = $name
            while ($parent.Contains('/')) {
                $parent = $parent.Substring(0, $parent.LastIndexOf('/'))
                if ($names.ContainsKey($parent) -and -not $names[$parent]) {
                    throw 'Archive file/directory collision.'
                }
            }
        }
        if ($fileCount -eq 0) {
            throw 'Archive contains no files.'
        }
        return [pscustomobject]@{ ExpandedBytes = [long]$expandedBytes; TopNames = @($topNames) }
    } finally {
        $archive.Dispose()
        $Stream.Position = 0
    }
}

function Expand-SitePackage {
    param([IO.Stream]$Stream, [string]$Destination, $SkipProtectedFor)
    if (Test-Path -LiteralPath $Destination) {
        throw 'Extraction directory already exists; inspect the retained upload.'
    }
    $null = [IO.Directory]::CreateDirectory($Destination)
    $archive = [IO.Compression.ZipArchive]::new($Stream, 'Read', $true)
    try {
        foreach ($entry in $archive.Entries) {
            $topName = $entry.FullName.Replace('\', '/').Split('/')[0]
            if ($null -ne $SkipProtectedFor -and (Test-SiteProtectedName $SkipProtectedFor $topName)) {
                continue
            }
            $path = [IO.Path]::GetFullPath((Join-Path $Destination $entry.FullName.Replace('/', '\')))
            if (-not $path.StartsWith($Destination.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
                throw 'Extraction escaped its owned directory.'
            }
            if ($entry.FullName.EndsWith('/')) {
                $null = [IO.Directory]::CreateDirectory($path)
            } else {
                $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
                $output = [IO.File]::Open($path, 'CreateNew', 'Write', 'None')
                try {
                    $input = $entry.Open()
                    try {
                        $buffer = [byte[]]::new(64KB)
                        $copiedBytes = 0L
                        while (($readBytes = $input.Read($buffer, 0, $buffer.Length)) -gt 0) {
                            $copiedBytes += $readBytes
                            if ($copiedBytes -gt $entry.Length) {
                                throw 'Extracted data exceeded its validated length.'
                            }
                            $output.Write($buffer, 0, $readBytes)
                        }
                    } finally {
                        $input.Dispose()
                    }
                    if ($output.Length -ne $entry.Length) {
                        throw 'Extracted file length mismatch.'
                    }
                } finally {
                    $output.Dispose()
                }
            }
        }
    } finally {
        $archive.Dispose()
        $Stream.Position = 0
    }
    Assert-SiteTree $Destination
}

#endregion

#region Protected mirror

function Test-SiteProtectedName {
    param($Definition, [string]$Name)
    if ($Definition.ProtectedDirectoryPattern -and $Name -match $Definition.ProtectedDirectoryPattern) {
        return $true
    }
    foreach ($fileName in $Definition.ProtectedFiles) {
        if ($Name -ieq $fileName) {
            return $true
        }
    }
    return $false
}

function Get-SiteTreeIndex {
    param([string]$Root, $SkipProtectedFor)
    $Root = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $index = [Collections.Generic.Dictionary[string, bool]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($child in @(Get-ChildItem -LiteralPath $Root -Force)) {
        if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Reparse points are forbidden.'
        }
        if ($null -ne $SkipProtectedFor -and (Test-SiteProtectedName $SkipProtectedFor $child.Name)) {
            continue
        }
        $index[$child.Name] = [bool]$child.PSIsContainer
        if ($child.PSIsContainer) {
            foreach ($item in @(Get-ChildItem -LiteralPath $child.FullName -Recurse -Force)) {
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw 'Reparse points are forbidden.'
                }
                $index[$item.FullName.Substring($Root.Length + 1)] = [bool]$item.PSIsContainer
            }
        }
    }
    return , $index
}

function Test-SiteSameContent {
    param([string]$FirstPath, [string]$SecondPath)
    if ((Get-Item -LiteralPath $FirstPath -Force).Length -ne (Get-Item -LiteralPath $SecondPath -Force).Length) {
        return $false
    }
    $hashes = foreach ($path in @($FirstPath, $SecondPath)) {
        $stream = [IO.File]::OpenRead($path)
        try {
            Get-SiteHash $stream
        } finally {
            $stream.Dispose()
        }
    }
    return $hashes[0] -ceq $hashes[1]
}

function Get-SiteMirrorPlan {
    param($Definition, [string]$Source, [string]$Destination)
    $Source = [IO.Path]::GetFullPath($Source).TrimEnd('\')
    $Destination = [IO.Path]::GetFullPath($Destination).TrimEnd('\')
    $sourceIndex = Get-SiteTreeIndex $Source $null
    $destinationIndex = Get-SiteTreeIndex $Destination $Definition
    foreach ($topName in @($sourceIndex.Keys | Where-Object { -not $_.Contains('\') })) {
        if (Test-SiteProtectedName $Definition $topName) {
            throw "The content contains the protected name '$topName'."
        }
    }
    $copied = [Collections.Generic.List[string]]::new()
    $updated = [Collections.Generic.List[string]]::new()
    $deleted = [Collections.Generic.List[string]]::new()
    $createDirectories = [Collections.Generic.List[string]]::new()
    foreach ($entry in $destinationIndex.GetEnumerator()) {
        if (-not $sourceIndex.ContainsKey($entry.Key) -or $sourceIndex[$entry.Key] -ne $entry.Value) {
            if ($entry.Value) {
                $deleted.Add($entry.Key + '\')
            } else {
                $deleted.Add($entry.Key)
            }
        }
    }
    foreach ($entry in $sourceIndex.GetEnumerator()) {
        $exists = $destinationIndex.ContainsKey($entry.Key) -and $destinationIndex[$entry.Key] -eq $entry.Value
        if ($entry.Value) {
            if (-not $exists) {
                $createDirectories.Add($entry.Key)
            }
        } elseif (-not $exists) {
            $copied.Add($entry.Key)
        } elseif (-not (Test-SiteSameContent (Join-Path $Source $entry.Key) (Join-Path $Destination $entry.Key))) {
            $updated.Add($entry.Key)
        }
    }
    foreach ($list in @($copied, $updated, $deleted, $createDirectories)) {
        $list.Sort([StringComparer]::OrdinalIgnoreCase)
    }
    return [pscustomobject]@{
        Copied = $copied.ToArray()
        Updated = $updated.ToArray()
        Deleted = $deleted.ToArray()
        CreateDirectories = $createDirectories.ToArray()
    }
}

function Get-SiteMutablePath {
    param($Definition, [string]$Root, [string]$Relative)
    $Root = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $path = [IO.Path]::GetFullPath((Join-Path $Root $Relative.TrimEnd('\')))
    if (-not $path.StartsWith($Root + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Mirror path escaped the site folder.'
    }
    if (Test-SiteProtectedName $Definition $path.Substring($Root.Length + 1).Split('\')[0]) {
        throw "Refusing to change the protected item '$Relative'."
    }
    return $path
}

function Get-SitePathDepth {
    param([string]$Relative)
    return $Relative.TrimEnd('\').Split('\').Count
}

function Invoke-SiteMirror {
    param($Definition, $Plan, [string]$Source, [string]$Destination)
    $Source = [IO.Path]::GetFullPath($Source).TrimEnd('\')
    $Destination = [IO.Path]::GetFullPath($Destination).TrimEnd('\')
    foreach ($relative in @($Plan.Deleted | Where-Object { -not $_.EndsWith('\') })) {
        $path = Get-SiteMutablePath $Definition $Destination $relative
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        }
    }
    $directories = @($Plan.Deleted | Where-Object { $_.EndsWith('\') } |
            Sort-Object -Property @{ Expression = { Get-SitePathDepth $_ }; Descending = $true })
    foreach ($relative in $directories) {
        $path = Get-SiteMutablePath $Definition $Destination $relative
        if (Test-Path -LiteralPath $path -PathType Container) {
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop
        }
    }
    foreach ($relative in @($Plan.CreateDirectories | Sort-Object -Property @{ Expression = { Get-SitePathDepth $_ } })) {
        $null = [IO.Directory]::CreateDirectory((Get-SiteMutablePath $Definition $Destination $relative))
    }
    foreach ($relative in @($Plan.Copied + $Plan.Updated)) {
        $path = Get-SiteMutablePath $Definition $Destination $relative
        Copy-Item -LiteralPath (Join-Path $Source $relative) -Destination $path -Force -ErrorAction Stop
    }
}

#endregion

#region Backups and journal

function Get-SiteTreeBytes {
    param([string]$Path)
    $total = 0L
    foreach ($item in (Get-ChildItem -LiteralPath $Path -Recurse -Force)) {
        $nameBytes = [Text.Encoding]::UTF8.GetByteCount($item.FullName.Substring($Path.Length + 1))
        # Reserve ZIP headers and conservative DEFLATE block overhead as well as file bytes.
        $total += 256L + 4L * $nameBytes
        if (-not $item.PSIsContainer) {
            $total += $item.Length + 5L * [long][Math]::Ceiling($item.Length / 16383.0)
        }
    }
    return $total
}

function Get-SiteFreeBytes {
    param([string]$Path)
    return [long]([IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path))).AvailableFreeSpace
}

function Assert-SiteCapacity {
    param($Definition, [long]$IncomingBytes)
    # The backup can be as large as the whole site folder, legacy content included.
    $requirements = @{}
    $needs = @(
        @{ Path = (Get-SiteStagingRoot); Bytes = $IncomingBytes + 64MB },
        @{ Path = $Definition.Path; Bytes = (Get-SiteTreeBytes $Definition.Path) + $IncomingBytes + 64MB }
    )
    foreach ($need in $needs) {
        $root = [IO.Path]::GetPathRoot($need.Path)
        if (-not $requirements.ContainsKey($root)) {
            $requirements[$root] = 0L
        }
        $requirements[$root] += $need.Bytes
    }
    foreach ($root in $requirements.Keys) {
        if ((Get-SiteFreeBytes $root) -lt $requirements[$root]) {
            throw "Not enough free space on $root for the backup and the new content."
        }
    }
}

function Open-SitePrivateFile {
    param([string]$Path)
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                [Security.Principal.SecurityIdentifier]::new($sid), 'FullControl', 'Allow'))
    }
    return [IO.FileStream]::new($Path, [IO.FileMode]::CreateNew,
        [Security.AccessControl.FileSystemRights]::FullControl, [IO.FileShare]::None, 4096,
        [IO.FileOptions]::None, $acl)
}

function New-SiteBackup {
    param([string]$Source, [string]$Destination)
    $output = Open-SitePrivateFile $Destination
    try {
        $archive = [IO.Compression.ZipArchive]::new($output, 'Create', $true)
        try {
            foreach ($item in (Get-ChildItem -LiteralPath $Source -Recurse -Force)) {
                $relative = $item.FullName.Substring($Source.Length + 1).Replace('\', '/')
                if ($item.PSIsContainer) {
                    $null = $archive.CreateEntry("$relative/")
                } else {
                    $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $item.FullName, $relative, 'Optimal')
                }
            }
        } finally {
            $archive.Dispose()
        }
        $output.Flush($true)
    } finally {
        $output.Dispose()
    }
}

function Get-SiteBackupPattern {
    param($Definition)
    return '^' + [regex]::Escape($Definition.BackupPrefix) + '_\d{4}-\d{2}-\d{2}_\d{6}\.zip$'
}

function Get-SiteBackupFiles {
    param($Definition)
    $pattern = Get-SiteBackupPattern $Definition
    return @(Get-ChildItem -LiteralPath $Definition.BackupRoot -File -Force |
            Where-Object { $_.Name -cmatch $pattern -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
            Sort-Object -Property Name -Descending)
}

function Remove-SiteOldBackups {
    param($Definition)
    $removed = [Collections.Generic.List[string]]::new()
    $backups = @(Get-SiteBackupFiles $Definition)
    # Index instead of Select-Object -Skip: the restricted session's Select-Object proxy has no -Skip.
    for ($idx = $script:BackupKeepCount; $idx -lt $backups.Count; $idx++) {
        Remove-Item -LiteralPath $backups[$idx].FullName -Force -ErrorAction Stop
        $removed.Add($backups[$idx].Name)
    }
    return , $removed.ToArray()
}

function Write-SiteJournal {
    param([string]$Path, $Journal, [switch]$New)
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Journal | ConvertTo-Json -Compress))
    $temporaryPath = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    $failure = $null
    $cleanupFailure = $null
    try {
        $output = Open-SitePrivateFile $temporaryPath
        try {
            $output.Write($bytes, 0, $bytes.Length)
            $output.Flush($true)
        } finally {
            $output.Dispose()
        }
        if ($New) {
            [IO.File]::Move($temporaryPath, $Path)
        } else {
            [IO.File]::Replace($temporaryPath, $Path, [Management.Automation.Language.NullString]::Value)
        }
    } catch {
        $failure = $_
    } finally {
        try {
            if ([IO.File]::Exists($temporaryPath)) {
                [IO.File]::Delete($temporaryPath)
            }
        } catch {
            $cleanupFailure = $_
        }
    }
    if ($failure) {
        throw "Journal write failed: $($failure.Exception.Message). Temporary-file cleanup error: $cleanupFailure"
    }
    if ($cleanupFailure) {
        throw "Journal temporary-file cleanup failed: $($cleanupFailure.Exception.Message)."
    }
}

function Read-SiteJournal {
    param([string]$Path)
    $journal = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($propertyName in @('Version', 'SiteName', 'Phase', 'BackupName')) {
        if ($journal.PSObject.Properties.Name -notcontains $propertyName) {
            throw 'Invalid recovery journal; operator inspection required.'
        }
    }
    return $journal
}

function Clear-SiteJournal {
    param([string]$Path)
    [IO.File]::Delete($Path)
}

function Restore-SiteFromBackup {
    param($Definition, [string]$BackupPath, [string]$WorkDirectory)
    $content = Join-Path $WorkDirectory ('rollback-' + [guid]::NewGuid().ToString('N'))
    try {
        $stream = [IO.File]::Open($BackupPath, 'Open', 'Read', 'Read')
        try {
            $null = Get-SiteArchiveInfo $stream -Backup
            Expand-SitePackage $stream $content $Definition
        } finally {
            $stream.Dispose()
        }
        $plan = Get-SiteMirrorPlan $Definition $content $Definition.Path
        Invoke-SiteMirror $Definition $plan $content $Definition.Path
    } finally {
        if (Test-Path -LiteralPath $content) {
            Remove-Item -LiteralPath $content -Recurse -Force -ErrorAction Stop
        }
    }
}

function Get-SiteUtcNow {
    return [datetime]::UtcNow
}

function Invoke-SiteTransaction {
    param($Definition, [string]$Source, [string]$Operation, [string]$UploadId, [string]$WorkDirectory)
    $plan = Get-SiteMirrorPlan $Definition $Source $Definition.Path
    $backupName = $Definition.BackupPrefix + '_' + (Get-SiteUtcNow).ToString('yyyy-MM-dd_HHmmss') + '.zip'
    $backupPath = Join-Path $Definition.BackupRoot $backupName
    if (Test-Path -LiteralPath $backupPath) {
        throw 'Backup timestamp collision; nothing was changed. Retry in a few seconds.'
    }
    $journalPath = Get-SiteJournalPath $Definition.Name
    $journal = [pscustomobject]@{
        Version = 1; SiteName = $Definition.Name; Operation = $Operation; UploadId = $UploadId
        Phase = 'Prepared'; BackupName = $backupName; CreatedUtc = [datetime]::UtcNow.ToString('o')
    }
    Write-SiteJournal $journalPath $journal -New
    try {
        New-SiteBackup $Definition.Path $backupPath
    } catch {
        $backupFailure = $_
        if (Test-Path -LiteralPath $backupPath) {
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
        }
        Clear-SiteJournal $journalPath
        throw "Backup failed, nothing was changed: $($backupFailure.Exception.Message)"
    }
    $journal.Phase = 'Replacing'
    Write-SiteJournal $journalPath $journal
    try {
        Invoke-SiteMirror $Definition $plan $Source $Definition.Path
    } catch {
        $mirrorFailure = $_
        try {
            Restore-SiteFromBackup $Definition $backupPath $WorkDirectory
        } catch {
            throw "$Operation failed: $($mirrorFailure.Exception.Message) Automatic restore from $backupName also failed: $($_.Exception.Message) The site is blocked; run the restore workflow with 'previous'."
        }
        Clear-SiteJournal $journalPath
        throw "$Operation failed: $($mirrorFailure.Exception.Message) The previous content was restored from $backupName."
    }
    Clear-SiteJournal $journalPath
    $pruned = Remove-SiteOldBackups $Definition
    return [pscustomobject]@{ Plan = $plan; BackupName = $backupName; PrunedBackups = $pruned }
}

function New-SiteReceipt {
    param($Definition, [string]$Operation, $Plan, [string]$UploadId, [string]$BackupName, [string]$RestoredBackup, [string[]]$PrunedBackups)
    return [pscustomobject]@{
        SiteName = $Definition.Name
        Destination = $Definition.Path
        Operation = $Operation
        ModuleVersion = $script:ModuleVersion
        UploadId = $UploadId
        Backup = $BackupName
        RestoredBackup = $RestoredBackup
        Copied = [string[]]@($Plan.Copied)
        Updated = [string[]]@($Plan.Updated)
        Deleted = [string[]]@($Plan.Deleted)
        PrunedBackups = [string[]]@($PrunedBackups)
    }
}

#endregion

#region Public functions

function Complete-SiteDeployment {
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{32}$')][string]$UploadId,
        [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$Sha256,
        [switch]$DryRun
    )
    $uploadLock = Open-SiteLock "$UploadId.upload.lock"
    try {
        $upload = Get-SiteUpload $UploadId
        $definition = Get-SiteTarget $upload.SiteName
        $siteLock = Open-SiteLock "$($definition.Name).lock"
        try {
            Assert-SiteUnblocked $definition.Name
            $expanded = Join-Path $upload.Directory ('expanded-' + [guid]::NewGuid().ToString('N'))
            $package = [IO.File]::Open((Join-Path $upload.Directory 'package.zip'), 'Open', 'Read', 'Read')
            try {
                if ((Get-SiteHash $package) -ine $Sha256) {
                    throw 'Package hash mismatch; nothing was changed.'
                }
                $info = Get-SiteArchiveInfo $package
                foreach ($topName in $info.TopNames) {
                    if (Test-SiteProtectedName $definition $topName) {
                        throw "The package contains the protected name '$topName'; nothing was changed."
                    }
                }
                Assert-SiteCapacity $definition $info.ExpandedBytes
                Expand-SitePackage $package $expanded $null
            } finally {
                $package.Dispose()
            }
            foreach ($requiredFile in $definition.RequiredFiles) {
                if (-not (Test-Path -LiteralPath (Join-Path $expanded $requiredFile) -PathType Leaf)) {
                    throw "The package is missing $requiredFile; nothing was changed."
                }
            }
            if ($DryRun) {
                $plan = Get-SiteMirrorPlan $definition $expanded $definition.Path
                return New-SiteReceipt $definition 'DryRun' $plan $UploadId '' '' @()
            }
            $result = Invoke-SiteTransaction $definition $expanded 'Publish' $UploadId $upload.Directory
            return New-SiteReceipt $definition 'Publish' $result.Plan $UploadId $result.BackupName '' $result.PrunedBackups
        } finally {
            $siteLock.Dispose()
        }
    } finally {
        $uploadLock.Dispose()
    }
}

function Get-SiteBackup {
    param([Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,39}$')][string]$SiteName)
    $definition = Get-SiteDefinition $SiteName
    $null = Get-SiteStagingRoot
    foreach ($file in (Get-SiteBackupFiles $definition)) {
        $stream = [IO.File]::Open($file.FullName, 'Open', 'Read', 'Read')
        try {
            $hash = Get-SiteHash $stream
        } finally {
            $stream.Dispose()
        }
        $stamp = $file.Name.Substring($definition.BackupPrefix.Length + 1, 17)
        [pscustomobject]@{
            Name = $file.Name
            CreatedUtc = [datetime]::ParseExact($stamp, 'yyyy-MM-dd_HHmmss', [Globalization.CultureInfo]::InvariantCulture).ToString('yyyy-MM-dd HH:mm:ss') + 'Z'
            Bytes = [long]$file.Length
            Sha256 = $hash
        }
    }
}

function Restore-SiteDeployment {
    [CmdletBinding(DefaultParameterSetName = 'Previous')]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,39}$')][string]$SiteName,
        [Parameter(Mandatory, ParameterSetName = 'Named')][ValidatePattern('^[a-z0-9-]{1,40}_\d{4}-\d{2}-\d{2}_\d{6}\.zip$')][string]$BackupName,
        [Parameter(Mandatory, ParameterSetName = 'Previous')][switch]$Previous
    )
    $definition = Get-SiteTarget $SiteName
    $siteLock = Open-SiteLock "$SiteName.lock"
    try {
        $journalPath = Get-SiteJournalPath $SiteName
        $interrupted = $null
        if (Test-Path -LiteralPath $journalPath) {
            $interrupted = Read-SiteJournal $journalPath
            if ($interrupted.BackupName -cnotmatch (Get-SiteBackupPattern $definition)) {
                throw 'Invalid recovery journal; operator inspection required.'
            }
            if ($interrupted.Phase -ceq 'Prepared') {
                # The site was never changed; only a partial backup may exist.
                $partialPath = Join-Path $definition.BackupRoot $interrupted.BackupName
                if (Test-Path -LiteralPath $partialPath -PathType Leaf) {
                    Remove-Item -LiteralPath $partialPath -Force -ErrorAction Stop
                }
                Clear-SiteJournal $journalPath
                $interrupted = $null
            } elseif ($interrupted.Phase -cne 'Replacing') {
                throw 'Invalid recovery journal phase; operator inspection required.'
            }
        }
        $backups = @(Get-SiteBackupFiles $definition)
        if ($PSCmdlet.ParameterSetName -eq 'Previous') {
            if ($null -ne $interrupted) {
                $BackupName = [string]$interrupted.BackupName
            } elseif ($backups.Count -gt 0) {
                $BackupName = $backups[0].Name
            } else {
                throw "Site '$SiteName' has no backups to restore."
            }
        }
        $selected = @($backups | Where-Object { $_.Name -ceq $BackupName })
        if ($BackupName -cnotmatch (Get-SiteBackupPattern $definition) -or $selected.Count -ne 1) {
            throw "Backup '$BackupName' does not exist for site '$SiteName'."
        }
        $workDirectory = Join-Path (Get-SiteStagingRoot) ('restore-' + [guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($workDirectory)
        try {
            $content = Join-Path $workDirectory 'content'
            $stream = [IO.File]::Open($selected[0].FullName, 'Open', 'Read', 'Read')
            try {
                $info = Get-SiteArchiveInfo $stream -Backup
                Assert-SiteCapacity $definition $info.ExpandedBytes
                Expand-SitePackage $stream $content $definition
            } finally {
                $stream.Dispose()
            }
            if ($null -ne $interrupted) {
                Clear-SiteJournal $journalPath
            }
            $result = Invoke-SiteTransaction $definition $content 'Restore' '' $workDirectory
        } finally {
            Remove-Item -LiteralPath $workDirectory -Recurse -Force -ErrorAction SilentlyContinue
        }
        return New-SiteReceipt $definition 'Restore' $result.Plan '' $result.BackupName $BackupName $result.PrunedBackups
    } finally {
        $siteLock.Dispose()
    }
}

#endregion

Export-ModuleMember -Function New-SiteUpload, Add-SiteUploadChunk, Complete-SiteDeployment, Remove-SiteUpload, Get-SiteBackup, Restore-SiteDeployment
