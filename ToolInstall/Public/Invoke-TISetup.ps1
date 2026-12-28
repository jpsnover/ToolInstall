function Invoke-TISetup {
    <#
    .SYNOPSIS
        Runs the setup that a tool still needs, such as an identity, a sign-in or a profile line.
    .DESCRIPTION
        Checks each setup step of the tool and runs the ones that are not done. A sign-in uses the tool's own
        command in your terminal, and ToolInstall never sees the password or token. A step that needs you is
        left pending if nobody is at the keyboard. The tool must be installed already.

        If the Setup setting is Skip, every step is skipped; see Set-TIConfig.
    .PARAMETER Name
        The command or catalog id of a tool, such as gh. It must be exact; case does not matter.
    .PARAMETER Step
        Runs only these steps. Get-TISetup shows their names, such as git.identity.
    .PARAMETER Force
        Runs the steps even if they are already done, for example to change your answers.
    .PARAMETER WhatIf
        Lists the tool's setup steps, without running them.
    .PARAMETER Confirm
        Asks before each step.
    .EXAMPLE
        Invoke-TISetup -Name gh

        Signs in to GitHub if gh is not signed in yet.
    .EXAMPLE
        Invoke-TISetup -Name git -Step git.identity -Force

        Sets your git name and email again, even if they are already set.
    .EXAMPLE
        Invoke-TISetup starship -WhatIf

        Lists the setup steps of starship.
    .OUTPUTS
        ToolInstall.SetupResult. Result is ok, alreadyDone, skipped, pending or failed, and Message says why.
    .LINK
        Get-TISetup
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Name,
        [string[]]$Step,
        [switch]$Force
    )
    # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
    trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }

    Initialize-TICatalogIndex
    $norm = (Normalize-TICommandName -Name $Name).ToLowerInvariant()
    $tool = if ($script:CommandIndex.ContainsKey($norm)) { @($script:CommandIndex[$norm])[0] }
            elseif ($script:ToolIdIndex.ContainsKey($norm)) { $script:ToolIdIndex[$norm] }
            else { throw (New-TIError -Goal "Finding the setup steps of '$Name'" -Problem "No catalog tool has the command or id '$Name'." -NextSteps "Search for the right name: Find-TIRecipe -Query '$Name'", 'Get the newest catalog, which may have it: Update-TICatalog' -Category ObjectNotFound -TargetObject $Name -ErrorId ToolIdNotFound) }

    $steps = @(Get-TIToolSetupSteps -Tool $tool)
    if ($Step) { $steps = @($steps | Where-Object { $_.id -in $Step }) }
    if ($steps.Count -eq 0) {
        Write-Verbose "$($tool.name) has no matching setup steps."
        return
    }

    $cfg = Get-TIEffectiveConfig -Refresh
    foreach ($s in $steps) {
        $desc = if ($s.description) { $s.description } else { $s.id }
        if (-not $PSCmdlet.ShouldProcess($tool.name, $desc)) { continue }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-TISetupStep -Tool $tool -Step $s -Force:$Force -Config $cfg
        $audit = switch ($r.Result) { { $_ -in 'ok', 'alreadyDone' } { 'Ok' } 'failed' { 'Failed' } default { 'Declined' } }
        Write-TIAuditEntry -Command $norm -Decision "Setup:$($s.id)" -ConsentMode 'Explicit' -Result $audit -ErrorMessage $r.Message -DurationMs ([int]$sw.ElapsedMilliseconds)
        [pscustomobject]@{ PSTypeName = 'ToolInstall.SetupResult'; Tool = $tool.id; Step = $r.Id; Result = $r.Result; Message = $r.Message }
    }
}
