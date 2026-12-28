#Requires -Version 7.0
<#
.SYNOPSIS
    Builds the release copy of the ToolInstall module: one .psm1 with every script inlined.
.DESCRIPTION
    The source module dot-sources 36 files at import. Inlining them into the .psm1 cuts about 0.15 s from
    every new PowerShell session that imports ToolInstall. The release copy is what gets published:

        ./Scripts/Build-Module.ps1
        Publish-PSResource -Path ./out/ToolInstall -Repository PSGallery -ApiKey ...

    Development and tests keep using the source layout in ./ToolInstall.
#>
[CmdletBinding()]
param(
    [string]$SourcePath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'ToolInstall'),
    [string]$OutputPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'out\ToolInstall')
)

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path -LiteralPath $SourcePath).Path
if (Test-Path -LiteralPath $OutputPath) { Remove-Item -LiteralPath $OutputPath -Recurse -Force }
New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null

$psm1 = Get-Content -LiteralPath (Join-Path $source 'ToolInstall.psm1') -Raw
$loaderStart = $psm1.IndexOf('# Load private implementation files in deterministic order')
$loaderEnd = $psm1.IndexOf('# Initialize in-memory state')
if ($loaderStart -lt 0 -or $loaderEnd -lt $loaderStart) { throw 'Could not find the loader section in ToolInstall.psm1.' }

# Same order the source loader uses: the private list, then public files by name.
$orderMatch = [regex]::Match($psm1, '\$privateOrder = @\((?<list>[^)]*)\)')
$privateOrder = [regex]::Matches($orderMatch.Groups['list'].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value }
$files = @($privateOrder | ForEach-Object { Join-Path (Join-Path $source 'Private') $_ }) +
         @(Get-ChildItem -LiteralPath (Join-Path $source 'Public') -Filter '*.ps1' | Sort-Object Name | ForEach-Object FullName)

$sb = [System.Text.StringBuilder]::new()
$null = $sb.Append($psm1.Substring(0, $loaderStart))
$null = $sb.AppendLine('# ---- Inlined by Scripts/Build-Module.ps1; edit the files under ToolInstall/Private and ToolInstall/Public ----')
foreach ($f in $files) {
    $rel = [System.IO.Path]::GetRelativePath($source, $f)
    $null = $sb.AppendLine("#region $rel")
    $null = $sb.AppendLine((Get-Content -LiteralPath $f -Raw).TrimEnd())
    $null = $sb.AppendLine("#endregion $rel")
    $null = $sb.AppendLine()
}
$null = $sb.Append($psm1.Substring($loaderEnd))

$errors = $null
$null = [System.Management.Automation.Language.Parser]::ParseInput($sb.ToString(), [ref]$null, [ref]$errors)
if ($errors.Count -gt 0) { throw "The inlined module does not parse: $($errors[0].Message) (line $($errors[0].Extent.StartLineNumber))" }
[System.IO.File]::WriteAllText((Join-Path $OutputPath 'ToolInstall.psm1'), $sb.ToString(), [System.Text.UTF8Encoding]::new($false))

# Data files ship as they are.
foreach ($item in 'Catalog', 'CATALOG.md', 'LICENSE.txt') {
    Copy-Item -LiteralPath (Join-Path $source $item) -Destination $OutputPath -Recurse
}

# Manifest: same content, FileList rewritten for the release layout.
$released = Get-ChildItem -LiteralPath $OutputPath -Recurse -File | ForEach-Object { [System.IO.Path]::GetRelativePath($OutputPath, $_.FullName) }
$released = @('ToolInstall.psd1') + @($released) | Sort-Object { ($_ -split '[\\/]').Count }, { $_ }
$psd1 = Get-Content -LiteralPath (Join-Path $source 'ToolInstall.psd1') -Raw
$list = ($released | ForEach-Object { "        '$_'" }) -join ",`r`n"
$psd1 = [regex]::Replace($psd1, '(?s)FileList\s*=\s*@\(.*?\)', "FileList          = @(`r`n$list`r`n    )")
[System.IO.File]::WriteAllText((Join-Path $OutputPath 'ToolInstall.psd1'), $psd1, [System.Text.UTF8Encoding]::new($false))

$null = Test-ModuleManifest -Path (Join-Path $OutputPath 'ToolInstall.psd1')
Write-Host "Built $OutputPath ($($files.Count) scripts inlined, $($released.Count) files)."
