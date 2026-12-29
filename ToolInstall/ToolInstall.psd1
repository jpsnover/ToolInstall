@{
    RootModule        = 'ToolInstall.psm1'
    ModuleVersion     = '0.3.10'
    GUID              = '15c113a4-8e18-48b0-831e-a1d8fe0b9f73'
    Author            = 'Jeffrey Snover'
    CompanyName       = 'Jeffrey Snover'
    Copyright         = '(c) 2026 Jeffrey Snover. MIT License.'
    Description       = 'PowerShell module (Windows PowerShell 5.1 and PowerShell 7) that treats a missing command as a page fault: resolves a catalog or index recipe, prompts for consent, installs dependencies and the tool, refreshes PATH, verifies the binary, and resumes execution.'
    PowerShellVersion = '5.1'
    DotNetFrameworkVersion = '4.7.1'
    CompatiblePSEditions = @('Desktop', 'Core')
    FunctionsToExport = @(
        'Enable-TI',
        'Disable-TI',
        'Invoke-TI',
        'Install-Tool',
        'Resolve-TI',
        'Get-TIRecipe',
        'Find-TIRecipe',
        'Test-TIRecipe',
        'Export-TIRecipe',
        'Update-TICatalog',
        'Get-TIUpdate',
        'Update-Tool',
        'Get-TIHistory',
        'Get-TIFailure',
        'Submit-TIIssue',
        'Get-TIConfig',
        'Set-TIConfig',
        'Register-TIResolver',
        'Get-TISetup',
        'Invoke-TISetup',
        'Get-TISetupProfile',
        'Set-TISetupProfile',
        'Export-TISetupProfile',
        'Import-TISetupProfile'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
    FileList          = @(
        'CATALOG.md',
        'LICENSE.txt',
        'ToolInstall.psd1',
        'ToolInstall.psm1',
        'Catalog\linux.json',
        'Catalog\macos.json',
        'Catalog\windows.json',
        'Catalog\windows.setup.json',
        'Private\Audit.ps1',
        'Private\Catalog.ps1',
        'Private\Compat.ps1',
        'Private\Config.ps1',
        'Private\Consent.ps1',
        'Private\Errors.ps1',
        'Private\Handler.ps1',
        'Private\Mechanisms.ps1',
        'Private\PathManager.ps1',
        'Private\Planner.ps1',
        'Private\Platform.ps1',
        'Private\Report.ps1',
        'Private\Resolvers.ps1',
        'Private\Setup.ps1',
        'Private\Typo.ps1',
        'Private\Updates.ps1',
        'Public\Disable-TI.ps1',
        'Public\Enable-TI.ps1',
        'Public\Export-TIRecipe.ps1',
        'Public\Export-TISetupProfile.ps1',
        'Public\Find-TIRecipe.ps1',
        'Public\Get-TIConfig.ps1',
        'Public\Get-TIFailure.ps1',
        'Public\Get-TIHistory.ps1',
        'Public\Get-TIRecipe.ps1',
        'Public\Get-TISetup.ps1',
        'Public\Get-TISetupProfile.ps1',
        'Public\Get-TIUpdate.ps1',
        'Public\Import-TISetupProfile.ps1',
        'Public\Install-Tool.ps1',
        'Public\Invoke-TI.ps1',
        'Public\Invoke-TISetup.ps1',
        'Public\Register-TIResolver.ps1',
        'Public\Resolve-TI.ps1',
        'Public\Set-TIConfig.ps1',
        'Public\Set-TISetupProfile.ps1',
        'Public\Submit-TIIssue.ps1',
        'Public\Test-TIRecipe.ps1',
        'Public\Update-TICatalog.ps1',
        'Public\Update-Tool.ps1'
    )
    PrivateData       = @{
        PSData = @{
            Tags         = @('CommandNotFound', 'PackageManager', 'WinGet', 'Automation', 'CLI', 'ToolInstall', 'PSEdition_Desktop', 'PSEdition_Core', 'Windows')
            ReleaseNotes = '0.3.10: Missing commands in scripts are now offered also when settings were saved by an older version, which had kept the old FaultOrigin Runspace. If you chose Runspace yourself, set it once more. 0.3.9: Changed: a missing command in a script or function that you run now offers to install it too, not only one that you type; Set-TIConfig -FaultOrigin Runspace goes back. If you say no, the script goes on. Find-TIRecipe -Query supports wildcards. Select-Object -First no longer causes an error. 0.3.8: Tools whose winget installer is 32-bit but whose program is 64-bit, such as smartmontools, are no longer reported as failed. Test-TIRecipe uninstalls winget tools without asking. 0.3.7: Get-TIUpdate and Update-Tool find and install newer versions of your tools, with a weekly notice. Update-TICatalog gets the newest catalog, and ToolInstall offers it when a tool is not in yours. Tools that do not fit your version or type of Windows say so. Every error now says what was being done, what went wrong, where, and what to do next; details are in toolinstall.log. Changed: a command that fails ends only that command, not the whole script; use -ErrorAction Stop or try to stop.'
        }
    }
}
