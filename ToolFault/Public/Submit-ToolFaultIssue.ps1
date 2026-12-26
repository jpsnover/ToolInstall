function Submit-ToolFaultIssue {
    <#
    .SYNOPSIS
        Files a saved failure as an issue in the ToolFault GitHub repository: the latest one, or the one named by -Id.
    .DESCRIPTION
        Shows the report and asks before anything is sent. The issue is public and is filed from your own GitHub
        account: through gh when it is signed in, otherwise through a pre-filled page in your browser.
        -Force skips the question. If the same failure is already an open issue, its address is returned instead.
    .EXAMPLE
        Submit-ToolFaultIssue
    .EXAMPLE
        Get-ToolFaultFailure | Select-Object -First 2 | Submit-ToolFaultIssue
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Position = 0, ValueFromPipelineByPropertyName)][string]$Id,
        [switch]$Force,
        [switch]$AllowDuplicate
    )
    process {
        if ((Get-ToolFaultEffectiveConfig -Refresh).IssueReportsForbidden) {
            Write-Error 'ToolFault: machine policy does not allow issue reports.'
            return
        }
        $failure = @(Read-ToolFaultFailures | Where-Object { -not $Id -or $_.id -eq $Id }) | Select-Object -First 1
        if ($null -eq $failure) {
            Write-Error $(if ($Id) { "ToolFault: there is no saved failure with the id '$Id'." } else { 'ToolFault: there are no saved failures.' })
            return
        }
        if (-not $PSCmdlet.ShouldProcess($script:IssueRepository, "File issue '$($failure.title)'")) { return }
        if (-not $Force -and -not (Test-ToolFaultInteractive)) {
            Write-Error 'ToolFault: nobody is here to approve the report. Use -Force to file it without asking.'
            return
        }
        $r = Invoke-ToolFaultIssueFlow -Failure $failure -Force:$Force -AllowDuplicate:$AllowDuplicate
        Set-ToolFaultFailureStatus -Failure $failure -Status $r.Status -Url $r.Url
        [pscustomobject]@{ PSTypeName = 'ToolFault.IssueResult'; Id = $failure.id; Title = $failure.title; Status = $r.Status; Url = $r.Url }
    }
}
