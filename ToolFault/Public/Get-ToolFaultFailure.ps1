function Get-ToolFaultFailure {
    <#
    .SYNOPSIS
        Lists saved failure reports, newest first. They stay on this machine unless you submit them.
    .EXAMPLE
        (Get-ToolFaultFailure)[0].Report
    #>
    [CmdletBinding()]
    param([Parameter(Position = 0)][string]$Id)

    foreach ($f in (Read-ToolFaultFailures)) {
        if ($Id -and $f.id -ne $Id) { continue }
        [pscustomobject]@{
            PSTypeName  = 'ToolFault.Failure'
            Id          = $f.id
            Date        = $f.date
            Title       = $f.title
            Status      = $f.status
            Url         = $f.url
            Fingerprint = $f.fingerprint
            Report      = Get-ToolFaultIssueText -Failure $f
        }
    }
}
