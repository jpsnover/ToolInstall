function Export-TIRecipe {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string]$Id,
        [string]$Command,
        [string]$Path,
        [switch]$AsObject
    )

    Initialize-TICatalogIndex -Force
    $entries = @($script:LearnedTools)

    if (-not [string]::IsNullOrWhiteSpace($Id)) {
        $entries = @($entries | Where-Object { $_.id.Equals($Id, [System.StringComparison]::OrdinalIgnoreCase) })
    } elseif (-not [string]::IsNullOrWhiteSpace($Command)) {
        $norm = Normalize-TICommandName -Name $Command
        $entries = @($entries | Where-Object {
            $m = $false
            foreach ($c in @($_.commands)) {
                if ($c.Equals($norm, [System.StringComparison]::OrdinalIgnoreCase)) { $m = $true; break }
            }
            $m
        })
    }

    if ($entries.Count -eq 0) {
        Write-Warning 'ToolInstall: No matching learned recipes found to export.'
        return $null
    }

    $sanitized = @(foreach ($e in $entries) { ConvertTo-TISanitizedExport -Entry $e })
    $payload = if ($sanitized.Count -eq 1) { $sanitized[0] } else { $sanitized }

    if (-not [string]::IsNullOrWhiteSpace($Path)) {
        $jsonOut = $payload | ConvertTo-Json -Depth 15
        Write-TIUtf8File -Path $Path -Text $jsonOut
    }

    if ($AsObject) {
        return $payload
    }
    return ($payload | ConvertTo-Json -Depth 15)
}
