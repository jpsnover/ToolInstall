function Get-TIHistory {
    <#
    .SYNOPSIS
        Shows what ToolInstall did on this PC: each command it handled, the decision and the result.
    .DESCRIPTION
        Reads the audit log in ToolInstall's data folder, oldest entry first. If you give several filters,
        an entry must match all of them. The arguments that you typed after a command are never logged.
    .PARAMETER Command
        Returns only entries for this command, such as rg. It must be the exact name; case does not matter.
    .PARAMETER Last
        Returns only this many of the newest matching entries.
    .PARAMETER Since
        Returns only entries from this date and time or later, in your local time.
    .PARAMETER Result
        Returns only entries with this result:

        - Ok: the tool was installed, or a setup step was done.
        - Failed: it could not be found, installed or checked.
        - Declined: you said no.
        - Cancelled: you stopped it, or declined elevation.
        - Blocked: ToolInstall did not try, for example because of policy, a likely typo, or nobody at the keyboard.
        - Error: something unexpected went wrong in ToolInstall.
    .EXAMPLE
        Get-TIHistory -Last 5

        Shows the five newest entries.
    .EXAMPLE
        Get-TIHistory -Command rg | Select-Object timestamp, decision, result, error

        Shows what happened each time rg was missing.
    .EXAMPLE
        Get-TIHistory -Result Failed -Since (Get-Date).AddDays(-7)

        Shows the failures of the last seven days.
    .OUTPUTS
        ToolInstall.AuditEntry, with properties such as timestamp, command, decision, commandsRun, result and error.
    .LINK
        Get-TIFailure
    #>
    [CmdletBinding()]
    param(
        [string]$Command,
        [int]$Last,
        [datetime]$Since,
        [ValidateSet('Ok', 'Failed', 'Declined', 'Cancelled', 'Blocked', 'Error')][string]$Result
    )
    # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
    trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }

    $entries = Read-TIAuditEntries

    if (-not [string]::IsNullOrWhiteSpace($Command)) {
        $norm = Normalize-TICommandName -Name $Command
        $entries = @($entries | Where-Object {
            $_.command.Equals($norm, [System.StringComparison]::OrdinalIgnoreCase) -or
            (@($_.additionalCommands) -contains $norm)
        })
    }

    if ($PSBoundParameters.ContainsKey('Since')) {
        $sinceUtc = $Since.ToUniversalTime()
        $entries = @($entries | Where-Object {
            try { [DateTime]::Parse($_.timestamp).ToUniversalTime() -ge $sinceUtc } catch { Write-TIFallback 'A history entry has a time that cannot be read' 'the other entries' $_; $false }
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
