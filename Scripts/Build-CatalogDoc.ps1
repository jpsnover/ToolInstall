<#
.SYNOPSIS
    Generates ToolInstall/CATALOG.md from ToolInstall/Catalog/windows.json.
#>
[CmdletBinding()]
param(
    [string]$CatalogPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'ToolInstall\Catalog\windows.json'),
    [string]$OutputPath  = (Join-Path (Split-Path -Parent $PSScriptRoot) 'ToolInstall\CATALOG.md')
)

$data = Get-Content -LiteralPath $CatalogPath -Raw -Encoding utf8 | ConvertFrom-Json
$sb = [System.Text.StringBuilder]::new()

$null = $sb.AppendLine('# ToolInstall Shipped Catalog (Windows)')
$null = $sb.AppendLine()
$null = $sb.AppendLine("Generated from ``Catalog/windows.json`` (version $($data.version), schema $($data.schema), date $($data.generated)).")
$null = $sb.AppendLine()
$null = $sb.AppendLine("$($data.description)")
$null = $sb.AppendLine()
$null = $sb.AppendLine("## Summary")
$null = $sb.AppendLine()
$null = $sb.AppendLine("- **Tools**: $($data.tools.Count)")
$uniqueCmds = ($data.tools | ForEach-Object { $_.commands } | Select-Object -Unique).Count
$null = $sb.AppendLine("- **Unique commands**: $uniqueCmds")
$arm64Count = ($data.tools | Where-Object { $_.recipes | Where-Object { $_.arch -contains 'arm64' } }).Count
$null = $sb.AppendLine("- **Native ARM64 packages**: $arm64Count")
$null = $sb.AppendLine()
$null = $sb.AppendLine('## Tools')
$null = $sb.AppendLine()
$null = $sb.AppendLine('| Tool | Commands | Category | Mechanism | Package | Architectures | Scopes | Path Hints |')
$null = $sb.AppendLine('| --- | --- | --- | --- | --- | --- | --- | --- |')

foreach ($t in ($data.tools | Sort-Object id)) {
    $cmds = (@($t.commands) | ForEach-Object { "``$_``" }) -join ', '
    foreach ($r in @($t.recipes)) {
        $archs = (@($r.arch) -join ', ')
        $scopes = if (@($r.scopes).Count -gt 0) { (@($r.scopes) -join ', ') } else { '*installer decides*' }
        $hints = if ($r.path -and $r.path.hints -and @($r.path.hints).Count -gt 0) {
            (@($r.path.hints) | ForEach-Object { "``$_``" }) -join '<br>'
        } else {
            '*discovered*'
        }
        $null = $sb.AppendLine("| $($t.name) (``$($t.id)``) | $cmds | $($t.category) | $($r.mechanism) | ``$($r.package)`` | $archs | $scopes | $hints |")
    }
}

# Post-install setup declarations, from Catalog/<os>.setup.json beside the catalog
$setupPath = Join-Path (Split-Path -Parent $CatalogPath) (([System.IO.Path]::GetFileNameWithoutExtension($CatalogPath)) + '.setup.json')
if (Test-Path -LiteralPath $setupPath) {
    $setupDoc = Get-Content -LiteralPath $setupPath -Raw -Encoding utf8 | ConvertFrom-Json
    $names = @{}
    foreach ($t in $data.tools) { $names[$t.id] = $t.name }
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('## Post-install setup')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('Steps ToolInstall runs after install when their check says they are needed. `install` steps join the consent prompt; `beforeResume` steps run before the first resume; `onFailure` steps run when the tool fails with a matching error.')
    $null = $sb.AppendLine()
    $null = $sb.AppendLine('| Tool | Step | Kind | When | Does |')
    $null = $sb.AppendLine('| --- | --- | --- | --- | --- |')
    foreach ($prop in ($setupDoc.setup.PSObject.Properties | Sort-Object Name)) {
        foreach ($st in @($prop.Value)) {
            $tn = if ($names.ContainsKey($prop.Name)) { $names[$prop.Name] } else { $prop.Name }
            $null = $sb.AppendLine("| $tn | ``$($st.id)`` | $($st.kind) | $($st.when) | $($st.description) |")
        }
    }
}

Set-Content -LiteralPath $OutputPath -Value $sb.ToString() -Encoding utf8
Write-Host "Generated $OutputPath ($($data.tools.Count) tools)."
