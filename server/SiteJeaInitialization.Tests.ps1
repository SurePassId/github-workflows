[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('site-jea-tests-' + [guid]::NewGuid().ToString('N'))
$originalModulePath = $env:PSModulePath
$expectedFunctions = @('New-SiteUpload', 'Add-SiteUploadChunk', 'Complete-SiteDeployment',
    'Remove-SiteUpload', 'Get-SiteBackup', 'Restore-SiteDeployment')
try {
    $modulePath = Join-Path $fixture 'Modules'
    $moduleRoot = Join-Path $modulePath 'SiteDeployment'
    $versionPath = Join-Path $moduleRoot '1.0.0'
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
        'C:\Program Files\WindowsPowerShell\Modules\SiteDeployment\1.0.0\SiteDeployment.psd1', $manifestPath)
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
