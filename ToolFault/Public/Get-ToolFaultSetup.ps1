function Get-ToolFaultSetup {
    <#
    .SYNOPSIS
        Lists post-install setup steps and whether each is done, pending or skipped.
    .DESCRIPTION
        With -Name, runs each step's check for that command's tool, so Status reflects the machine now.
        Without -Name, lists every tool with recorded setup state, without running checks.
    #>
    [CmdletBinding()]
    param([Parameter(Position = 0)][string]$Name)

    Initialize-ToolFaultCatalogIndex
    $state = Get-ToolFaultSetupState

    $tools = if (-not [string]::IsNullOrWhiteSpace($Name)) {
        $norm = (Normalize-ToolFaultCommandName -Name $Name).ToLowerInvariant()
        if ($script:CommandIndex.ContainsKey($norm)) { @($script:CommandIndex[$norm]) }
        elseif ($script:ToolIdIndex.ContainsKey($norm)) { @($script:ToolIdIndex[$norm]) }
        else { throw "No catalog tool provides '$Name'." }
    } else {
        @($state.Keys | Where-Object { $script:ToolIdIndex.ContainsKey($_) } | ForEach-Object { $script:ToolIdIndex[$_] })
    }

    foreach ($tool in $tools) {
        foreach ($step in (Get-ToolFaultToolSetupSteps -Tool $tool)) {
            $recorded = $null
            if ($state.ContainsKey($tool.id) -and $state[$tool.id] -is [System.Collections.IDictionary] -and $state[$tool.id].ContainsKey($step.id)) {
                $recorded = $state[$tool.id][$step.id]
            }
            $status = if ($recorded) { [string]$recorded['status'] } else { 'notRun' }
            if (-not [string]::IsNullOrWhiteSpace($Name)) {
                $status = if (Test-ToolFaultSetupCheck -Step $step) { 'done' } elseif ($recorded) { [string]$recorded['status'] } else { 'needed' }
            }
            [pscustomobject]@{
                PSTypeName  = 'ToolFault.SetupStatus'
                Tool        = $tool.id
                Step        = $step.id
                Kind        = $step.kind
                When        = Get-ToolFaultSetupWhen -Step $step
                Description = $step.description
                Status      = $status
                Recorded    = if ($recorded) { [string]$recorded['date'] } else { $null }
            }
        }
    }
}
