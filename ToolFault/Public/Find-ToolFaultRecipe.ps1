function Find-ToolFaultRecipe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Query,
        [switch]$IncludeIndex,
        [switch]$IncludeLlm,
        [string]$OS
    )

    $plat = Get-ToolFaultPlatformInfo
    $targetOS = if (-not [string]::IsNullOrWhiteSpace($OS)) { $OS } else { $plat.OS }
    Initialize-ToolFaultCatalogIndex -OS $targetOS

    $q = $Query.Trim()
    $pattern = [regex]::Escape($q)
    $results = [System.Collections.Generic.List[psobject]]::new()
    $seenIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($tool in $script:ToolIdIndex.Values) {
        $score = 0
        foreach ($c in @($tool.commands)) {
            if ($c.Equals($q, [System.StringComparison]::OrdinalIgnoreCase)) { $score = [Math]::Max($score, 100) }
            elseif ($c -match $pattern) { $score = [Math]::Max($score, 80) }
        }
        if ($tool.id.Equals($q, [System.StringComparison]::OrdinalIgnoreCase)) { $score = [Math]::Max($score, 95) }
        elseif ($tool.id -match $pattern) { $score = [Math]::Max($score, 70) }
        if ($tool.name -match $pattern) { $score = [Math]::Max($score, 60) }
        if ($tool.category -match $pattern) { $score = [Math]::Max($score, 40) }
        if ($tool.notes -and $tool.notes -match $pattern) { $score = [Math]::Max($score, 30) }
        foreach ($r in @($tool.recipes)) {
            if ($r.package -match $pattern) { $score = [Math]::Max($score, 75) }
        }

        if ($score -gt 0 -and $seenIds.Add($tool.id)) {
            $results.Add([pscustomobject]@{
                Score  = $score
                Source = $tool.CatalogLayer
                Tool   = $tool
            })
        }
    }

    $cfg = Get-ToolFaultEffectiveConfig
    if ($IncludeIndex -and ('Index' -in @($cfg.Resolvers))) {
        foreach ($cand in (Invoke-ToolFaultIndexResolver -CommandName $q -Platform $plat -Config $cfg)) {
            if ($seenIds.Add($cand.Tool.id)) {
                $results.Add([pscustomobject]@{ Score = 50; Source = 'Index'; Tool = $cand.Tool })
            }
        }
    }
    if ($IncludeLlm -and ('Llm' -in @($cfg.Resolvers))) {
        foreach ($cand in (Invoke-ToolFaultLlmResolver -CommandName $q -Platform $plat -Config $cfg)) {
            if ($seenIds.Add($cand.Tool.id)) {
                $results.Add([pscustomobject]@{ Score = 25; Source = 'Llm'; Tool = $cand.Tool })
            }
        }
    }

    return @($results | Sort-Object Score -Descending | ForEach-Object { $_.Tool })
}
