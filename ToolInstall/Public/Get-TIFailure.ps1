function Get-TIFailure {
    <#
    .SYNOPSIS
        Lists saved failure reports, newest first. They stay on this machine unless you submit them.
    .EXAMPLE
        (Get-TIFailure)[0].Report
    #>
    [CmdletBinding()]
    param([Parameter(Position = 0)][string]$Id)

    foreach ($f in (Read-TIFailures)) {
        if ($Id -and $f.id -ne $Id) { continue }
        [pscustomobject]@{
            PSTypeName  = 'ToolInstall.Failure'
            Id          = $f.id
            Date        = $f.date
            Title       = $f.title
            Status      = $f.status
            Url         = $f.url
            Fingerprint = $f.fingerprint
            Report      = Get-TIIssueText -Failure $f
        }
    }
}
