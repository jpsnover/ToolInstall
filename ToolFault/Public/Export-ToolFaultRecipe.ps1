function Export-ToolFaultRecipe {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string]$Id,
        [string]$Command,
        [string]$Path,
        [switch]$AsObject
    )

    Initialize-ToolFaultCatalogIndex -Force
    $entries = @($script:LearnedTools)

    if (-not [string]::IsNullOrWhiteSpace($Id)) {
        $entries = @($entries | Where-Object { $_.id.Equals($Id, [System.StringComparison]::OrdinalIgnoreCase) })
    } elseif (-not [string]::IsNullOrWhiteSpace($Command)) {
        $norm = Normalize-ToolFaultCommandName -Name $Command
        $entries = @($entries | Where-Object {
            $m = $false
            foreach ($c in @($_.commands)) {
                if ($c.Equals($norm, [System.StringComparison]::OrdinalIgnoreCase)) { $m = $true; break }
            }
            $m
        })
    }

    if ($entries.Count -eq 0) {
        Write-Warning 'ToolFault: No matching learned recipes found to export.'
        return $null
    }

    $sanitized = @(foreach ($e in $entries) { ConvertTo-ToolFaultSanitizedExport -Entry $e })
    $payload = if ($sanitized.Count -eq 1) { $sanitized[0] } else { $sanitized }

    if (-not [string]::IsNullOrWhiteSpace($Path)) {
        $jsonOut = $payload | ConvertTo-Json -Depth 15
        Set-Content -LiteralPath $Path -Value $jsonOut -Encoding utf8
    }

    if ($AsObject) {
        return $payload
    }
    return ($payload | ConvertTo-Json -Depth 15)
}
