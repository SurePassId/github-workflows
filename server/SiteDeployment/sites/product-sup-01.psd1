# Site table for product-sup-01. The installer copies this file to SiteTable.psd1 beside the
# installed module; Install-SiteDeployment.ps1 -UpdateSiteTable replaces only that copy.
@{
    ComputerName = 'PRODUCT-SUP-01'
    Sites = @{
        # docs.surepassid.com. The IIS site is found by its physical path.
        docs = @{
            Path = 'E:\iis_sites\documentation'
            Mode = 'StaticMirror'
            BackupPrefix = 'docs'
            # Top-level items with these names are never created, changed, deleted or restored.
            ProtectedDirectoryPattern = '^20\d{2}$'
            ProtectedFiles = @('status.html')
            RequiredFiles = @('index.html')
        }
    }
}
