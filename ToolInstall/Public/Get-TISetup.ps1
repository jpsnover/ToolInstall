function Get-TISetup {
    <#
    .SYNOPSIS
        Lists the setup steps of a tool, and whether each one is done.
    .DESCRIPTION
        Some tools need more than an install: git needs your name, gh needs a sign-in, starship needs a line
        in your profile. With -Name, each step is checked now. Without it, the command lists the steps of
        every tool that has recorded setup on this PC, with the last recorded status, and checks nothing.
    .PARAMETER Name
        The command or catalog id of a tool, such as gh. It must be exact; case does not matter.
    .EXAMPLE
        Get-TISetup git

        Checks whether git has the setup that it needs.
    .EXAMPLE
        Get-TISetup | Where-Object Status -eq 'pending'

        Lists the setup that is still waiting for you.
    .OUTPUTS
        ToolInstall.SetupStatus. Status is done, needed, pending, skipped, failed or notRun. When says when
        ToolInstall offers the step: install, beforeResume or onFailure.
    .LINK
        Invoke-TISetup
    #>
    [CmdletBinding()]
    param([Parameter(Position = 0)][string]$Name)
    # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
    trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }

    Initialize-TICatalogIndex
    $state = Get-TISetupState

    $tools = if (-not [string]::IsNullOrWhiteSpace($Name)) {
        $norm = (Normalize-TICommandName -Name $Name).ToLowerInvariant()
        if ($script:CommandIndex.ContainsKey($norm)) { @($script:CommandIndex[$norm]) }
        elseif ($script:ToolIdIndex.ContainsKey($norm)) { @($script:ToolIdIndex[$norm]) }
        else { throw (New-TIError -Goal "Finding the setup steps of '$Name'" -Problem "No catalog tool has the command or id '$Name'." -NextSteps "Search for the right name: Find-TIRecipe -Query '$Name'", 'Get the newest catalog, which may have it: Update-TICatalog' -Category ObjectNotFound -TargetObject $Name -ErrorId ToolIdNotFound) }
    } else {
        @($state.Keys | Where-Object { $script:ToolIdIndex.ContainsKey($_) } | ForEach-Object { $script:ToolIdIndex[$_] })
    }

    foreach ($tool in $tools) {
        foreach ($step in (Get-TIToolSetupSteps -Tool $tool)) {
            $recorded = $null
            if ($state.ContainsKey($tool.id) -and $state[$tool.id] -is [System.Collections.IDictionary] -and $state[$tool.id].ContainsKey($step.id)) {
                $recorded = $state[$tool.id][$step.id]
            }
            $status = if ($recorded) { [string]$recorded['status'] } else { 'notRun' }
            if (-not [string]::IsNullOrWhiteSpace($Name)) {
                $status = if (Test-TISetupCheck -Step $step) { 'done' } elseif ($recorded) { [string]$recorded['status'] } else { 'needed' }
            }
            [pscustomobject]@{
                PSTypeName  = 'ToolInstall.SetupStatus'
                Tool        = $tool.id
                Step        = $step.id
                Kind        = $step.kind
                When        = Get-TISetupWhen -Step $step
                Description = $step.description
                Status      = $status
                Recorded    = if ($recorded) { [string]$recorded['date'] } else { $null }
            }
        }
    }
}
