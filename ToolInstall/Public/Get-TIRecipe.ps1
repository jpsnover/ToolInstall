function Get-TIRecipe {
    <#
    .SYNOPSIS
        Gets catalog entries by exact command, id, category or install method.
    .DESCRIPTION
        Returns the catalog entries that match every filter you give, sorted by id. Without filters it
        returns the whole catalog. All filters need the exact value, but case does not matter and wildcards
        are not supported. To search for part of a name, or with wildcards, use Find-TIRecipe.
    .PARAMETER Command
        The command you would type, such as rg. More than one tool can provide the same command.
    .PARAMETER Id
        The catalog id of the tool, such as ripgrep.
    .PARAMETER Layer
        Which catalog to read. Shipped is the one that comes with the module or from Update-TICatalog.
        Learned is what ToolInstall recorded on this PC. All, the default, is both together.
    .PARAMETER Category
        Returns only tools in this category, such as ai, cloud, data, kubernetes or security.
    .PARAMETER Mechanism
        Returns only tools that can be installed this way: winget, npm, uv or dotnet-tool.
    .PARAMETER OS
        Reads the catalog for another operating system. The default is this one. Only windows has a
        catalog today.
    .EXAMPLE
        Get-TIRecipe rg

        Gets the tools that provide the command rg.
    .EXAMPLE
        (Get-TIRecipe -Id ripgrep).recipes

        Shows how ripgrep is installed: the package, its architectures and what it needs.
    .EXAMPLE
        Get-TIRecipe -Category kubernetes | Select-Object id, name, commands

        Lists the Kubernetes tools.
    .EXAMPLE
        Get-TIRecipe -Mechanism npm -Category ai

        Lists the AI tools that are installed with npm.
    .EXAMPLE
        Get-TIRecipe | Group-Object category -NoElement | Sort-Object Count -Descending

        Lists every category and how many tools it has.
    .EXAMPLE
        Get-TIRecipe -Layer Learned

        Shows what ToolInstall has learned from installs on this PC.
    .OUTPUTS
        Catalog entries, with properties such as id, name, category, commands and recipes.
    .LINK
        Find-TIRecipe
    #>
    [CmdletBinding(DefaultParameterSetName = 'All')]
    param(
        [Parameter(ParameterSetName = 'ByCommand', Position = 0)][string]$Command,
        [Parameter(ParameterSetName = 'ById')][string]$Id,
        [ValidateSet('All', 'Shipped', 'Learned')][string]$Layer = 'All',
        [string]$Category,
        [string]$Mechanism,
        [string]$OS
    )

    $targetOS = if (-not [string]::IsNullOrWhiteSpace($OS)) { $OS } else { (Get-TIPlatformInfo).OS }
    Initialize-TICatalogIndex -OS $targetOS

    $sourceList = switch ($Layer) {
        'Shipped' { @($script:ShippedTools) }
        'Learned' { @($script:LearnedTools) }
        default   { @($script:ToolIdIndex.Values) }
    }

    if ($PSCmdlet.ParameterSetName -eq 'ByCommand' -and -not [string]::IsNullOrWhiteSpace($Command)) {
        $norm = Normalize-TICommandName -Name $Command
        $sourceList = @($sourceList | Where-Object {
            $matched = $false
            foreach ($c in @($_.commands)) {
                if ($c.Equals($norm, [System.StringComparison]::OrdinalIgnoreCase)) { $matched = $true; break }
            }
            $matched
        })
    } elseif ($PSCmdlet.ParameterSetName -eq 'ById' -and -not [string]::IsNullOrWhiteSpace($Id)) {
        $sourceList = @($sourceList | Where-Object { $_.id.Equals($Id, [System.StringComparison]::OrdinalIgnoreCase) })
    }

    if (-not [string]::IsNullOrWhiteSpace($Category)) {
        $sourceList = @($sourceList | Where-Object { $_.category -and $_.category.Equals($Category, [System.StringComparison]::OrdinalIgnoreCase) })
    }

    if (-not [string]::IsNullOrWhiteSpace($Mechanism)) {
        $sourceList = @($sourceList | Where-Object {
            $has = $false
            foreach ($r in @($_.recipes)) {
                if ($r.mechanism -and $r.mechanism.Equals($Mechanism, [System.StringComparison]::OrdinalIgnoreCase)) { $has = $true; break }
            }
            $has
        })
    }

    return @($sourceList | Sort-Object id)
}
