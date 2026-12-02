@{
    RootModule = 'SiteDeployment.psm1'
    ModuleVersion = '1.0.0'
    GUID = 'ab19a7a2-0829-4651-9d17-207c308a2dd6'
    PowerShellVersion = '5.1'
    Description = 'Restricted static-site publishing with protected items, pre-publish backups and on-demand restore.'
    FunctionsToExport = @('New-SiteUpload', 'Add-SiteUploadChunk', 'Complete-SiteDeployment',
        'Remove-SiteUpload', 'Get-SiteBackup', 'Restore-SiteDeployment')
    CmdletsToExport = @()
    VariablesToExport = @()
    AliasesToExport = @()
}
