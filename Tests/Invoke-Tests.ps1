<#
.SYNOPSIS
    Runs the ToolInstall Pester suite. Pinned to Pester 5.x (Pester 6.2 on the dev machine fails even trivial tests).
#>
[CmdletBinding()]
param([string]$Output = 'Normal')
$pester = Get-Module -ListAvailable Pester | Where-Object { $_.Version.Major -eq 5 } | Sort-Object Version -Descending | Select-Object -First 1
if (-not $pester) { throw 'Pester 5.x is required: Install-Module Pester -RequiredVersion 5.7.1 -Scope CurrentUser' }
Import-Module $pester.Path -Force
$cfg = New-PesterConfiguration
$cfg.Run.Path = $PSScriptRoot
$cfg.Run.PassThru = $true
$cfg.Output.Verbosity = $Output
$r = Invoke-Pester -Configuration $cfg
if ($r.FailedCount -gt 0) { exit 1 }
