function Get-ToolFaultRecipe {
    [CmdletBinding(DefaultParameterSetName = 'All')]
    param(
        [Parameter(ParameterSetName = 'ByCommand', Position = 0)][string]$Command,
        [Parameter(ParameterSetName = 'ById')][string]$Id,
        [ValidateSet('All', 'Shipped', 'Learned')][string]$Layer = 'All',
        [string]$Category,
        [string]$Mechanism,
        [string]$OS
    )

    $targetOS = if (-not [string]::IsNullOrWhiteSpace($OS)) { $OS } else { (Get-ToolFaultPlatformInfo).OS }
    Initialize-ToolFaultCatalogIndex -OS $targetOS

    $sourceList = switch ($Layer) {
        'Shipped' { @($script:ShippedTools) }
        'Learned' { @($script:LearnedTools) }
        default   { @($script:ToolIdIndex.Values) }
    }

    if ($PSCmdlet.ParameterSetName -eq 'ByCommand' -and -not [string]::IsNullOrWhiteSpace($Command)) {
        $norm = Normalize-ToolFaultCommandName -Name $Command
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
