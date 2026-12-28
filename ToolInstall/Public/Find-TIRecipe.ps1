function Find-TIRecipe {
    <#
    .SYNOPSIS
        Searches the catalog for tools, by command, id, name, package, category or notes.
    .DESCRIPTION
        Returns the tools that contain the text you give, best match first. Nothing is installed.
        Pipe the result to Install-Tool, or use an id from it. Use Get-TIRecipe instead when you know the
        exact command or id.

        Matches are ranked in this order: the command is exactly the text, the id is exactly the text, a
        command contains it, the package contains it, the id contains it, the name contains it, the
        category contains it, the notes contain it.
    .PARAMETER Query
        The text to look for. It is plain text, not a pattern or a query language:

        - A tool matches if the text appears anywhere in one of these: its commands, id, name, package,
          category or notes. So kube finds kubectl, kubens and minikube.
        - Case does not matter. KUBE and kube give the same result.
        - Wildcards and regular expressions are not supported. The characters * ? . [ ] stand for
          themselves, so kube* finds nothing. Use kube.
        - Several words are one phrase, in that order. Put them in quotes: 'azure cli'. There is no AND,
          OR or NOT, and no field prefix such as name:. To narrow a result, pipe it to Where-Object.
        - Spaces at the start and end are ignored.

        With -IncludeIndex or -IncludeLlm, use the exact name of a command, such as rg, because the text
        is also looked up as a command name.
    .PARAMETER IncludeIndex
        Also looks for packages by command, in winget, or in scoop if winget has none. winget also returns
        commands that only contain the text. This uses the network and is slower. These results are not in the reviewed catalog. Their
        category is discovered, and Install-Tool does not install them; use Invoke-TI with the command name.
    .PARAMETER IncludeLlm
        Also asks the language model that you set up with Register-TIResolver or Set-TIConfig -LlmConfig.
        The text is sent to it. Only packages that a package index confirms are returned. Without a model
        set up, this does nothing.
    .PARAMETER OS
        Searches the catalog for another operating system. The default is this one. Only windows has a
        catalog today.
    .EXAMPLE
        Find-TIRecipe kube

        Finds every tool with kube anywhere in its command, id, name, package, category or notes.
    .EXAMPLE
        Find-TIRecipe -Query 'azure cli'

        Finds the phrase azure cli. The quotes keep the two words together.
    .EXAMPLE
        Find-TIRecipe -Query rg | Select-Object -First 1

        Returns the best match for the command rg, which is ripgrep.
    .EXAMPLE
        Find-TIRecipe -Query security | Select-Object id, name, commands

        Lists the tools in the security category, and others that mention security.
    .EXAMPLE
        Find-TIRecipe -Query BurntSushi

        Searches by publisher. It works because winget package names start with the publisher.
    .EXAMPLE
        Find-TIRecipe -Query kube | Where-Object commands -like 'kubect*'

        Narrows the result with a wildcard. -Query itself does not support them.
    .EXAMPLE
        Find-TIRecipe -Query tiger-sqlcmd -IncludeIndex

        Also looks in winget. This finds TigerSqlCmd, which is not in the catalog.
    .OUTPUTS
        Catalog entries, with properties such as id, name, category, commands and recipes.
    .LINK
        Get-TIRecipe
    .LINK
        Install-Tool
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Query,
        [switch]$IncludeIndex,
        [switch]$IncludeLlm,
        [string]$OS
    )

    $plat = Get-TIPlatformInfo
    $targetOS = if (-not [string]::IsNullOrWhiteSpace($OS)) { $OS } else { $plat.OS }
    Initialize-TICatalogIndex -OS $targetOS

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

    $cfg = Get-TIEffectiveConfig
    if ($IncludeIndex -and ('Index' -in @($cfg.Resolvers))) {
        foreach ($cand in (Invoke-TIIndexResolver -CommandName $q -Platform $plat -Config $cfg)) {
            if ($seenIds.Add($cand.Tool.id)) {
                $results.Add([pscustomobject]@{ Score = 50; Source = 'Index'; Tool = $cand.Tool })
            }
        }
    }
    if ($IncludeLlm -and ('Llm' -in @($cfg.Resolvers))) {
        foreach ($cand in (Invoke-TILlmResolver -CommandName $q -Platform $plat -Config $cfg)) {
            if ($seenIds.Add($cand.Tool.id)) {
                $results.Add([pscustomobject]@{ Score = 25; Source = 'Llm'; Tool = $cand.Tool })
            }
        }
    }

    return @($results | Sort-Object Score -Descending | ForEach-Object { $_.Tool })
}
