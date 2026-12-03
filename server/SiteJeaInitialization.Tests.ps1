[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('site-jea-tests-' + [guid]::NewGuid().ToString('N'))
$originalModulePath = $env:PSModulePath
$expectedFunctions = @('New-SiteUpload', 'Add-SiteUploadChunk', 'Complete-SiteDeployment',
    'Remove-SiteUpload', 'Get-SiteBackup', 'Restore-SiteDeployment')
try {
    $version = [string](Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'SiteDeployment\SiteDeployment.psd1')).ModuleVersion
    $modulePath = Join-Path $fixture 'Modules'
    $moduleRoot = Join-Path $modulePath 'SiteDeployment'
    $versionPath = Join-Path $moduleRoot $version
    $rolesPath = Join-Path $moduleRoot 'RoleCapabilities'
    $null = [IO.Directory]::CreateDirectory($versionPath)
    $null = [IO.Directory]::CreateDirectory($rolesPath)
    foreach ($fileName in @('SiteDeployment.psd1', 'SiteDeployment.psm1')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot "SiteDeployment\$fileName") -Destination $versionPath
    }
    $manifestPath = (Join-Path $versionPath 'SiteDeployment.psd1').Replace("'", "''")
    $roleName = 'SiteInitializationProbe' + [guid]::NewGuid().ToString('N')
    $roleContent = [IO.File]::ReadAllText(
        (Join-Path $PSScriptRoot 'SiteDeployment\RoleCapabilities\SurePassIDSiteDeployer.psrc')).Replace(
        'C:\Program Files\WindowsPowerShell\Modules\SiteDeployment\' + $version + '\SiteDeployment.psd1', $manifestPath)
    [IO.File]::WriteAllText((Join-Path $rolesPath "$roleName.psrc"), $roleContent)
    $configPath = Join-Path $fixture 'Probe.pssc'
    New-PSSessionConfigurationFile -Path $configPath -SessionType RestrictedRemoteServer `
        -RoleDefinitions @{ 'Fixture-Principal' = @{ RoleCapabilities = $roleName } }
    $env:PSModulePath = $modulePath + ';' + $originalModulePath
    $roleFilter = [Func[string, bool]] { param($principalName) return $principalName -ceq 'Fixture-Principal' }
    $state = [Management.Automation.Runspaces.InitialSessionState]::CreateFromSessionConfigurationFile($configPath, $roleFilter)
    $runspace = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($state)
    try {
        $runspace.Open()
        $pipeline = [Management.Automation.PowerShell]::Create()
        try {
            $pipeline.Runspace = $runspace
            $null = $pipeline.AddCommand('Get-Command')
            $commands = @($pipeline.Invoke())
            if ($pipeline.HadErrors) {
                throw ($pipeline.Streams.Error | Out-String)
            }
            foreach ($expected in $expectedFunctions) {
                if ($expected -notin $commands.Name) {
                    throw "Missing constrained command: $expected"
                }
            }
            foreach ($forbidden in @('Test-ModuleManifest', 'Import-Module', 'Invoke-Expression', 'Get-Content',
                    'Remove-Item', 'Copy-Item', 'Import-PowerShellDataFile', 'Invoke-SiteMirror', 'Get-SiteTable')) {
                if ($forbidden -in $commands.Name) {
                    throw "Unexpected exposed command: $forbidden"
                }
            }
            if ($runspace.SessionStateProxy.LanguageMode -ne 'NoLanguage') {
                throw 'Constrained language mode changed.'
            }
        } finally {
            $pipeline.Dispose()
        }
    } finally {
        $runspace.Dispose()
    }

    # Module code may call only commands the restricted session actually loads. Commands that Windows
    # PowerShell 5.1 implements as script functions (Import-PowerShellDataFile, Get-FileHash, ...) are not.
    $moduleAst = [Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $PSScriptRoot 'SiteDeployment\SiteDeployment.psm1'), [ref]$null, [ref]$null)
    $defined = @($moduleAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) |
            ForEach-Object Name)
    $used = @($moduleAst.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
    $available = @($state.Commands | ForEach-Object Name)
    # Loaded at run time by the module itself with Import-Module WebAdministration.
    $webAdministration = @('Get-Website', 'Get-WebApplication', 'Get-WebVirtualDirectory')
    $external = @($used | Where-Object { $_ -notin $defined })
    $missing = @($external | Where-Object { $_ -notin $available -and $_ -notin $webAdministration })
    if ($missing.Count) {
        throw "Module calls commands the restricted session does not load: $($missing -join ', ')"
    }
    # RestrictedRemoteServer replaces Select-Object, Measure-Object, Get-Command and others with proxy
    # functions that drop most parameters (no -Skip, -Last, ...), and module code resolves to those proxies.
    $proxied = @($state.Commands | Where-Object { $_ -is [Management.Automation.Runspaces.SessionStateFunctionEntry] } |
            ForEach-Object Name)
    $shadowed = @($external | Where-Object { $_ -in $proxied })
    if ($shadowed.Count) {
        throw "Module calls commands the restricted session replaces with limited proxies: $($shadowed -join ', ')"
    }
    Write-Host "PASS every command the module calls ($($external.Count) external) exists in the restricted session, unproxied."
    Write-Host 'PASS exact-path import opens a constrained runspace with the six site functions and nothing else administrative.'
    Write-Host 'RESULT: 1 native constrained-runspace initialization test passed; no WinRM, upload or IIS operation.'
} finally {
    $env:PSModulePath = $originalModulePath
    if ([IO.Path]::GetDirectoryName($fixture) -ine [IO.Path]::GetTempPath().TrimEnd('\') -or
        [IO.Path]::GetFileName($fixture) -cnotmatch '^site-jea-tests-[a-f0-9]{32}$') {
        throw 'Unsafe test cleanup.'
    }
    if (Test-Path -LiteralPath $fixture) {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
