<#
.SYNOPSIS
    Runs the ToolInstall Pester suite. Pinned to Pester 5.x (Pester 6.2 on the dev machine fails even trivial tests).
#>
[CmdletBinding()]
param([string]$Output = 'Normal')
$pester = Get-Module -ListAvailable Pester | Where-Object { $_.Version.Major -eq 5 } | Sort-Object Version -Descending | Select-Object -First 1
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'ToolInstall/Private/Errors.ps1')
if (-not $pester) { throw (New-TIError -Goal 'Running the tests' -Problem "Pester 5 is not installed. Found: $(@(Get-Module -ListAvailable Pester | ForEach-Object { $_.Version }) -join ', ')." -NextSteps 'Install-Module Pester -RequiredVersion 5.7.1 -Scope CurrentUser') }
Import-Module $pester.Path -Force
$cfg = New-PesterConfiguration
$cfg.Run.Path = $PSScriptRoot
$cfg.Run.PassThru = $true
$cfg.Output.Verbosity = $Output
$r = Invoke-Pester -Configuration $cfg
if ($env:GITHUB_ACTIONS) {
    foreach ($t in $r.Failed) {
        $why = "$($t.ExpandedPath)`n$(@($t.ErrorRecord)[0])" -replace '%', '%25' -replace "`r", '' -replace "`n", '%0A'
        Write-Host "::error title=Test failed::$why"
    }
    Write-Host "::notice title=PowerShell $($PSVersionTable.PSVersion)::$($r.PassedCount) passed, $($r.FailedCount) failed, $($r.SkippedCount) skipped"
}
# A container that fails to load runs no tests, so its failures are not in FailedCount.
if ($r.Result -ne 'Passed') { exit 1 }
