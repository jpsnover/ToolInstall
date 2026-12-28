function Get-TIUpdate {
    <#
    .SYNOPSIS
        Lists the installed tools that have a newer version. It changes nothing.
    .DESCRIPTION
        Asks the package managers (winget, npm, uv and .NET) which of your tools have updates. It takes a few
        seconds. To install the updates, use Update-Tool.

        By default it covers the tools that ToolInstall installed on this PC. With -All it covers every tool in
        the catalog, however you installed it. Programs that are not in the catalog are never listed.

        No output means that there are no updates. If a package manager cannot answer, there is a warning.
        Tools that you pinned in winget, and tools whose version winget cannot tell, are not listed.
    .PARAMETER Id
        Looks only for these tools, whoever installed them. Give catalog ids, or commands that only one tool
        provides, such as rg for ripgrep.
    .PARAMETER All
        Includes catalog tools that ToolInstall did not install.
    .EXAMPLE
        Get-TIUpdate

        Lists updates for the tools that ToolInstall installed.
    .EXAMPLE
        Get-TIUpdate -All | Where-Object Major

        Lists only major version changes, which are the most likely to break something, for all catalog tools.
    .EXAMPLE
        Get-TIUpdate jq, gh | Update-Tool

        Updates jq and GitHub CLI if they have updates. It asks first.
    .OUTPUTS
        ToolInstall.Update, with the properties Id, Name, Current, Available, Note, Mechanism, Package, Major,
        Held and InstalledByToolInstall.
    .LINK
        Update-Tool
    #>
    [CmdletBinding(DefaultParameterSetName = 'Id')]
    param(
        [Parameter(Position = 0, ParameterSetName = 'Id')][string[]]$Id,
        [Parameter(ParameterSetName = 'All')][switch]$All
    )
    # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
    trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }
    $cfg = Get-TIEffectiveConfig -Refresh
    Initialize-TICatalogIndex
    $ids = @(foreach ($i in @($Id | Where-Object { $_ })) { Resolve-TIUpdateId -Name $i })
    if ($Id -and $ids.Count -eq 0) { return }
    $targets = @(Get-TIUpdateTargets -Ids $ids -All:$All -Config $cfg)
    if ($targets.Count -eq 0 -and -not $Id -and -not $All) {
        Write-TIProblem -Goal 'Checking for updates' -Problem "ToolInstall has no record of installing a tool on this PC, in '$(Get-TILearnedCatalogPath)'." -NextSteps 'Check every catalog tool on this PC: Get-TIUpdate -All', 'Or name the tools: Get-TIUpdate git, node'
        return
    }
    $failed = [ordered]@{}
    Find-TIToolUpdate -Targets $targets -Config $cfg -Failed $failed
    foreach ($m in $failed.Keys) { Write-TIProblem -Goal "Checking for updates with $m" -Problem (Get-TIErrorProblem $failed[$m]) -NextSteps (Get-TIErrorSteps $failed[$m] -Default "Run $m yourself and read its output") -ErrorRecord $failed[$m] }
}
