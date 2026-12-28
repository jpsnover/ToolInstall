function Resolve-TI {
    <#
    .SYNOPSIS
        Shows the plan for a missing command, without installing anything.
    .DESCRIPTION
        Works out what ToolInstall would do if you typed the command: which tool provides it, what has to be
        installed first, for whom and how. Use it to check a plan or to see why a command cannot be installed.

        If the catalog does not know the command, it is looked up in the package indexes, and by the
        language model if you set one up. That uses the network. In a session with nobody at the keyboard
        this happens only with -AllowUnknownSearch.
    .PARAMETER Name
        The command to plan for, as you would type it but without arguments, such as tsc.
    .PARAMETER Scope
        Plans an install for CurrentUser or AllUsers. The default is the scope set with Set-TIConfig.
    .PARAMETER AdditionalCommands
        More commands to include in the same plan, as when one pipeline uses several missing tools.
    .PARAMETER SkipNetwork
        Uses only the catalog on this PC. A command that it does not have gives a plan with no steps.
    .PARAMETER AllowUnknownSearch
        Allows the network lookup in a session with nobody at the keyboard, such as a scheduled task.
    .EXAMPLE
        Resolve-TI tsc

        Shows the plan for tsc.
    .EXAMPLE
        (Resolve-TI tsc).Steps | Select-Object Order, ToolName, Mechanism, Package, Scope

        Lists the steps in order. Node.js comes first if it is not installed yet.
    .EXAMPLE
        Resolve-TI jq -AdditionalCommands rg, fd

        Makes one plan for three commands.
    .EXAMPLE
        Resolve-TI some-tool -SkipNetwork | Select-Object CanProceed, Reason

        Says whether the local catalog can install a command and, if not, why.
    .OUTPUTS
        ToolInstall.Plan. CanProceed says whether it can be installed, Reason says why not, Steps lists the
        installs in order, and AmbiguousChoices lists the tools to choose from if there are several.
    .LINK
        Invoke-TI
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Name,
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope,
        [string[]]$AdditionalCommands = @(),
        [switch]$SkipNetwork,
        [switch]$AllowUnknownSearch
    )
    # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
    trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }

    $cfg = Get-TIEffectiveConfig -Refresh
    $plat = Get-TIPlatformInfo
    $effectiveScope = if ($PSBoundParameters.ContainsKey('Scope')) { $Scope } else { $cfg.Scope }

    $allCmds = @($Name) + @($AdditionalCommands)
    $skipNet = [bool]$SkipNetwork -or (-not $AllowUnknownSearch -and -not (Test-TIInteractive))

    return (New-TIPlan -Commands $allCmds -Scope $effectiveScope -Platform $plat -Config $cfg -SkipNetwork:$skipNet)
}
