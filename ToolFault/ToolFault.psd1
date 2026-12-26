@{
    RootModule        = 'ToolFault.psm1'
    ModuleVersion     = '0.3.0'
    GUID              = '9a8b7c6d-5e4f-4a3b-9c2d-1e0f8a7b6c5d'
    Author            = 'Jeffrey Snover'
    CompanyName       = 'Jeffrey Snover'
    Copyright         = '(c) 2026 Jeffrey Snover. MIT License.'
    Description       = 'PowerShell module (Windows PowerShell 5.1 and PowerShell 7) that treats a missing command as a page fault: resolves a catalog or index recipe, prompts for consent, installs dependencies and the tool, refreshes PATH, verifies the binary, and resumes execution.'
    PowerShellVersion = '5.1'
    DotNetFrameworkVersion = '4.7.1'
    CompatiblePSEditions = @('Desktop', 'Core')
    FunctionsToExport = @(
        'Enable-ToolFault',
        'Disable-ToolFault',
        'Invoke-ToolFault',
        'Install-Tool',
        'Resolve-ToolFault',
        'Get-ToolFaultRecipe',
        'Find-ToolFaultRecipe',
        'Test-ToolFaultRecipe',
        'Export-ToolFaultRecipe',
        'Update-ToolFaultCatalog',
        'Get-ToolFaultHistory',
        'Get-ToolFaultFailure',
        'Submit-ToolFaultIssue',
        'Get-ToolFaultConfig',
        'Set-ToolFaultConfig',
        'Register-ToolFaultResolver',
        'Get-ToolFaultSetup',
        'Invoke-ToolFaultSetup',
        'Get-ToolFaultSetupProfile',
        'Set-ToolFaultSetupProfile',
        'Export-ToolFaultSetupProfile',
        'Import-ToolFaultSetupProfile'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
    FileList          = @(
        'CATALOG.md',
        'LICENSE.txt',
        'ToolFault.psd1',
        'ToolFault.psm1',
        'Catalog\linux.json',
        'Catalog\macos.json',
        'Catalog\windows.json',
        'Catalog\windows.setup.json',
        'Private\Audit.ps1',
        'Private\Catalog.ps1',
        'Private\Compat.ps1',
        'Private\Config.ps1',
        'Private\Consent.ps1',
        'Private\Handler.ps1',
        'Private\Mechanisms.ps1',
        'Private\PathManager.ps1',
        'Private\Planner.ps1',
        'Private\Platform.ps1',
        'Private\Report.ps1',
        'Private\Resolvers.ps1',
        'Private\Setup.ps1',
        'Private\Typo.ps1',
        'Public\Disable-ToolFault.ps1',
        'Public\Enable-ToolFault.ps1',
        'Public\Export-ToolFaultRecipe.ps1',
        'Public\Export-ToolFaultSetupProfile.ps1',
        'Public\Find-ToolFaultRecipe.ps1',
        'Public\Get-ToolFaultConfig.ps1',
        'Public\Get-ToolFaultFailure.ps1',
        'Public\Get-ToolFaultHistory.ps1',
        'Public\Get-ToolFaultRecipe.ps1',
        'Public\Get-ToolFaultSetup.ps1',
        'Public\Get-ToolFaultSetupProfile.ps1',
        'Public\Import-ToolFaultSetupProfile.ps1',
        'Public\Install-Tool.ps1',
        'Public\Invoke-ToolFault.ps1',
        'Public\Invoke-ToolFaultSetup.ps1',
        'Public\Register-ToolFaultResolver.ps1',
        'Public\Resolve-ToolFault.ps1',
        'Public\Set-ToolFaultConfig.ps1',
        'Public\Set-ToolFaultSetupProfile.ps1',
        'Public\Submit-ToolFaultIssue.ps1',
        'Public\Test-ToolFaultRecipe.ps1',
        'Public\Update-ToolFaultCatalog.ps1'
    )
    PrivateData       = @{
        PSData = @{
            Tags         = @('CommandNotFound', 'PackageManager', 'WinGet', 'Automation', 'CLI', 'ToolFault', 'PSEdition_Desktop', 'PSEdition_Core', 'Windows')
            ReleaseNotes = '0.3.0: runs on Windows PowerShell 5.1 as well as PowerShell 7.4 and later; Install-Tool installs catalog tools by id without prompts; in an administrator session a missing winget is added automatically, and otherwise ToolFault explains how to add it; failures can be reported as GitHub issues after you review the text (Get-ToolFaultFailure, Submit-ToolFaultIssue); catalog files carry their own version; a package manager that cannot start no longer blocks a recipe; profile edits keep the file encoding.'
        }
    }
}
