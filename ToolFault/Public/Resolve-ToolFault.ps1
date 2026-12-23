function Resolve-ToolFault {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Name,
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope,
        [string[]]$AdditionalCommands = @(),
        [switch]$SkipNetwork,
        [switch]$AllowUnknownSearch
    )

    $cfg = Get-ToolFaultEffectiveConfig -Refresh
    $plat = Get-ToolFaultPlatformInfo
    $effectiveScope = if ($PSBoundParameters.ContainsKey('Scope')) { $Scope } else { $cfg.Scope }

    $allCmds = @($Name) + @($AdditionalCommands)
    $skipNet = [bool]$SkipNetwork -or (-not $AllowUnknownSearch -and -not (Test-ToolFaultInteractive))

    return (New-ToolFaultPlan -Commands $allCmds -Scope $effectiveScope -Platform $plat -Config $cfg -SkipNetwork:$skipNet)
}
