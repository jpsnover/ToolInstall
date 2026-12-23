function Get-ToolFaultHistory {
    [CmdletBinding()]
    param(
        [string]$Command,
        [int]$Last,
        [datetime]$Since,
        [ValidateSet('Ok', 'Failed', 'Declined', 'Cancelled', 'Blocked', 'Error')][string]$Result
    )

    $entries = Read-ToolFaultAuditEntries

    if (-not [string]::IsNullOrWhiteSpace($Command)) {
        $norm = Normalize-ToolFaultCommandName -Name $Command
        $entries = @($entries | Where-Object {
            $_.command.Equals($norm, [System.StringComparison]::OrdinalIgnoreCase) -or
            (@($_.additionalCommands) -contains $norm)
        })
    }

    if ($PSBoundParameters.ContainsKey('Since')) {
        $sinceUtc = $Since.ToUniversalTime()
        $entries = @($entries | Where-Object {
            try { [DateTime]::Parse($_.timestamp).ToUniversalTime() -ge $sinceUtc } catch { $false }
        })
    }

    if (-not [string]::IsNullOrWhiteSpace($Result)) {
        $entries = @($entries | Where-Object { $_.result -and $_.result.Equals($Result, [System.StringComparison]::OrdinalIgnoreCase) })
    }

    if ($PSBoundParameters.ContainsKey('Last') -and $Last -gt 0 -and $entries.Count -gt $Last) {
        $entries = @($entries | Select-Object -Last $Last)
    }

    return $entries
}
