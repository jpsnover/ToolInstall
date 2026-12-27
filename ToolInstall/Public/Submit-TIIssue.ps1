function Submit-TIIssue {
    <#
    .SYNOPSIS
        Files a saved failure as an issue in the ToolInstall GitHub repository: the latest one, or the one named by -Id.
    .DESCRIPTION
        Shows the report and asks before anything is sent. The issue is public and is filed from your own GitHub
        account: through gh when it is signed in, otherwise through a pre-filled page in your browser.
        -Force skips the question. If the same failure is already an open issue, its address is returned instead.
    .EXAMPLE
        Submit-TIIssue
    .EXAMPLE
        Get-TIFailure | Select-Object -First 2 | Submit-TIIssue
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Position = 0, ValueFromPipelineByPropertyName)][string]$Id,
        [switch]$Force,
        [switch]$AllowDuplicate
    )
    process {
        if ((Get-TIEffectiveConfig -Refresh).IssueReportsForbidden) {
            Write-Error 'ToolInstall: machine policy does not allow issue reports.'
            return
        }
        $failure = @(Read-TIFailures | Where-Object { -not $Id -or $_.id -eq $Id }) | Select-Object -First 1
        if ($null -eq $failure) {
            Write-Error $(if ($Id) { "ToolInstall: there is no saved failure with the id '$Id'." } else { 'ToolInstall: there are no saved failures.' })
            return
        }
        if (-not $PSCmdlet.ShouldProcess($script:IssueRepository, "File issue '$($failure.title)'")) { return }
        if (-not $Force -and -not (Test-TIInteractive)) {
            Write-Error 'ToolInstall: nobody is here to approve the report. Use -Force to file it without asking.'
            return
        }
        $r = Invoke-TIIssueFlow -Failure $failure -Force:$Force -AllowDuplicate:$AllowDuplicate
        Set-TIFailureStatus -Failure $failure -Status $r.Status -Url $r.Url
        [pscustomobject]@{ PSTypeName = 'ToolInstall.IssueResult'; Id = $failure.id; Title = $failure.title; Status = $r.Status; Url = $r.Url }
    }
}
