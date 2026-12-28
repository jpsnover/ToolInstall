function Update-Tool {
    <#
    .SYNOPSIS
        Updates installed tools to their newest versions, or keeps tools at the version they have.
    .DESCRIPTION
        Finds the updates, shows them and asks once. Then it updates each tool with the package manager that
        installed it, checks that the tool still works, and asks the package manager whether the new version
        is really there.

        With no ids it updates the tools that ToolInstall installed on this PC. If one update fails, the others
        still run. Close a tool before you update it, because most cannot be replaced while they run.

        Windows may ask for administrator permission for tools that are installed for all users. PowerShell 7
        and Windows Terminal are skipped when you run this from them, because the update would close the window.
    .PARAMETER Id
        The tools to update, whoever installed them. Give catalog ids, or commands that only one tool provides,
        such as rg for ripgrep. It accepts the output of Get-TIUpdate.
    .PARAMETER All
        Updates every tool in the catalog that has an update, including tools that ToolInstall did not install.
    .PARAMETER Force
        Updates without asking. Needed in scripts and other sessions where nobody can answer.
    .PARAMETER Hold
        Keeps these tools at the version they have: Update-Tool skips them, and there are no notices about
        them. Other programs can still update them. This changes no tool.
    .PARAMETER Unhold
        Ends the hold on these tools.
    .PARAMETER WhatIf
        Shows which updates would be installed, without installing them.
    .PARAMETER Confirm
        Asks about each update separately, instead of once for all.
    .EXAMPLE
        Update-Tool

        Shows the updates for the tools that ToolInstall installed, and installs them if you agree.
    .EXAMPLE
        Update-Tool jq, gh

        Updates only jq and GitHub CLI.
    .EXAMPLE
        Update-Tool -All -WhatIf

        Shows what would be updated among all the catalog tools on this PC.
    .EXAMPLE
        Update-Tool -Hold node

        Keeps Node.js at its version until you run Update-Tool -Unhold node.
    .OUTPUTS
        ToolInstall.UpdateResult for each update, with the properties Id, Name, Status, From, To, Message,
        Mechanism and Package. Status is Updated, Failed, Skipped, or Unchanged when the update ran but the
        package manager still reports the old version. Hold and Unhold return nothing.
    .LINK
        Get-TIUpdate
    .LINK
        Get-TIHistory
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Id')]
    param(
        [Parameter(Position = 0, ParameterSetName = 'Id', ValueFromPipeline, ValueFromPipelineByPropertyName)][string[]]$Id,
        [Parameter(Mandatory, ParameterSetName = 'All')][switch]$All,
        [Parameter(ParameterSetName = 'Id')][Parameter(ParameterSetName = 'All')][switch]$Force,
        [Parameter(Mandatory, ParameterSetName = 'Hold')][string[]]$Hold,
        [Parameter(Mandatory, ParameterSetName = 'Unhold')][string[]]$Unhold
    )
    begin {
        $names = [System.Collections.Generic.List[string]]::new()
        $piped = $MyInvocation.ExpectingInput
    }
    process { foreach ($i in @($Id | Where-Object { $_ })) { $names.Add($i) } }
    end {
        # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
        trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }
        if ($piped -and $names.Count -eq 0) { return }   # nothing came down the pipeline: do not update everything
        $cfg = Get-TIEffectiveConfig -Refresh
        Initialize-TICatalogIndex

        if ($Hold -or $Unhold) {
            $raw = Get-TIUserConfigRaw
            $ids = @(foreach ($i in (@($Hold) + @($Unhold) | Where-Object { $_ })) { Resolve-TIUpdateId -Name $i })
            $held = if ($Hold) { @($raw['HeldTools']) + $ids } else { @($raw['HeldTools']) | Where-Object { $_ -notin $ids } }
            $raw['HeldTools'] = @($held | Where-Object { $_ } | Sort-Object -Unique)
            if ($ids.Count -gt 0 -and $PSCmdlet.ShouldProcess(($ids -join ', '), $(if ($Hold) { 'Keep at the installed version' } else { 'End the hold' }))) { Save-TIUserConfig -UserConfig $raw }
            return
        }

        $ids = @(foreach ($i in $names) { Resolve-TIUpdateId -Name $i })
        if ($names.Count -gt 0 -and $ids.Count -eq 0) { return }
        $targets = @(Get-TIUpdateTargets -Ids $ids -All:$All -Config $cfg)
        if ($targets.Count -eq 0 -and $names.Count -eq 0 -and -not $All) {
            Write-TIProblem -Goal 'Updating tools' -Problem "ToolInstall has no record of installing a tool on this PC, in '$(Get-TILearnedCatalogPath)'." -NextSteps 'Name the tools: Update-Tool git, node', 'Or update every catalog tool on this PC: Update-Tool -All'
            return
        }
        $adapter = Get-TIConsoleAdapter
        $failed = [ordered]@{}
        $updates = @(Find-TIToolUpdate -Targets $targets -Config $cfg -Failed $failed)
        foreach ($m in $failed.Keys) { Write-TIProblem -Goal "Checking for updates with $m" -Problem (Get-TIErrorProblem $failed[$m]) -NextSteps (Get-TIErrorSteps $failed[$m] -Default "Run $m yourself and read its output") -ErrorRecord $failed[$m] }
        $held = @($updates | Where-Object { $_.Held })
        $updates = @($updates | Where-Object { -not $_.Held })
        if ($held.Count -gt 0) { & $adapter.WriteLine "ToolInstall: on hold, so not updated: $(@($held | ForEach-Object { $_.Id }) -join ', '). To end a hold, run Update-Tool -Unhold <id>." }
        if ($updates.Count -eq 0) {
            if ($failed.Count -eq 0 -and $held.Count -eq 0) { & $adapter.WriteLine 'ToolInstall: no updates found.' }
            return
        }

        if (-not $WhatIfPreference -and -not $Force -and -not $PSBoundParameters.ContainsKey('Confirm')) {
            if (-not (Test-TIInteractive)) { throw (New-TIError -Goal "Updating $(@($updates | ForEach-Object { $_.Id }) -join ', ')" -Problem 'Update-Tool asks before it updates, and nobody can answer in this session.' -NextSteps 'To update without a question, add -Force', 'To only see the updates, run Get-TIUpdate' -ErrorId NobodyToAsk) }
            & $adapter.WriteLine 'ToolInstall: these updates are available:'
            foreach ($u in $updates) { & $adapter.WriteLine "  $($u.Name)   $($u.Current) -> $($u.Available)   $($u.Mechanism)$(if ($u.Note) { "   ($($u.Note))" })" }
            & $adapter.FlushInput
            $answer = [string](& $adapter.ReadLine $(if ($updates.Count -eq 1) { 'Install it?  [Y] Yes  [N] No' } else { "Install all $($updates.Count)?  [Y] Yes  [N] No" }))
            if ($answer.Trim() -notmatch '^(?i)y(es)?$') { return }
        }

        $n = 0
        $results = @(foreach ($u in $updates) {
            $n++
            if (-not $PSCmdlet.ShouldProcess("$($u.Name) ($($u.Mechanism) $($u.Package))", "Update from $($u.Current) to $($u.Available)")) { continue }
            Invoke-TIToolUpdate -Update $u -Label "[$n/$($updates.Count)] $($u.Name) $($u.Current) -> $($u.Available)"
        })
        if ($results.Count -eq 0) { return }

        # Exit codes do not prove that anything changed, so ask the package managers again.
        $done = @($results | Where-Object { $_.Status -eq 'Updated' })
        if ($done.Count -gt 0) {
            $again = @($updates | Where-Object { $_.Id -in @($done | ForEach-Object { $_.Id }) } | ForEach-Object { $_.Target })
            $recheck = @{}
            $still = @(Find-TIToolUpdate -Targets $again -Config $cfg -Failed $recheck)
            foreach ($r in $done) {
                $s = $still | Where-Object { $_.Mechanism -eq $r.Mechanism -and $_.Package -eq $r.Package } | Select-Object -First 1
                if ($recheck.Contains($r.Mechanism)) {
                    $r.Message = "$($r.Message) The new version could not be confirmed.".Trim()
                } elseif ($s -and $s.Current -eq $r.From -and -not $r.Message) {
                    $r.Status = 'Unchanged'
                    $r.Message = "The update ran, but $($r.Mechanism) still reports version $($s.Current)."
                    if ($r.Mechanism -eq 'uv') { $r.Message += " It may have been installed with a version limit."; $r.NextSteps = @("Lift the limit: uv tool install $(ConvertTo-TIPackageKey -Mechanism uv -Package $r.Package)@latest") }
                } elseif ($s -and $s.Current -ne $r.From) { $r.To = $s.Current }
            }
            Remove-TIUpdateNotice -Ids @($results | Where-Object { $_.Status -eq 'Updated' } | ForEach-Object { $_.Id })
        }
        foreach ($r in $results) {
            if ($r.Message) {
                $next = @($r.NextSteps) + "See what was run: Get-TIHistory -Command '$($r.Id)' -Last 1"
                Write-TIProblem -Goal "Updating $($r.Name) from $($r.From) to $($updates | Where-Object { $_.Id -eq $r.Id } | Select-Object -First 1 -ExpandProperty Available)" -Problem $r.Message -NextSteps $next
            }
            Set-TIDefaultView -InputObject $r -Properties 'Id', 'Status', 'From', 'To'
        }
        $bad = @($results | Where-Object { $_.Status -ne 'Updated' })
        if ($bad.Count -gt 0 -and $results.Count -gt 1) {
            Write-TIProblem -Goal "Updating $($results.Count) tools" -Problem "$($bad.Count) of $($results.Count) were not updated: $(@($bad | ForEach-Object { "$($_.Id) ($($_.Status.ToLowerInvariant()))" }) -join ', ')." -NextSteps 'Follow the steps given for each of them above', "Then update only those: Update-Tool $(@($bad | ForEach-Object { $_.Id }) -join ', ')"
        }
    }
}
