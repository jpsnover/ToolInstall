function Invoke-TI {
    <#
    .SYNOPSIS
        Installs the tool that provides a command, with the same prompts as when you type the command.
    .DESCRIPTION
        Shows the plan, asks for consent, installs and checks the tool, and records the result. It does not
        run the command afterwards. It works whether or not Enable-TI is on.

        If you decline, or the tool cannot be found or installed, you get PowerShell's usual error that the
        command is not recognized. Get-TIHistory shows what happened. To install without prompts, use
        Install-Tool.
    .PARAMETER Name
        The command to install, as you would type it but without arguments, such as rg.
    .PARAMETER Scope
        Installs for CurrentUser or AllUsers. The default is the scope set with Set-TIConfig. The prompt
        lets you change it.
    .PARAMETER AdditionalCommands
        More missing commands to install under the same prompt.
    .PARAMETER Depth
        For internal use: how many installs deep this call is. ToolInstall sets it when one install needs
        another. Leave it at 0.
    .PARAMETER ApprovedToolId
        For internal use: Install-Tool sets it to say that you already consented. Use Install-Tool instead.
    .PARAMETER WhatIf
        Shows what would be installed and returns the plan, without installing anything.
    .PARAMETER Confirm
        Asks once more before the plan is shown.
    .EXAMPLE
        Invoke-TI rg

        Offers to install ripgrep, which provides rg.
    .EXAMPLE
        Invoke-TI jq -AdditionalCommands rg, fd

        Offers to install three tools with one prompt.
    .EXAMPLE
        (Invoke-TI tsc -WhatIf).Plan.Steps

        Shows the steps without installing anything.
    .OUTPUTS
        ToolInstall.FaultResult, with properties such as Command, Path, ToolId, Package, Scope and ToolVersion.
    .LINK
        Resolve-TI
    .LINK
        Install-Tool
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Name,
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope,
        [string[]]$AdditionalCommands = @(),
        [int]$Depth = 0,
        # Set by Install-Tool: install exactly this catalog tool; the caller has already consented.
        [Parameter(DontShow)][string]$ApprovedToolId
    )

    Initialize-TIHandlerState
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $normName = Normalize-TICommandName -Name $Name
    $normPeers = @($AdditionalCommands | ForEach-Object { Normalize-TICommandName -Name $_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and -not $_.Equals($normName, [System.StringComparison]::OrdinalIgnoreCase) })
    $allCmds = @($normName) + $normPeers

    $throwNotFound = {
        param([string]$Term)
        throw [System.Management.Automation.CommandNotFoundException]::new(
            "The term '$Term' is not recognized as a name of a cmdlet, function, script file, or executable program."
        )
    }

    # Loop protection: reject immediately if command is already in flight on this runspace
    foreach ($inFlight in $script:InFlightStack) {
        if ($inFlight.Equals($normName, [System.StringComparison]::OrdinalIgnoreCase)) {
            $sw.Stop()
            Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Decision 'Blocked' -Result 'Blocked' -ErrorMessage 'Fault loop detected: command already in flight.' -DurationMs ([int]$sw.ElapsedMilliseconds)
            & $throwNotFound $Name
        }
    }

    $cfg = Get-TIEffectiveConfig -Refresh
    $plat = Get-TIPlatformInfo

    if ($Depth -gt $cfg.MaxDepth) {
        $sw.Stop()
        Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Decision 'Blocked' -Result 'Blocked' -ErrorMessage "Exceeded MaxDepth ($($cfg.MaxDepth))." -DurationMs ([int]$sw.ElapsedMilliseconds)
        & $throwNotFound $Name
    }

    # Warn if another module overwrote CommandNotFoundAction
    $null = Test-TIHandlerContention

    # Check NeverFault / policy DenyCommands. Naming a tool to Install-Tool overrides the user's own NeverFault
    # list, but never machine policy, which covers every command the tool provides.
    $standIn = if ($ApprovedToolId) { $null } else { Get-TIStandIn -CommandName $normName }
    $blocked = if ($ApprovedToolId) {
        $provides = @($normName) + @($script:ToolIdIndex[$ApprovedToolId].commands) + @($script:ToolIdIndex[$ApprovedToolId].standsInFor)
        @($cfg.PolicyDenyCommands | Where-Object { $_ -and $_.Trim() -in $provides }).Count -gt 0
    } else {
        $null -ne $script:CachedNeverFaultSet -and
            @(@($normName) + @($standIn.commands) | Where-Object { $_ -and $script:CachedNeverFaultSet.Contains($_) }).Count -gt 0
    }
    if ($blocked) {
        $sw.Stop()
        Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Decision 'Blocked' -Result 'Blocked' -ErrorMessage 'Command is in NeverFault or enterprise DenyCommands.' -DurationMs ([int]$sw.ElapsedMilliseconds)
        & $throwNotFound $Name
    }

    # Offer to report a failure. Install-Tool never prompts, and a nested install leaves it to the outer one.
    $offerReport = {
        param($Failure)
        if (-not $ApprovedToolId -and $Depth -eq 0) { Request-TIIssueReport -Failure $Failure }
    }

    # The tool that stands in for this command may be here already. Then there is nothing to install.
    if ($standIn -and -not $WhatIfPreference -and -not (Test-TICommandInstalled -CommandName $normName)) {
        $have = Test-TIToolInstalled -Tool $standIn
        if ($have.Installed) {
            if (Test-TIInteractive) {
                & (Get-TIConsoleAdapter).WriteLine "ToolInstall: $normName is not on this machine. Using $($standIn.name) instead."
                $null = Add-TIStandInAlias -Tool $standIn -Path $have.Path -Config $cfg
            }
            $sw.Stop()
            Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Decision 'StandIn' -Result 'Ok' -DurationMs ([int]$sw.ElapsedMilliseconds)
            return [pscustomobject]@{
                PSTypeName = 'ToolInstall.FaultResult'; Command = $normName; Path = $have.Path; ToolId = $standIn.id; ToolName = $standIn.name; Resume = $true
            }
        }
    }

    $script:InFlightStack.Push($normName)
    $commandsRun = [System.Collections.Generic.List[object]]::new()
    $plan = $null
    $consentMode = 'None'

    try {
        # Determine initial scope: explicit -Scope > AutoConsent scope (if enabled) > Config.Scope
        $requestedScope = if ($PSBoundParameters.ContainsKey('Scope')) {
            $Scope
        } elseif (-not $ApprovedToolId -and $cfg.AutoConsent -in @('CurrentUser', 'AllUsers')) {
            $cfg.AutoConsent
        } else {
            $cfg.Scope
        }

        $preferredMap = @{}
        $searchPromptCb = { param($c) Confirm-TIUnknownSearch -CommandName $c }
        $scopeExplicitlySwitched = $false

        while ($true) {
            $plan = New-TIPlan -Commands $allCmds -Scope $requestedScope -PreferredToolByCommand $preferredMap -ToolId $ApprovedToolId -Platform $plat -Config $cfg -ConfirmNetworkSearch $searchPromptCb

            # Typo handling: never install or call LLM for typos
            if ($null -ne $plan.TypoSuggestion) {
                $adapter = Get-TIConsoleAdapter
                & $adapter.WriteLine "ToolInstall: '$($plan.TypoSuggestion.Input)' is not installed. Did you mean '$($plan.TypoSuggestion.Suggestion)'?"
                $sw.Stop()
                Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -Decision 'Typo' -Result 'Blocked' -ErrorMessage $plan.Reason -DurationMs ([int]$sw.ElapsedMilliseconds)
                & $throwNotFound $Name
            }

            # Scope fallback: never widen silently; explicitly offer the alternate scope
            if ($null -ne $plan.ScopeFallback) {
                if ($ApprovedToolId -and -not $PSBoundParameters.ContainsKey('Scope')) {
                    Write-Warning "ToolInstall: '$ApprovedToolId' does not support $requestedScope scope; using $($plan.ScopeFallback.AlternateScope)."
                    $requestedScope = $plan.ScopeFallback.AlternateScope
                    $PSBoundParameters['Scope'] = $requestedScope   # fall back once only
                    continue
                }
                if ($ApprovedToolId -or -not (Test-TIInteractive)) {
                    $sw.Stop()
                    Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -Decision 'NonInteractive' -Result 'Blocked' -ErrorMessage $plan.Reason -DurationMs ([int]$sw.ElapsedMilliseconds)
                    & $throwNotFound $Name
                }
                if (Confirm-TIScopeFallback -ScopeFallback $plan.ScopeFallback) {
                    $requestedScope = $plan.ScopeFallback.AlternateScope
                    $scopeExplicitlySwitched = $true
                    continue
                } else {
                    $sw.Stop()
                    Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode 'Explicit' -Decision 'Declined' -Result 'Declined' -ErrorMessage $plan.Reason -DurationMs ([int]$sw.ElapsedMilliseconds)
                    & $throwNotFound $Name
                }
            }

            if (-not $plan.CanProceed) {
                $sw.Stop()
                if ($plan.FailureNote -and -not $ApprovedToolId -and (Test-TIInteractive)) {
                    $adapter = Get-TIConsoleAdapter
                    & $adapter.WriteLine "ToolInstall: $($plan.FailureNote)"
                }
                Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -Decision 'NotFound' -Result 'Failed' -ErrorMessage $plan.Reason -DurationMs ([int]$sw.ElapsedMilliseconds)
                & $throwNotFound $Name
            }

            # Ambiguity chooser: remember user choice in learned catalog
            if ($plan.IsAmbiguous) {
                if (-not (Test-TIInteractive)) {
                    $sw.Stop()
                    Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -Decision 'NonInteractive' -Result 'Blocked' -ErrorMessage 'Ambiguous command cannot be resolved non-interactively.' -DurationMs ([int]$sw.ElapsedMilliseconds)
                    & $throwNotFound $Name
                }
                $picked = Select-TIAmbiguousProviders -Plan $plan
                if ($null -eq $picked -or $picked.Count -eq 0) {
                    $sw.Stop()
                    Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode 'Explicit' -Decision 'Declined' -Result 'Declined' -DurationMs ([int]$sw.ElapsedMilliseconds)
                    & $throwNotFound $Name
                }
                foreach ($k in $picked.Keys) {
                    $preferredMap[$k] = $picked[$k]
                }
                continue
            }

            # -WhatIf dry run
            if (-not $PSCmdlet.ShouldProcess(($plan.Steps | ForEach-Object { "$($_.Mechanism):$($_.Package)" }) -join ', ', "Install ToolInstall plan for '$normName'")) {
                return [pscustomobject]@{
                    PSTypeName = 'ToolInstall.FaultResult'
                    Command    = $normName
                    Path       = $null
                    WhatIf     = $true
                    Plan       = $plan
                    Resume     = $false
                }
            }

            # Consent step (if scope was switched away from AutoConsent scope, AutoConsent won't fire because EffectiveScope != AutoConsent)
            $consent = if ($ApprovedToolId) { Approve-TIPlan -Plan $plan -ConsentMode 'Explicit' } else { Request-TIConsent -Plan $plan -Config $cfg }
            $consentMode = $consent.ConsentMode

            if ($consent.Action -eq 'ChangeScope') {
                $requestedScope = $consent.NewScope
                $scopeExplicitlySwitched = $true
                continue
            }

            if ($consent.Action -eq 'Never') {
                $null = Set-TIConfig -AddNeverFault @($normName) -Confirm:$false
                $sw.Stop()
                Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode $consentMode -Decision 'Never' -Result 'Declined' -DurationMs ([int]$sw.ElapsedMilliseconds)
                & $throwNotFound $Name
            }

            if (-not $consent.Approved) {
                $resStatus = switch ($consent.Decision) {
                    'Cancelled'      { 'Cancelled' }
                    'NonInteractive' { 'Blocked' }
                    default          { 'Declined' }
                }
                $sw.Stop()
                Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode $consentMode -Decision $consent.Decision -Result $resStatus -DurationMs ([int]$sw.ElapsedMilliseconds)
                & $throwNotFound $Name
            }

            break
        }

        # Step 6 & 7: Install in dependency order, refresh PATH, verify architecture & command, record observation
        $stepResults = [System.Collections.Generic.List[psobject]]::new()
        $batchTools = @{}

        $stepCount = @($plan.Steps).Count
        $stepIndex = 0
        $activity = "ToolInstall: installing $(@($plan.RequestedCommands) -join ', ')"
        foreach ($step in @($plan.Steps)) {
            $stepIndex++
            $stepStart = [DateTime]::UtcNow
            $beforeSnap = Get-TIRegistryPathSnapshot
            $installRes = $null
            $retried = $false

            while ($true) {
                if ($step.Mechanism -eq 'preinstalled') {
                    $installRes = [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; Elevated = $false }
                } elseif ($step.Mechanism -eq 'url') {
                    $installRes = Invoke-TIUrlInstall -Recipe $step.Recipe -ResolverSource $step.ResolverSource
                    $commandsRun.Add([ordered]@{ command = 'url'; args = @($step.Package); exitCode = $installRes.ExitCode; elevated = $installRes.Elevated })
                } else {
                    # Explicitly resolve mechanism executable before running (may have been installed in an earlier step!)
                    $cmdSpec = Get-TIInstallCommandSpec -Recipe $step.Recipe -Scope $step.Scope -Arch $step.Arch -Platform $plat
                    $stepLabel = "[$stepIndex/$stepCount] $($step.ToolName) ($($step.Mechanism) $($step.Package))"
                    $progress = @{ Activity = $activity; Status = $stepLabel; Percent = [int](100 * ($stepIndex - 1) / [Math]::Max(1, $stepCount)) }
                    # winget draws a real download bar when it has the terminal; everything else gets ToolInstall's bar.
                    $passthrough = ($step.Mechanism -eq 'winget') -and -not $cmdSpec.NeedsElevatedCaller -and (Test-TIInstallPassthrough)
                    if ($passthrough) {
                        $adapter = Get-TIConsoleAdapter
                        & $adapter.WriteLine "ToolInstall: $stepLabel"
                    }
                    $installRes = Invoke-TIProcess -FilePath $cmdSpec.FilePath -Arguments $cmdSpec.Arguments -Elevate:($cmdSpec.NeedsElevatedCaller) -ElevationMethod $cmdSpec.ElevationMethod -Progress $progress -Passthrough:$passthrough
                    $commandsRun.Add([ordered]@{ command = $cmdSpec.FilePath; args = @($cmdSpec.Arguments); exitCode = $installRes.ExitCode; elevated = $installRes.Elevated })
                }

                if ($installRes.ExitCode -eq 0) { break }
                if ($installRes.PSObject.Properties['Cancelled'] -and $installRes.Cancelled) { break }
                if ($installRes.PSObject.Properties['Refused'] -and $installRes.Refused) { break }
                if ($installRes.PSObject.Properties['NotStarted'] -and $installRes.NotStarted) { break }

                # Check for undeclared missing dependency in stderr; retry once if resolved
                if (-not $retried -and $step.Mechanism -ne 'winget-bootstrap' -and $Depth -lt $cfg.MaxDepth) {
                    $missingDep = Find-TIMissingDependencyFromStderr -StdErr $installRes.StdErr -StdOut $installRes.StdOut
                    if ($missingDep -and -not $missingDep.Equals($normName, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $retried = $true
                        try {
                            $depArgs = @{ Name = $missingDep; Scope = $step.Scope; Depth = $Depth + 1 }
                            if ($ApprovedToolId) {
                                # Prior consent covers what the named tool needs, but only an unambiguous catalog entry.
                                $providers = @(if ($script:CommandIndex.ContainsKey($missingDep)) { $script:CommandIndex[$missingDep] })
                                if ($providers.Count -ne 1) { throw "No single catalog tool provides '$missingDep'." }
                                $depArgs['ApprovedToolId'] = $providers[0].id
                            }
                            $depRes = Invoke-TI @depArgs
                            if ($null -ne $depRes -and $depRes.ToolId) {
                                Add-TILearnedDependency -Tool $step.Tool -Recipe $step.Recipe -DependencyToolId $depRes.ToolId
                            }
                            continue
                        } catch {
                            # Nested dependency failed or declined; fall through to step failure
                        }
                    }
                }
                break
            }

            $afterSnap = Get-TIRegistryPathSnapshot
            $regDiffDirs = Get-TIRegistryPathDiff -Before $beforeSnap -After $afterSnap

            if ($installRes.PSObject.Properties['Cancelled'] -and $installRes.Cancelled) {
                # Declining UAC is the user's answer, not evidence against the recipe: record no failed observation.
                $sw.Stop()
                Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode $consentMode -Decision 'Cancelled' -CommandsRun $commandsRun.ToArray() -Result 'Cancelled' -ErrorMessage "Elevation declined for '$($step.ToolName)'." -DurationMs ([int]$sw.ElapsedMilliseconds)
                Write-Warning "ToolInstall: elevation was declined, so '$($step.ToolName)' was not installed."
                & $throwNotFound $Name
            }

            if ($installRes.PSObject.Properties['Refused'] -and $installRes.Refused) {
                # Refusing to elevate a user-writable binary says nothing about the recipe either.
                $sw.Stop()
                Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode $consentMode -Decision 'Approved' -CommandsRun $commandsRun.ToArray() -Result 'Blocked' -ErrorMessage $installRes.StdErr -DurationMs ([int]$sw.ElapsedMilliseconds)
                Write-Warning "ToolInstall: $($installRes.StdErr)"
                & $throwNotFound $Name
            }

            # winget E_ABORT (0x80004004) does not say how the installer ended. If Windows asks winget to shut down
            # (it was updating winget itself), winget lets the installer finish and then returns this. Check the tool.
            # The other two mean the package is here already, with nothing newer to install (0x8a15002b, 0x8a150061):
            # usual for a tool that is not on PATH, which the steps below then fix.
            if ($step.Mechanism -eq 'winget' -and $installRes.ExitCode -in @(-2147467260, -1978335189, -1978335135)) {
                $probe = Find-TIBinary -CommandName $step.Command -Recipe $step.Recipe -Scope $step.Scope -RegistryDiffDirs $regDiffDirs
                if ($null -ne $probe -and (Invoke-TIVerifyCommand -Tool $step.Tool -BinaryPath $probe.Path -PlannedArch $step.Arch -Platform $plat).Passed) {
                    if ($installRes.ExitCode -eq -2147467260) {
                        Write-Warning "ToolInstall: winget reported that it was aborted, but '$($step.ToolName)' is installed and passes its check. Continuing."
                    } else { Write-Verbose "'$($step.ToolName)' was already installed." }
                    $installRes.ExitCode = 0
                }
            }

            # Some winget failures are about this terminal or this moment, not the recipe: say what happened and
            # record no failed observation, so the recipe is offered again next time.
            $notRecipeFault = $null
            if ($installRes.PSObject.Properties['NotStarted'] -and $installRes.NotStarted) {
                $notRecipeFault = "$($step.Mechanism) could not be started, so '$($step.ToolName)' was not installed. $($installRes.StdErr)"
            } elseif ($step.Mechanism -eq 'winget') {
                $notRecipeFault = switch ($installRes.ExitCode) {
                    -1978335107 { "winget will not install '$($step.ToolName)' for the current user from an administrator terminal. Run '$normName' in a non-administrator terminal." }   # 0x8a15007d
                    -1978335215 { "The download for '$($step.ToolName)' does not match the checksum in winget's manifest, so it was not installed. This usually means the publisher replaced the file and winget has not caught up. Try again later, or choose another provider if there is one." }   # 0x8a150011
                    -1978335224 { "The download for '$($step.ToolName)' failed. Check the network and try again." }   # 0x8a150008
                }
            }
            if ($notRecipeFault) {
                $sw.Stop()
                Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode $consentMode -Decision 'Approved' -CommandsRun $commandsRun.ToArray() -Result 'Blocked' -ErrorMessage $notRecipeFault -DurationMs ([int]$sw.ElapsedMilliseconds)
                Write-Warning "ToolInstall: $notRecipeFault"
                $kind = if ($installRes.PSObject.Properties['NotStarted'] -and $installRes.NotStarted) { 'start' } else { 'install' }
                & $offerReport (New-TIFailure -Kind $kind -Message $notRecipeFault -Command $normName -Step $step -Plan $plan -InstallResult $installRes -CommandsRun $commandsRun.ToArray() -SinceUtc $stepStart)
                & $throwNotFound $Name
            }

            if ($installRes.ExitCode -ne 0) {
                $errMsg = "Install of '$($step.ToolName)' ($($step.Mechanism) $($step.Package)) failed with exit code $($installRes.ExitCode). $($installRes.StdErr)".Trim()
                $null = Add-TIObservation -Tool $step.Tool -Recipe $step.Recipe -Result 'failed' -Scope $step.Scope -ErrorMessage $errMsg
                $sw.Stop()
                Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode $consentMode -Decision 'Approved' -CommandsRun $commandsRun.ToArray() -Result 'Failed' -ErrorMessage $errMsg -DurationMs ([int]$sw.ElapsedMilliseconds)
                Write-Warning "ToolInstall: $errMsg"
                & $offerReport (New-TIFailure -Kind install -Message $errMsg -Command $normName -Step $step -Plan $plan -InstallResult $installRes -CommandsRun $commandsRun.ToArray() -SinceUtc $stepStart)
                & $throwNotFound $Name
            }

            # Locate the binary & refresh session PATH
            $located = Find-TIBinary -CommandName $step.Command -Recipe $step.Recipe -Scope $step.Scope -RegistryDiffDirs $regDiffDirs
            $addedSessionDirs = @()
            $persistMode = if ($step.Recipe.path -and $step.Recipe.path.persist) { [string]$step.Recipe.path.persist } else { 'installer' }

            if ($null -ne $located) {
                $addedSessionDirs = Add-TISessionPath -Directories $located.Directories
                $null = Add-TIPersistentPath -Directories $located.Directories -PersistMode $persistMode
            } elseif ($regDiffDirs.Count -gt 0) {
                $addedSessionDirs = Add-TISessionPath -Directories $regDiffDirs
                $located = Find-TIBinary -CommandName $step.Command -Recipe $step.Recipe -Scope $step.Scope -RegistryDiffDirs $regDiffDirs
            }

            $envRes = Apply-TIRecipeEnvironment -Recipe $step.Recipe
            $binPath = if ($null -ne $located) { $located.Path } else { $null }

            # Verify binary architecture + recipe verify command
            $verifyRes = if ($binPath) {
                Invoke-TIVerifyCommand -Tool $step.Tool -BinaryPath $binPath -PlannedArch $step.Arch -Platform $plat
            } else {
                [pscustomobject]@{ Passed = $false; BinArch = $null; Runtime = $null; ToolVersion = $null; Error = "Installed package '$($step.Package)' but could not locate binary '$($step.Command)'." }
            }

            if (-not $verifyRes.Passed) {
                $null = Add-TIObservation -Tool $step.Tool -Recipe $step.Recipe -Result 'failed' -Scope $step.Scope -BinArch $verifyRes.BinArch -Location $binPath -PathAdded $addedSessionDirs -Runtime $verifyRes.Runtime -ErrorMessage $verifyRes.Error
                Write-Warning "ToolInstall: Verification failed for '$($step.ToolName)': $($verifyRes.Error)"

                # Offer to uninstall via the same package manager if interactive
                if (-not $ApprovedToolId -and (Test-TIInteractive) -and $step.Mechanism -ne 'preinstalled' -and $step.Mechanism -ne 'url') {
                    $adapter = Get-TIConsoleAdapter
                    & $adapter.FlushInput
                    $unAns = & $adapter.ReadLine "Verification failed for $($step.ToolName). Uninstall $($step.Package) via $($step.Mechanism)? [Y] Yes  [N] No"
                    if ($unAns -and $unAns.Trim() -match '^(?i)y(es)?$') {
                        $unSpec = Get-TIUninstallCommandSpec -Recipe $step.Recipe -Scope $step.Scope -Platform $plat
                        if ($unSpec.FilePath) {
                            $unRes = Invoke-TIProcess -FilePath $unSpec.FilePath -Arguments $unSpec.Arguments -Elevate:($unSpec.NeedsElevatedCaller) -ElevationMethod $unSpec.ElevationMethod
                            $commandsRun.Add([ordered]@{ command = $unSpec.FilePath; args = @($unSpec.Arguments); exitCode = $unRes.ExitCode; elevated = $unRes.Elevated })
                        }
                    }
                }

                $sw.Stop()
                Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode $consentMode -Decision 'Approved' -CommandsRun $commandsRun.ToArray() -Result 'Failed' -ErrorMessage $verifyRes.Error -DurationMs ([int]$sw.ElapsedMilliseconds)
                & $offerReport (New-TIFailure -Kind verify -Message $verifyRes.Error -BinaryPath $binPath -Command $normName -Step $step -Plan $plan -InstallResult $installRes -CommandsRun $commandsRun.ToArray() -SinceUtc $stepStart)
                & $throwNotFound $Name
            }

            # Post-install setup for this step: install-time and before-resume steps whose check says they are needed.
            $skipSetup = ($null -ne $consent -and $consent.PSObject.Properties['SkipSetup'] -and $consent.SkipSetup)
            $setupResults = @(Invoke-TIPlanSetup -PlanStep $step -Skip:$skipSetup -Config $cfg)

            $obs = Add-TIObservation `
                -Setup $setupResults `
                -Tool $step.Tool `
                -Recipe $step.Recipe `
                -Result 'ok' `
                -Scope $step.Scope `
                -BinArch $verifyRes.BinArch `
                -ToolVersion $verifyRes.ToolVersion `
                -Location $binPath `
                -PathAdded $addedSessionDirs `
                -Runtime $verifyRes.Runtime `
                -EnvApplied $envRes.Env `
                -SessionInitApplied $envRes.SessionInit

            $stepResultObj = [pscustomobject]@{
                Command     = $step.Command
                ToolId      = $step.ToolId
                ToolName    = $step.ToolName
                Mechanism   = $step.Mechanism
                Package     = $step.Package
                Scope       = $step.Scope
                Path        = $binPath
                BinArch     = $verifyRes.BinArch
                ToolVersion = $verifyRes.ToolVersion
                Resume      = $step.Resume
                Observation = $obs
                Setup       = $setupResults
            }
            $stepResults.Add($stepResultObj)

            foreach ($c in @($step.Commands)) {
                $cPath = if ($c.Equals($step.Command, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $binPath
                } else {
                    $otherLoc = Find-TIBinary -CommandName $c -Recipe $step.Recipe -Scope $step.Scope -RegistryDiffDirs $regDiffDirs
                    if ($otherLoc) { $otherLoc.Path } else { $binPath }
                }
                $batchTools[$c] = [pscustomobject]@{
                    Command     = $c
                    ToolId      = $step.ToolId
                    ToolName    = $step.ToolName
                    Mechanism   = $step.Mechanism
                    Package     = $step.Package
                    Scope       = $step.Scope
                    Path        = $cPath
                    BinArch     = $verifyRes.BinArch
                    ToolVersion = $verifyRes.ToolVersion
                    Resume      = $step.Resume
                    Observation = $obs
                }
            }
        }

        foreach ($k in $preferredMap.Keys) {
            Set-TILearnedPreference -Command $k -ToolId $preferredMap[$k]
        }

        $primary = if ($batchTools.ContainsKey($normName)) { $batchTools[$normName] } else { $stepResults[$stepResults.Count - 1] }
        $sw.Stop()
        Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode $consentMode -Decision 'Approved' -CommandsRun $commandsRun.ToArray() -Result 'Ok' -DurationMs ([int]$sw.ElapsedMilliseconds)

        return [pscustomobject]@{
            PSTypeName  = 'ToolInstall.FaultResult'
            Command     = $normName
            Path        = $primary.Path
            ToolId      = $primary.ToolId
            ToolName    = $primary.ToolName
            Mechanism   = $primary.Mechanism
            Package     = $primary.Package
            Scope       = $primary.Scope
            BinArch     = $primary.BinArch
            ToolVersion = $primary.ToolVersion
            Resume      = $primary.Resume
            Plan        = $plan
            Observation = $primary.Observation
            StepResults = $stepResults.ToArray()
            BatchTools  = $batchTools
        }
    } catch [System.Management.Automation.CommandNotFoundException] {
        throw   # the normal way a fault ends without a tool; already explained and recorded
    } catch [System.Management.Automation.PipelineStoppedException] {
        throw
    } catch {
        # Anything else is a defect in ToolInstall or a recipe it could not run.
        $unexpected = $_
        Write-TIAuditEntry -Command $normName -AdditionalCommands $normPeers -Plan $plan -ConsentMode $consentMode -Decision 'Error' -CommandsRun $commandsRun.ToArray() -Result 'Error' -ErrorMessage $unexpected.Exception.Message -DurationMs ([int]$sw.ElapsedMilliseconds)
        & $offerReport (New-TIFailure -Kind internal -Command $normName -Message $unexpected.Exception.Message -Plan $plan -CommandsRun $commandsRun.ToArray() -ErrorRecord $unexpected)
        throw $unexpected
    } finally {
        if ($script:InFlightStack.Count -gt 0) {
            $null = $script:InFlightStack.Pop()
        }
    }
}
