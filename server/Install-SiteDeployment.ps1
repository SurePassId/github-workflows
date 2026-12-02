[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    # Folder holding SiteDeployment.psd1, SiteDeployment.psm1, RoleCapabilities\ and sites\.
    [string]$PackageRoot = (Join-Path $PSScriptRoot 'SiteDeployment'),
    [string]$SiteTablePath,
    [ValidatePattern('^[A-Za-z0-9._-]{1,20}$')]
    [string]$DeployUser = 'github-deploy',
    # Address of GH-RUNNER-WIN. When given, adds an inbound TCP 5985 rule limited to it.
    [ValidatePattern('^\d{1,3}(\.\d{1,3}){3}$')]
    [string]$AllowFromAddress,
    # Replace only the installed site table; the module and endpoint are left as they are.
    [switch]$UpdateSiteTable,
    # Install this package's module version next to the installed one and switch the endpoint to it.
    # The installed site table is carried over. No WinRM restart is needed.
    [switch]$Upgrade
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:EndpointName = 'SurePassID.SiteDeploy'
$script:RoleName = 'SurePassIDSiteDeployer'
$script:FirewallRuleName = 'SurePassID Site Deploy (WinRM from runner)'

#region Probes (replaced in tests)

function Test-InstallAdministrator {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-InstallHostState {
    return [pscustomobject]@{
        ComputerName = $env:COMPUTERNAME
        Edition = $PSVersionTable.PSEdition
        Is64Bit = [Environment]::Is64BitProcess
    }
}

function Get-InstallWinRmState {
    $service = Get-Service -Name WinRM -ErrorAction SilentlyContinue
    $listeners = @()
    if ($null -ne $service -and $service.Status -eq 'Running') {
        $listeners = @(Get-ChildItem -Path WSMan:\localhost\Listener -ErrorAction SilentlyContinue)
    }
    return [pscustomobject]@{
        Running = ($null -ne $service -and $service.Status -eq 'Running')
        ListenerCount = $listeners.Count
    }
}

function Get-InstallUser {
    param([string]$Name)
    $user = Get-LocalUser -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $user) {
        return $null
    }
    return [pscustomobject]@{ Name = $user.Name; Sid = $user.SID.Value; Enabled = [bool]$user.Enabled }
}

function Get-InstallGroupMemberSids {
    param([string]$GroupSid)
    $group = Get-LocalGroup -SID $GroupSid -ErrorAction SilentlyContinue
    if ($null -eq $group) {
        return @()
    }
    return @(Get-LocalGroupMember -Group $group -ErrorAction Stop | ForEach-Object { $_.SID.Value })
}

function Get-InstallUserRightEntries {
    param([string]$Right)
    $exportPath = Join-Path ([IO.Path]::GetTempPath()) ('site-install-rights-' + [guid]::NewGuid().ToString('N') + '.inf')
    try {
        $null = & secedit.exe /export /areas USER_RIGHTS /cfg $exportPath /quiet
        if ($LASTEXITCODE -ne 0) {
            throw 'secedit could not export the user rights.'
        }
        $line = @(Get-Content -LiteralPath $exportPath | Where-Object { $_ -match "^$Right\s*=" })
        if ($line.Count -eq 0) {
            return @()
        }
        return @(($line[0] -split '=', 2)[1].Split(',') | ForEach-Object { $_.Trim().TrimStart('*') })
    } finally {
        Remove-Item -LiteralPath $exportPath -Force -ErrorAction SilentlyContinue
    }
}

function Get-InstallIisSites {
    param([string]$Path)
    Import-Module WebAdministration -ErrorAction Stop
    return @(Get-Website | Where-Object {
            [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables([string]$_.PhysicalPath)).TrimEnd('\') -ieq $Path
        } | ForEach-Object {
            $siteName = [string]$_.Name
            [pscustomobject]@{
                Name = $siteName
                ChildCount = @(Get-WebApplication -Site $siteName | Where-Object { $_.Path -cne '/' }).Count +
                @(Get-WebVirtualDirectory -Site $siteName | Where-Object { $_.Path -cne '/' }).Count
            }
        })
}

function Get-InstallTreeBytes {
    param([string]$Path)
    $total = 0L
    foreach ($item in (Get-ChildItem -LiteralPath $Path -Recurse -Force)) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Reparse point found in $Path; the endpoint refuses to work with it."
        }
        if (-not $item.PSIsContainer) {
            $total += $item.Length
        }
    }
    return $total
}

function Get-InstallFreeBytes {
    param([string]$Path)
    return [long]([IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path))).AvailableFreeSpace
}

#endregion

function Read-InstallSiteTable {
    param([string]$ManifestPath, [string]$TablePath)
    $module = Import-Module $ManifestPath -Force -PassThru
    try {
        return & $module { param($path) Read-SiteTable $path } $TablePath
    } finally {
        Remove-Module $module -Force
    }
}

function Get-InstallProblems {
    param($Table, [string]$User)
    $problems = [Collections.Generic.List[string]]::new()
    $hostState = Get-InstallHostState
    if (-not (Test-InstallAdministrator)) {
        $problems.Add('Run this script from an elevated (Run as administrator) window.')
    }
    if ($hostState.Edition -ne 'Desktop' -or -not $hostState.Is64Bit) {
        $problems.Add('Run this script in 64-bit Windows PowerShell 5.1 (powershell.exe), not PowerShell 7.')
    }
    if ($hostState.ComputerName -ine $Table.ComputerName) {
        $problems.Add("This computer is '$($hostState.ComputerName)', but the site table is for '$($Table.ComputerName)'. Fix ComputerName in the site table if the table is right for this server.")
    }
    $winRm = Get-InstallWinRmState
    if (-not $winRm.Running) {
        $problems.Add('The WinRM service is not running. Run: Enable-PSRemoting -SkipNetworkProfileCheck -Force')
    } elseif ($winRm.ListenerCount -eq 0) {
        $problems.Add('WinRM has no listener. Run: winrm quickconfig')
    }
    $account = Get-InstallUser $User
    if ($null -eq $account) {
        $problems.Add("Local account '$User' does not exist.")
    } else {
        if (-not $account.Enabled) {
            $problems.Add("Local account '$User' is disabled.")
        }
        foreach ($group in @(@{ Sid = 'S-1-5-32-544'; Name = 'Administrators' }, @{ Sid = 'S-1-5-32-580'; Name = 'Remote Management Users' })) {
            if ($account.Sid -in @(Get-InstallGroupMemberSids $group.Sid)) {
                $problems.Add("Remove '$User' from the local $($group.Name) group; the endpoint grants its access.")
            }
        }
        foreach ($right in @(@{ Name = 'SeDenyInteractiveLogonRight'; Policy = 'Deny log on locally' },
                @{ Name = 'SeDenyRemoteInteractiveLogonRight'; Policy = 'Deny log on through Remote Desktop Services' })) {
            $entries = @(Get-InstallUserRightEntries $right.Name)
            if ($account.Sid -notin $entries -and $User -notin $entries -and "$($Table.ComputerName)\$User" -notin $entries) {
                $problems.Add("Add '$User' to the local policy '$($right.Policy)' (secpol.msc > Local Policies > User Rights Assignment).")
            }
        }
    }
    $volumeNeeds = @{}
    foreach ($site in $Table.Sites.Values) {
        if (-not (Test-Path -LiteralPath $site.Path -PathType Container)) {
            $problems.Add("Site '$($site.Name)': folder $($site.Path) does not exist.")
            continue
        }
        $iisSites = @(Get-InstallIisSites $site.Path)
        if ($iisSites.Count -ne 1) {
            $problems.Add("Site '$($site.Name)': exactly one IIS site must use $($site.Path); found $($iisSites.Count).")
        } elseif ($iisSites[0].ChildCount -gt 0) {
            $problems.Add("Site '$($site.Name)': IIS site '$($iisSites[0].Name)' has child applications or virtual directories, which a mirror would damage.")
        }
        try {
            $bytes = Get-InstallTreeBytes $site.Path
        } catch {
            $problems.Add("Site '$($site.Name)': $($_.Exception.Message)")
            continue
        }
        # Three kept backups, one more while a publish runs, plus working room.
        $root = [IO.Path]::GetPathRoot($site.Path)
        if (-not $volumeNeeds.ContainsKey($root)) {
            $volumeNeeds[$root] = 0L
        }
        $volumeNeeds[$root] += 4L * $bytes + 256MB
    }
    foreach ($root in $volumeNeeds.Keys) {
        $free = Get-InstallFreeBytes $root
        if ($free -lt $volumeNeeds[$root]) {
            $problems.Add(('{0} has {1:N0} MB free; backups need about {2:N0} MB.' -f $root, ($free / 1MB), ($volumeNeeds[$root] / 1MB)))
        }
    }
    return $problems.ToArray()
}

function New-InstallPrivateDirectory {
    param([string]$Path)
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                [Security.Principal.SecurityIdentifier]::new($sid), 'FullControl',
                'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        $null = New-Item -ItemType Directory -Path $Path
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Assert-InstallRoleDiscovery {
    param([string]$ConfigurationPath, [string]$Principal)
    $roleFilter = [Func[string, bool]] {
        param($principalName)
        return $principalName -ieq $Principal
    }.GetNewClosure()
    $state = [Management.Automation.Runspaces.InitialSessionState]::CreateFromSessionConfigurationFile($ConfigurationPath, $roleFilter)
    $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($state)
    try {
        $runspace.Open()
        $pipeline = [Management.Automation.PowerShell]::Create()
        try {
            $pipeline.Runspace = $runspace
            $names = @($pipeline.AddCommand('Get-Command').Invoke() | ForEach-Object { $_.Name })
        } finally {
            $pipeline.Dispose()
        }
    } finally {
        $runspace.Dispose()
    }
    foreach ($expected in @('New-SiteUpload', 'Add-SiteUploadChunk', 'Complete-SiteDeployment',
            'Remove-SiteUpload', 'Get-SiteBackup', 'Restore-SiteDeployment')) {
        if ($expected -notin $names) {
            throw "The installed role does not expose $expected."
        }
    }
}

function Add-InstallFirewallRule {
    param([string]$Address)
    $existing = @(Get-NetFirewallRule -DisplayName $script:FirewallRuleName -ErrorAction SilentlyContinue)
    if ($existing.Count -eq 0) {
        $null = New-NetFirewallRule -DisplayName $script:FirewallRuleName -Direction Inbound -Protocol TCP `
            -LocalPort 5985 -RemoteAddress $Address -Action Allow -Profile Any
    } else {
        Set-NetFirewallRule -DisplayName $script:FirewallRuleName -RemoteAddress $Address -Enabled True
    }
    $broader = @(Get-NetFirewallPortFilter -Protocol TCP | Where-Object { $_.LocalPort -contains '5985' } |
            Get-NetFirewallRule | Where-Object {
                $_.Enabled -eq 'True' -and $_.Direction -eq 'Inbound' -and $_.Action -eq 'Allow' -and
                $_.DisplayName -ne $script:FirewallRuleName -and
                @(($_ | Get-NetFirewallAddressFilter).RemoteAddress) -contains 'Any'
            })
    foreach ($rule in $broader) {
        Write-Warning "Inbound rule '$($rule.DisplayName)' also allows TCP 5985 from any address; review whether it is still needed."
    }
}

function Invoke-SiteUpgrade {
    param([string]$Package, [string]$ModuleRoot, [string]$VersionPath, [string]$StagingRoot,
        [string]$ConfigurationPath, [string]$Principal)
    $roleTarget = Join-Path $ModuleRoot "RoleCapabilities\$script:RoleName.psrc"
    if (-not (Test-Path -LiteralPath $roleTarget -PathType Leaf)) {
        throw 'SiteDeployment is not installed; run the installer without -Upgrade first.'
    }
    $previousManifest = [string]@((Import-PowerShellDataFile -LiteralPath $roleTarget).ModulesToImport)[0]
    $previousVersionPath = Split-Path -Parent $previousManifest
    $previousTable = Join-Path $previousVersionPath 'SiteTable.psd1'
    if ($previousVersionPath.TrimEnd('\') -ieq $VersionPath.TrimEnd('\')) {
        throw "SiteDeployment $(Split-Path -Leaf $VersionPath) is already the active version."
    }
    if (-not (Test-Path -LiteralPath $previousTable -PathType Leaf)) {
        throw "The installed site table $previousTable is missing."
    }
    if (Test-Path -LiteralPath $VersionPath) {
        throw "$VersionPath already exists from an earlier attempt; delete it and run the upgrade again."
    }
    $null = New-Item -ItemType Directory -Path $VersionPath
    Copy-Item -LiteralPath (Join-Path $Package 'SiteDeployment.psd1') -Destination $VersionPath
    Copy-Item -LiteralPath (Join-Path $Package 'SiteDeployment.psm1') -Destination $VersionPath
    Copy-Item -LiteralPath $previousTable -Destination (Join-Path $VersionPath 'SiteTable.psd1')
    $savedRole = Join-Path $StagingRoot ("$script:RoleName." + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '.psrc')
    Copy-Item -LiteralPath $roleTarget -Destination $savedRole
    Copy-Item -LiteralPath (Join-Path $Package "RoleCapabilities\$script:RoleName.psrc") -Destination $roleTarget -Force
    try {
        Assert-InstallRoleDiscovery $ConfigurationPath $Principal
    } catch {
        $failure = $_.Exception.Message
        Copy-Item -LiteralPath $savedRole -Destination $roleTarget -Force
        Remove-Item -LiteralPath $VersionPath -Recurse -Force
        throw "The upgraded endpoint did not load ($failure). The previous version is still active."
    }
    return Split-Path -Leaf $previousVersionPath
}

function Invoke-SiteInstall {
    $manifestPath = Join-Path $PackageRoot 'SiteDeployment.psd1'
    if (-not $SiteTablePath) {
        $SiteTablePath = Join-Path $PackageRoot 'sites\product-sup-01.psd1'
    }
    foreach ($required in @($manifestPath, (Join-Path $PackageRoot 'SiteDeployment.psm1'),
            (Join-Path $PackageRoot "RoleCapabilities\$script:RoleName.psrc"), $SiteTablePath)) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
            throw "Package file missing: $required"
        }
    }
    $version = [string](Import-PowerShellDataFile -LiteralPath $manifestPath).ModuleVersion
    $moduleRoot = Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules\SiteDeployment'
    $versionPath = Join-Path $moduleRoot $version
    $role = Import-PowerShellDataFile -LiteralPath (Join-Path $PackageRoot "RoleCapabilities\$script:RoleName.psrc")
    if (@($role.ModulesToImport).Count -ne 1 -or $role.ModulesToImport[0] -cne (Join-Path $versionPath 'SiteDeployment.psd1')) {
        throw "The role must import exactly $(Join-Path $versionPath 'SiteDeployment.psd1')."
    }

    $table = Read-InstallSiteTable $manifestPath $SiteTablePath
    Write-Host "Site table: $($table.Sites.Count) site(s) for $($table.ComputerName): $(@($table.Sites.Keys) -join ', ')"
    $problems = @(Get-InstallProblems $table $DeployUser)
    if ($problems.Count -gt 0) {
        Write-Host ''
        Write-Host 'Nothing was changed. Fix these, then run the installer again:' -ForegroundColor Yellow
        foreach ($problem in $problems) {
            Write-Host "  - $problem" -ForegroundColor Yellow
        }
        throw "$($problems.Count) readiness problem(s) found."
    }
    Write-Host 'Readiness checks passed.' -ForegroundColor Green

    $installedTable = Join-Path $versionPath 'SiteTable.psd1'
    $stagingRoot = Join-Path $env:ProgramData 'SurePassID-SiteDeploy'
    if ($UpdateSiteTable) {
        if (-not (Test-Path -LiteralPath $installedTable -PathType Leaf)) {
            throw "SiteDeployment $version is not installed; run without -UpdateSiteTable first."
        }
        if ($PSCmdlet.ShouldProcess($installedTable, 'Replace the site table')) {
            $saved = Join-Path $stagingRoot ('SiteTable.' + [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '.psd1')
            Copy-Item -LiteralPath $installedTable -Destination $saved
            Copy-Item -LiteralPath $SiteTablePath -Destination $installedTable -Force
            Write-Host "Site table replaced. The previous table is saved as $saved. No WinRM restart is needed."
        }
        return
    }

    if ($Upgrade) {
        $endpoint = Get-PSSessionConfiguration -Name $script:EndpointName -ErrorAction SilentlyContinue
        if (-not $endpoint) {
            throw "Endpoint $script:EndpointName is not registered; run the installer without -Upgrade first."
        }
        if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Upgrade SiteDeployment to $version")) {
            $previous = Invoke-SiteUpgrade $PackageRoot $moduleRoot $versionPath $stagingRoot $endpoint.ConfigFilePath "$($table.ComputerName)\$DeployUser"
            Write-Host ''
            Write-Host "Upgraded SiteDeployment from $previous to $version; the installed site table was kept." -ForegroundColor Green
            Write-Host "New sessions use $version. No WinRM restart is needed. The old $previous folder can be deleted later."
        }
        return
    }

    if (Test-Path -LiteralPath $versionPath) {
        throw "$versionPath already exists. Use -UpdateSiteTable to change sites, or -Upgrade to install a newer version."
    }
    if (Get-PSSessionConfiguration -Name $script:EndpointName -ErrorAction SilentlyContinue) {
        throw "Endpoint $script:EndpointName is already registered. Use -Upgrade to install a newer version."
    }
    if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Install SiteDeployment $version and register $script:EndpointName")) {
        return
    }
    New-InstallPrivateDirectory $stagingRoot
    $null = New-Item -ItemType Directory -Path $versionPath -Force
    $null = New-Item -ItemType Directory -Path (Join-Path $moduleRoot 'RoleCapabilities') -Force
    Copy-Item -LiteralPath $manifestPath -Destination $versionPath
    Copy-Item -LiteralPath (Join-Path $PackageRoot 'SiteDeployment.psm1') -Destination $versionPath
    Copy-Item -LiteralPath $SiteTablePath -Destination $installedTable
    Copy-Item -LiteralPath (Join-Path $PackageRoot "RoleCapabilities\$script:RoleName.psrc") -Destination (Join-Path $moduleRoot 'RoleCapabilities')

    $principal = "$($table.ComputerName)\$DeployUser"
    $configurationPath = Join-Path $stagingRoot 'SiteDeploy.pssc'
    New-PSSessionConfigurationFile -Path $configurationPath -SessionType RestrictedRemoteServer -RunAsVirtualAccount `
        -RoleDefinitions @{ $principal = @{ RoleCapabilities = $script:RoleName } }
    Assert-InstallRoleDiscovery $configurationPath $principal
    Register-PSSessionConfiguration -Name $script:EndpointName -Path $configurationPath -NoServiceRestart -Force -Confirm:$false | Out-Null
    if ($AllowFromAddress) {
        Add-InstallFirewallRule $AllowFromAddress
        Write-Host "Inbound TCP 5985 allowed from $AllowFromAddress."
    }
    Write-Host ''
    Write-Host "Installed SiteDeployment $version and registered $script:EndpointName for $principal." -ForegroundColor Green
    Write-Host 'Last step: restart WinRM to activate the endpoint (other remote sessions on this server disconnect):'
    Write-Host '    Restart-Service WinRM'
}

if ($MyInvocation.InvocationName -ne '.') {
    Invoke-SiteInstall
}
