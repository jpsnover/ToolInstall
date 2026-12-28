function Export-TIRecipe {
    <#
    .SYNOPSIS
        Exports what ToolInstall learned about a tool as JSON, ready to propose for the catalog.
    .DESCRIPTION
        ToolInstall records each tool that it installs in a learned catalog on this PC. This command returns
        those entries, with your user name and profile folder removed from paths. Read the result before
        you share it. Without -Id or -Command, it exports every learned entry.
    .PARAMETER Id
        Exports the learned entry with this id. It must be exact; case does not matter.
    .PARAMETER Command
        Exports the learned entries that provide this command. Ignored if you also give -Id.
    .PARAMETER Path
        Also writes the JSON to this file, and replaces the file if it exists.
    .PARAMETER AsObject
        Returns objects instead of JSON text.
    .EXAMPLE
        Export-TIRecipe ripgrep

        Returns the learned entry for ripgrep as JSON.
    .EXAMPLE
        Export-TIRecipe -Command rg -Path .\ripgrep.json

        Writes the entry to a file, for example to attach to a pull request.
    .EXAMPLE
        (Export-TIRecipe -Id ripgrep -AsObject).observations

        Shows the recorded results of installing ripgrep on this PC.
    .OUTPUTS
        System.String with the JSON, or objects with -AsObject.
    .LINK
        Get-TIRecipe
    #>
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
        Write-TIProblem -Goal 'Exporting recipes that this PC learned' -Problem "No learned recipe matches, in '$(Get-TILearnedCatalogPath)'." -NextSteps 'See what was learned: Get-TIRecipe -Layer Learned', 'Install a tool that is not in the catalog first, and export it then'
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
