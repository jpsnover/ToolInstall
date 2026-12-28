function Get-TIFailure {
    <#
    .SYNOPSIS
        Lists saved failure reports, newest first. They stay on this PC unless you submit them.
    .DESCRIPTION
        ToolInstall saves a report when an install fails for a reason that looks like a problem in
        ToolInstall or its catalog. It keeps the newest 25. The Report property holds the exact text that
        Submit-TIIssue would send.
    .PARAMETER Id
        Returns only the report with this id, such as 20261228-145127-234. The error message of a failed
        install shows the id.
    .EXAMPLE
        Get-TIFailure | Select-Object Id, Status, Title

        Lists the saved reports.
    .EXAMPLE
        (Get-TIFailure)[0].Report

        Shows the full text of the newest report.
    .EXAMPLE
        Get-TIFailure | Where-Object Status -eq 'new'

        Lists the reports that you have not submitted or declined.
    .OUTPUTS
        ToolInstall.Failure. Status is new, declined, duplicate, opened (in your browser) or reported.
    .LINK
        Submit-TIIssue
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
