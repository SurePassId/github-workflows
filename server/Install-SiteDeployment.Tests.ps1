[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Install-SiteDeployment.ps1')
$script:passed = 0
$script:fixture = Join-Path ([IO.Path]::GetTempPath()) ('site-install-tests-' + [guid]::NewGuid().ToString('N'))

function Assert-Test {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw "ASSERTION: $Message"
    }
}

function Test-InstallAdministrator { return $script:isAdmin }
function Get-InstallHostState { return [pscustomobject]@{ ComputerName = $script:computerName; Edition = $script:edition; Is64Bit = $true } }
function Get-InstallWinRmState { return [pscustomobject]@{ Running = $script:winRmRunning; ListenerCount = $script:listeners } }
function Get-InstallUser {
    param($Name)
    if (-not $script:userExists) {
        return $null
    }
    return [pscustomobject]@{ Name = $Name; Sid = 'S-1-5-21-1-2-3-1001'; Enabled = $true }
}
function Get-InstallGroupMemberSids {
    param($GroupSid)
    if ($GroupSid -eq 'S-1-5-32-544' -and $script:userIsAdmin) {
        return @('S-1-5-21-1-2-3-1001')
    }
    return @('S-1-5-21-1-2-3-500')
}
function Get-InstallUserRightEntries {
    param($Right)
    if ($script:denied) {
        return @('Guest', 'S-1-5-21-1-2-3-1001')
    }
    return @('Guest')
}
function Get-InstallIisSites {
    param($Path)
    if ($script:iisMatches -eq 0) {
        return @()
    }
    return @(1..$script:iisMatches | ForEach-Object { [pscustomobject]@{ Name = "site$_"; ChildCount = $script:childCount } })
}
function Get-InstallTreeBytes { param($Path); return 100MB }
function Get-InstallFreeBytes { param($Path); return $script:freeBytes }

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    $script:isAdmin = $true
    $script:computerName = 'PRODUCT-SUP-01'
    $script:edition = 'Desktop'
    $script:winRmRunning = $true
    $script:listeners = 1
    $script:userExists = $true
    $script:userIsAdmin = $false
    $script:denied = $true
    $script:iisMatches = 1
    $script:childCount = 0
    $script:freeBytes = 10GB
    $sitePath = Join-Path $script:fixture 'iis_sites\documentation'
    $null = New-Item -ItemType Directory -Path $sitePath -Force
    $script:table = [pscustomobject]@{
        ComputerName = 'PRODUCT-SUP-01'
        Sites = [ordered]@{ docs = [pscustomobject]@{ Name = 'docs'; Path = $sitePath } }
    }
    try {
        & $Body
        $script:passed++
        Write-Host "PASS $Name"
    } catch {
        throw "FAIL $Name : $($_.Exception.Message)"
    }
}

try {
    Test-Case 'shipped package and site table validate' {
        $table = Read-InstallSiteTable (Join-Path $PSScriptRoot 'SiteDeployment\SiteDeployment.psd1') (Join-Path $PSScriptRoot 'SiteDeployment\sites\product-sup-01.psd1')
        Assert-Test ($table.ComputerName -ceq 'PRODUCT-SUP-01' -and $table.Sites.Contains('docs')) 'Shipped table.'
        $role = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'SiteDeployment\RoleCapabilities\SurePassIDSiteDeployer.psrc')
        $version = (Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'SiteDeployment\SiteDeployment.psd1')).ModuleVersion
        Assert-Test ($role.ModulesToImport[0] -ceq "C:\Program Files\WindowsPowerShell\Modules\SiteDeployment\$version\SiteDeployment.psd1") 'Role and manifest versions agree.'
    }
    Test-Case 'a ready server reports no problems' {
        $problems = @(Get-InstallProblems $script:table 'github-deploy')
        Assert-Test ($problems.Count -eq 0) "Unexpected: $($problems -join ' | ')"
    }
    foreach ($case in @(
            @{ Name = 'not elevated'; Set = { $script:isAdmin = $false }; Expect = 'elevated' },
            @{ Name = 'PowerShell 7'; Set = { $script:edition = 'Core' }; Expect = 'Windows PowerShell 5.1' },
            @{ Name = 'wrong computer'; Set = { $script:computerName = 'OTHER-HOST' }; Expect = "site table is for 'PRODUCT-SUP-01'" },
            @{ Name = 'WinRM stopped'; Set = { $script:winRmRunning = $false }; Expect = 'Enable-PSRemoting' },
            @{ Name = 'no listener'; Set = { $script:listeners = 0 }; Expect = 'winrm quickconfig' },
            @{ Name = 'missing account'; Set = { $script:userExists = $false }; Expect = 'does not exist' },
            @{ Name = 'account is an administrator'; Set = { $script:userIsAdmin = $true }; Expect = 'Administrators group' },
            @{ Name = 'logon not denied'; Set = { $script:denied = $false }; Expect = 'Deny log on locally' },
            @{ Name = 'no IIS site'; Set = { $script:iisMatches = 0 }; Expect = 'found 0' },
            @{ Name = 'IIS child application'; Set = { $script:childCount = 1 }; Expect = 'child applications' },
            @{ Name = 'low disk'; Set = { $script:freeBytes = 100MB }; Expect = 'backups need' })) {
        Test-Case "reports: $($case.Name)" {
            & $case.Set
            $problems = @(Get-InstallProblems $script:table 'github-deploy')
            Assert-Test (@($problems | Where-Object { $_ -match [regex]::Escape($case.Expect) }).Count -ge 1) "Expected '$($case.Expect)'; got: $($problems -join ' | ')"
        }
    }
    Test-Case 'all problems are reported together' {
        $script:isAdmin = $false
        $script:userIsAdmin = $true
        $script:freeBytes = 1
        Assert-Test (@(Get-InstallProblems $script:table 'github-deploy').Count -eq 3) 'Three problems at once.'
    }
    $script:upgradeRoot = Join-Path $script:fixture 'upgrade'
    function New-UpgradeFixture {
        if (Test-Path -LiteralPath $script:upgradeRoot) {
            Remove-Item -LiteralPath $script:upgradeRoot -Recurse -Force
        }
        $script:moduleRoot = Join-Path $script:upgradeRoot 'Modules\SiteDeployment'
        $script:staging = Join-Path $script:upgradeRoot 'staging'
        $oldVersion = Join-Path $script:moduleRoot '1.0.0'
        $null = New-Item -ItemType Directory -Path $oldVersion, (Join-Path $script:moduleRoot 'RoleCapabilities'), $script:staging
        [IO.File]::WriteAllText((Join-Path $oldVersion 'SiteTable.psd1'), '@{ Installed = $true }')
        [IO.File]::WriteAllText((Join-Path $script:moduleRoot 'RoleCapabilities\SurePassIDSiteDeployer.psrc'),
            "@{ ModulesToImport = @('$oldVersion\SiteDeployment.psd1') }")
        $script:package = Join-Path $PSScriptRoot 'SiteDeployment'
        $script:packageVersion = [string](Import-PowerShellDataFile -LiteralPath (Join-Path $script:package 'SiteDeployment.psd1')).ModuleVersion
        $script:newVersion = Join-Path $script:moduleRoot $script:packageVersion
    }
    Test-Case 'upgrade installs the new version beside the old one, keeps the installed site table, and swaps the role' {
        New-UpgradeFixture
        function Assert-InstallRoleDiscovery { param($ConfigurationPath, $Principal) }
        $previous = Invoke-SiteUpgrade $script:package $script:moduleRoot $script:newVersion $script:staging 'endpoint.pssc' 'PRODUCT-SUP-01\github-deploy'
        Assert-Test ($previous -ceq '1.0.0') 'Previous version reported.'
        Assert-Test ((Get-Content -LiteralPath (Join-Path $script:newVersion 'SiteTable.psd1') -Raw) -match 'Installed') 'Installed table carried over.'
        Assert-Test ((Test-Path (Join-Path $script:newVersion 'SiteDeployment.psm1')) -and (Test-Path (Join-Path $script:moduleRoot '1.0.0'))) 'Both versions present.'
        $role = Get-Content -LiteralPath (Join-Path $script:moduleRoot 'RoleCapabilities\SurePassIDSiteDeployer.psrc') -Raw
        Assert-Test ($role -match ('\\' + [regex]::Escape($script:packageVersion) + '\\SiteDeployment\.psd1')) 'Role points to the new version.'
        Assert-Test (@(Get-ChildItem -LiteralPath $script:staging -Filter 'SurePassIDSiteDeployer.*.psrc').Count -eq 1) 'Old role saved.'
    }
    Test-Case 'a failed upgrade restores the previous role and removes the new version' {
        New-UpgradeFixture
        function Assert-InstallRoleDiscovery { param($ConfigurationPath, $Principal); throw 'role did not load' }
        $caught = $null
        try {
            Invoke-SiteUpgrade $script:package $script:moduleRoot $script:newVersion $script:staging 'endpoint.pssc' 'PRODUCT-SUP-01\github-deploy'
        } catch {
            $caught = $_.Exception.Message
        }
        Assert-Test ($caught -match 'previous version is still active') "Failure reported: $caught"
        $role = Get-Content -LiteralPath (Join-Path $script:moduleRoot 'RoleCapabilities\SurePassIDSiteDeployer.psrc') -Raw
        Assert-Test ($role -match '\\1\.0\.0\\SiteDeployment\.psd1' -and -not (Test-Path -LiteralPath $script:newVersion)) 'Rolled back.'
    }
    Test-Case 'upgrade refuses when the package version is already active' {
        New-UpgradeFixture
        $caught = $null
        try {
            Invoke-SiteUpgrade $script:package $script:moduleRoot (Join-Path $script:moduleRoot '1.0.0') $script:staging 'endpoint.pssc' 'x'
        } catch {
            $caught = $_.Exception.Message
        }
        Assert-Test ($caught -match 'already the active version') "Refused: $caught"
    }
    Write-Host "RESULT: $script:passed installer readiness tests passed; no system changes made."
} finally {
    if ([IO.Path]::GetDirectoryName($script:fixture) -ieq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($script:fixture) -cmatch '^site-install-tests-[a-f0-9]{32}$' -and
        (Test-Path -LiteralPath $script:fixture)) {
        Remove-Item -LiteralPath $script:fixture -Recurse -Force
    }
}
