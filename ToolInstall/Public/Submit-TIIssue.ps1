function Submit-TIIssue {
    <#
    .SYNOPSIS
        Files a saved failure as an issue in the ToolInstall GitHub repository.
    .DESCRIPTION
        Shows the report and asks before anything is sent. The issue is public and is filed from your own
        GitHub account: through gh when it is signed in, otherwise through a pre-filled page in your browser,
        where you make the final click. If the same failure is already an open issue, its address is
        returned instead.

        User names, computer names, profile paths, email addresses and common token formats are removed
        from the report, but check the text yourself before you agree.
    .PARAMETER Id
        The id of the report to file, from Get-TIFailure. The default is the newest one.
    .PARAMETER Force
        Files the report without asking. Use it only when you have read the report.
    .PARAMETER AllowDuplicate
        Files a new issue without looking for an open one about the same failure.
    .PARAMETER WhatIf
        Shows the title of the issue that would be filed, without sending anything.
    .PARAMETER Confirm
        Asks once more before the report is shown.
    .EXAMPLE
        Submit-TIIssue

        Shows the newest report and asks whether to file it.
    .EXAMPLE
        Submit-TIIssue -Id 20261228-145127-234

        Does the same for one particular report.
    .EXAMPLE
        Get-TIFailure | Select-Object -First 2 | Submit-TIIssue

        Goes through the two newest reports, and asks about each.
    .INPUTS
        Objects with an Id property, such as those from Get-TIFailure.
    .OUTPUTS
        ToolInstall.IssueResult, with the properties Id, Title, Status and Url.
    .LINK
        Get-TIFailure
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Position = 0, ValueFromPipelineByPropertyName)][string]$Id,
        [switch]$Force,
        [switch]$AllowDuplicate
    )
    process {
        if ((Get-TIEffectiveConfig -Refresh).IssueReportsForbidden) {
            Write-Error -ErrorRecord (New-TIError -Goal 'Reporting a failure on GitHub' -Problem "Machine policy ($(Get-TIPolicyPath)) does not allow issue reports (ForbidIssueReports)." -NextSteps 'See the policy: Get-TIConfig -IncludePolicy', 'Send the details to whoever manages this PC: Get-TIFailure' -ErrorId PolicyForbids -Category PermissionDenied)
            return
        }
        $failure = @(Read-TIFailures | Where-Object { -not $Id -or $_.id -eq $Id }) | Select-Object -First 1
        if ($null -eq $failure) {
            Write-Error -ErrorRecord (New-TIError -Goal 'Reporting a failure on GitHub' -Problem $(if ($Id) { "There is no saved failure with the id '$Id' in '$(Get-TIFailureDir)'." } else { "There are no saved failures in '$(Get-TIFailureDir)'." }) -NextSteps 'See the saved failures and their ids: Get-TIFailure', "Or write an issue yourself: https://github.com/$($script:IssueRepository)/issues" -ErrorId FailureNotFound -Category ObjectNotFound -TargetObject $Id)
            return
        }
        if (-not $PSCmdlet.ShouldProcess($script:IssueRepository, "File issue '$($failure.title)'")) { return }
        if (-not $Force -and -not (Test-TIInteractive)) {
            Write-Error -ErrorRecord (New-TIError -Goal "Reporting the failure '$($failure.id)' on GitHub" -Problem 'The report will be public, and nobody is here to approve it in this session.' -NextSteps "Read it first: Get-TIFailure -Id $($failure.id)", 'Then file it without a question by adding -Force' -ErrorId NobodyToAsk -Category PermissionDenied)
            return
        }
        $r = Invoke-TIIssueFlow -Failure $failure -Force:$Force -AllowDuplicate:$AllowDuplicate
        Set-TIFailureStatus -Failure $failure -Status $r.Status -Url $r.Url
        [pscustomobject]@{ PSTypeName = 'ToolInstall.IssueResult'; Id = $failure.id; Title = $failure.title; Status = $r.Status; Url = $r.Url }
    }
}
