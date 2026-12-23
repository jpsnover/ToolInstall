function Invoke-ToolFaultSetup {
    <#
    .SYNOPSIS
        Runs a tool's post-install setup steps now: the ones whose check says they are needed.
    .EXAMPLE
        Invoke-ToolFaultSetup -Name gh
    .EXAMPLE
        Invoke-ToolFaultSetup -Name git -Step git.identity -Force
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Name,
        [string[]]$Step,
        [switch]$Force
    )

    Initialize-ToolFaultCatalogIndex
    $norm = (Normalize-ToolFaultCommandName -Name $Name).ToLowerInvariant()
    $tool = if ($script:CommandIndex.ContainsKey($norm)) { @($script:CommandIndex[$norm])[0] }
            elseif ($script:ToolIdIndex.ContainsKey($norm)) { $script:ToolIdIndex[$norm] }
            else { throw "No catalog tool provides '$Name'." }

    $steps = @(Get-ToolFaultToolSetupSteps -Tool $tool)
    if ($Step) { $steps = @($steps | Where-Object { $_.id -in $Step }) }
    if ($steps.Count -eq 0) {
        Write-Verbose "$($tool.name) has no matching setup steps."
        return
    }

    $cfg = Get-ToolFaultEffectiveConfig -Refresh
    foreach ($s in $steps) {
        $desc = if ($s.description) { $s.description } else { $s.id }
        if (-not $PSCmdlet.ShouldProcess($tool.name, $desc)) { continue }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-ToolFaultSetupStep -Tool $tool -Step $s -Force:$Force -Config $cfg
        $audit = switch ($r.Result) { { $_ -in 'ok', 'alreadyDone' } { 'Ok' } 'failed' { 'Failed' } default { 'Declined' } }
        Write-ToolFaultAuditEntry -Command $norm -Decision "Setup:$($s.id)" -ConsentMode 'Explicit' -Result $audit -ErrorMessage $r.Message -DurationMs ([int]$sw.ElapsedMilliseconds)
        [pscustomobject]@{ PSTypeName = 'ToolFault.SetupResult'; Tool = $tool.id; Step = $r.Id; Result = $r.Result; Message = $r.Message }
    }
}
