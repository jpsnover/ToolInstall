# Pure in-memory candidate filter, CommandNotFoundAction chaining, module-bound shim, and suggest-only IFeedbackProvider.

function Initialize-ToolFaultHandlerState {
    if ($null -eq $script:ApprovedVerbs) {
        $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($v in (Get-Verb)) {
            $null = $set.Add($v.Verb)
        }
        $script:ApprovedVerbs = $set
    }
    if ($null -eq $script:InFlightStack) {
        $script:InFlightStack = [System.Collections.Generic.Stack[string]]::new()
    }
    if ($null -eq $script:PendingPipelineBatch) {
        $script:PendingPipelineBatch = [System.Collections.Generic.List[psobject]]::new()
    }
    if ($null -eq $script:PipelineBatchCache) {
        $script:PipelineBatchCache = @{}
    }
    if ($null -eq $script:BypassHandler) {
        $script:BypassHandler = $false
    }
}

function Normalize-ToolFaultCommandName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    $n = $Name.Trim()
    if ($n.EndsWith('.exe', [System.StringComparison]::OrdinalIgnoreCase) -and $n.Length -gt 4) {
        $n = $n.Substring(0, $n.Length - 4)
    }
    return $n
}

function Test-ToolFaultCandidate {
    param(
        [string]$Name,
        [System.Management.Automation.CommandOrigin]$Origin = [System.Management.Automation.CommandOrigin]::Runspace
    )

    # PURE, IN-MEMORY, NO I/O!
    if ($script:BypassHandler) { return $false }
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }

    # PowerShell fires `get-<cmd>` before `<cmd>` on every miss
    if ($Name.StartsWith('get-', [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }

    # Skip names containing path separators or drive specifiers
    if ($Name.IndexOfAny([char[]]@('/', '\', ':')) -ge 0) {
        return $false
    }

    $normalized = Normalize-ToolFaultCommandName -Name $Name
    if ([string]::IsNullOrWhiteSpace($normalized)) { return $false }

    # Check CommandOrigin policy (in-memory cached config)
    $cfg = $script:CachedEffectiveConfig
    $faultOrigin = if ($null -ne $cfg) { $cfg.FaultOrigin } else { 'Runspace' }
    if ($faultOrigin -eq 'Runspace' -and $Origin -ne [System.Management.Automation.CommandOrigin]::Runspace) {
        return $false
    }

    # NeverFault / Enterprise policy DenyCommands (in-memory HashSet)
    if ($null -ne $script:CachedNeverFaultSet -and $script:CachedNeverFaultSet.Contains($normalized)) {
        return $false
    }

    # Loop protection: reject if command is already on the per-runspace in-flight stack
    if ($null -ne $script:InFlightStack -and $script:InFlightStack.Count -gt 0) {
        foreach ($inFlight in $script:InFlightStack) {
            if ($inFlight.Equals($normalized, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $false
            }
        }
    }

    # Never fault on PowerShell Verb-Noun names (unless explicitly indexed in the native tool catalog)
    $dashIdx = $normalized.IndexOf('-')
    if ($dashIdx -gt 0) {
        $inCatalog = ($null -ne $script:CommandIndex -and $script:CommandIndex.ContainsKey($normalized.ToLowerInvariant()))
        if (-not $inCatalog) {
            $prefix = $normalized.Substring(0, $dashIdx)
            if ($null -ne $script:ApprovedVerbs -and $script:ApprovedVerbs.Contains($prefix)) {
                return $false
            }
        }
    }

    return $true
}

function Get-ToolFaultPipelinePeers {
    param(
        [string]$CurrentCommand,
        [string]$InvocationLine,
        [int]$PipelineLength
    )

    $now = [DateTime]::UtcNow
    # Prune stale entries older than 3 seconds (e.g. from earlier Get-Command probes)
    for ($i = $script:PendingPipelineBatch.Count - 1; $i -ge 0; $i--) {
        if (($now - $script:PendingPipelineBatch[$i].Time).TotalSeconds -gt 3) {
            $script:PendingPipelineBatch.RemoveAt($i)
        }
    }

    if ($PipelineLength -le 1 -or [string]::IsNullOrWhiteSpace($InvocationLine)) {
        $script:PendingPipelineBatch.Clear()
        return @()
    }

    # Parse commands present in this pipeline line so Get-Command probes from earlier lines are excluded
    $lineCmds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    try {
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($InvocationLine, [ref]$tokens, [ref]$errors)
        if ($null -ne $ast) {
            $cmdAsts = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)
            foreach ($ca in $cmdAsts) {
                $cn = $ca.GetCommandName()
                if (-not [string]::IsNullOrWhiteSpace($cn)) {
                    $null = $lineCmds.Add((Normalize-ToolFaultCommandName -Name $cn))
                }
            }
        }
    } catch { }

    $peers = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $null = $seen.Add($CurrentCommand)

    foreach ($entry in $script:PendingPipelineBatch) {
        $n = $entry.Name
        if ($seen.Contains($n)) { continue }
        if ($lineCmds.Count -eq 0 -or $lineCmds.Contains($n)) {
            $null = $seen.Add($n)
            $peers.Add($n)
        }
    }

    $script:PendingPipelineBatch.Clear()
    return $peers.ToArray()
}

function New-ToolFaultShimScriptBlock {
    # Bound to the ToolFault module so $script: state stays intact (never GetNewClosure()).
    $mod = $ExecutionContext.SessionState.Module
    $body = {
        begin {
            $invName = Normalize-ToolFaultCommandName -Name $MyInvocation.InvocationName
            $lineKey = "$($MyInvocation.Line)"
            $shouldRun = $true
            $tool = $null
            $sp = $null

            # Check if an earlier stage in this same pipeline already resolved/installed or declined this command
            if ($MyInvocation.PipelineLength -gt 1 -and
                $script:PipelineBatchCache.ContainsKey($lineKey) -and
                $script:PipelineBatchCache[$lineKey].ContainsKey($invName)) {
                $cached = $script:PipelineBatchCache[$lineKey][$invName]
                if ($cached.Failed) {
                    throw [System.Management.Automation.CommandNotFoundException]::new(
                        "The term '$($MyInvocation.InvocationName)' is not recognized as a name of a cmdlet, function, script file, or executable program."
                    )
                }
                $tool = $cached.Tool
            } else {
                $peers = Get-ToolFaultPipelinePeers -CurrentCommand $invName -InvocationLine $MyInvocation.Line -PipelineLength $MyInvocation.PipelineLength
                try {
                    $faultResult = Invoke-ToolFault -Name $invName -AdditionalCommands $peers
                    $tool = $faultResult

                    # Cache resolved paths for peer commands in this pipeline
                    if ($MyInvocation.PipelineLength -gt 1 -and $peers.Count -gt 0) {
                        $batchMap = @{}
                        if ($faultResult.PSObject.Properties['BatchTools'] -and $null -ne $faultResult.BatchTools) {
                            foreach ($k in $faultResult.BatchTools.Keys) {
                                $batchMap[$k] = [pscustomobject]@{ Failed = $false; Tool = $faultResult.BatchTools[$k] }
                            }
                        }
                        $script:PipelineBatchCache[$lineKey] = $batchMap
                    }
                } catch {
                    if ($MyInvocation.PipelineLength -gt 1 -and $peers.Count -gt 0) {
                        $failMap = @{}
                        foreach ($p in $peers) {
                            $failMap[$p] = [pscustomobject]@{ Failed = $true; Tool = $null }
                        }
                        $script:PipelineBatchCache[$lineKey] = $failMap
                    }
                    throw
                }
            }

            if ($null -eq $tool -or [string]::IsNullOrWhiteSpace($tool.Path)) {
                throw [System.Management.Automation.CommandNotFoundException]::new(
                    "The term '$($MyInvocation.InvocationName)' is not recognized as a name of a cmdlet, function, script file, or executable program."
                )
            }

            if ($tool.PSObject.Properties['Resume'] -and $tool.Resume -eq $false) {
                Write-Warning "ToolFault: '$invName' was installed ($($tool.Path)), but this recipe cannot be auto-resumed immediately (a restart or new session may be required)."
                $shouldRun = $false
            } else {
                $toolPath = $tool.Path
                if ($MyInvocation.ExpectingInput) {
                    $sp = { & $toolPath @args }.GetSteppablePipeline($MyInvocation.CommandOrigin, $args)
                    $sp.Begin($true)
                }
            }
        }
        process {
            if ($null -ne $sp) {
                $sp.Process($_)
            }
        }
        end {
            if ($null -ne $sp) {
                $sp.End()
            } elseif ($shouldRun) {
                # Tools with onFailure setup resume with stderr teed, so a sign-in failure can be fixed and retried.
                $toolDef = if ($tool.PSObject.Properties['ToolId'] -and $tool.ToolId -and $null -ne $script:ToolIdIndex -and $script:ToolIdIndex.ContainsKey($tool.ToolId)) { $script:ToolIdIndex[$tool.ToolId] } else { $null }
                $captureSteps = @(Get-ToolFaultCaptureSteps -Tool $toolDef)
                if ($captureSteps.Count -gt 0 -and $toolPath -notmatch '\.ps1$' -and (Test-ToolFaultResumeCaptureSafe -Invocation $MyInvocation)) {
                    Invoke-ToolFaultCapturedResume -FilePath $toolPath -Arguments $args -Tool $toolDef -Steps $captureSteps -CommandLine ((@($MyInvocation.InvocationName) + @($args | ForEach-Object { if ("$_" -match '\s') { "'$_'" } else { "$_" } })) -join ' ')
                } else {
                    & $toolPath @args
                }
            }
            if ($MyInvocation.PipelinePosition -eq $MyInvocation.PipelineLength -and $script:PipelineBatchCache.ContainsKey($lineKey)) {
                $script:PipelineBatchCache.Remove($lineKey)
            }
        }
    }

    if ($null -ne $mod) {
        return $mod.NewBoundScriptBlock($body)
    }
    return $body
}

function Test-ToolFaultHandlerContention {
    if (-not $script:HandlerEnabled) { return $false }
    $current = $ExecutionContext.InvokeCommand.CommandNotFoundAction
    if ($null -ne $script:RegisteredHandler -and -not [object]::ReferenceEquals($current, $script:RegisteredHandler)) {
        Write-Warning 'ToolFault: CommandNotFoundAction was overwritten by another module. Run Enable-ToolFault -Force to re-register.'
        return $true
    }
    return $false
}

function Register-ToolFaultFeedbackProvider {
    $fbInterface = 'System.Management.Automation.Subsystem.Feedback.IFeedbackProvider' -as [type]
    $subMgr = 'System.Management.Automation.Subsystem.SubsystemManager' -as [type]
    if ($null -eq $fbInterface -or $null -eq $subMgr) {
        Add-ToolFaultTrace 'IFeedbackProvider subsystem not available in this PowerShell host (it needs PowerShell 7.4 or later).'
        return $false
    }

    if (-not ('ToolFault.SuggestFeedbackProvider' -as [type])) {
        $code = @(
            'using System;'
            'using System.Collections.Generic;'
            'using System.Threading;'
            'using System.Management.Automation.Subsystem.Feedback;'
            'namespace ToolFault {'
            '  public sealed class SuggestFeedbackProvider : IFeedbackProvider {'
            '    public static readonly Guid ProviderId = new Guid("7c9e6679-7425-40de-944b-e07fc1f90ae7");'
            '    public static Func<string, string> SuggestionResolver;'
            '    public Guid Id => ProviderId;'
            '    public string Name => "ToolFault";'
            '    public string Description => "Suggests ToolFault install plans for missing commands.";'
            '    public FeedbackTrigger Trigger => FeedbackTrigger.CommandNotFound;'
            '    public FeedbackItem GetFeedback(FeedbackContext context, CancellationToken token) {'
            '      if (context == null || context.LastError == null || SuggestionResolver == null) return null;'
            '      string cmd = context.LastError.TargetObject as string;'
            '      if (string.IsNullOrWhiteSpace(cmd)) return null;'
            '      try {'
            '        string suggestion = SuggestionResolver(cmd);'
            '        if (string.IsNullOrWhiteSpace(suggestion)) return null;'
            '        return new FeedbackItem("ToolFault can install this command:", new List<string> { suggestion });'
            '      } catch { return null; }'
            '    }'
            '  }'
            '}'
        ) -join "`n"
        try {
            Add-Type -TypeDefinition $code -ErrorAction Stop
        } catch {
            Add-ToolFaultTrace "Failed compiling SuggestFeedbackProvider: $($_.Exception.Message)"
            return $false
        }
    }

    $mod = $ExecutionContext.SessionState.Module
    $resolverSb = {
        param([string]$cmd)
        $norm = Normalize-ToolFaultCommandName -Name $cmd
        if ([string]::IsNullOrWhiteSpace($norm)) { return $null }
        Initialize-ToolFaultCatalogIndex
        if ($script:CommandIndex.ContainsKey($norm.ToLowerInvariant())) {
            $tool = $script:CommandIndex[$norm.ToLowerInvariant()][0]
            $r = @($tool.recipes)[0]
            return "Run 'Invoke-ToolFault -Name $norm' ($($tool.name) via $($r.mechanism) $($r.package))"
        }
        return $null
    }
    $boundResolver = if ($null -ne $mod) { $mod.NewBoundScriptBlock($resolverSb) } else { $resolverSb }

    [ToolFault.SuggestFeedbackProvider]::SuggestionResolver = [Func[string, string]]{
        param([string]$c)
        return (& $boundResolver $c)
    }.GetNewClosure()

    try {
        $provider = [ToolFault.SuggestFeedbackProvider]::new()
        $subMgr::RegisterSubsystem([System.Management.Automation.Subsystem.SubsystemKind]::FeedbackProvider, $provider)
        $script:FeedbackProviderRegistered = $true
        return $true
    } catch {
        Add-ToolFaultTrace "Failed registering FeedbackProvider: $($_.Exception.Message)"
        return $false
    }
}

function Unregister-ToolFaultFeedbackProvider {
    if (-not $script:FeedbackProviderRegistered) { return }
    $subMgr = 'System.Management.Automation.Subsystem.SubsystemManager' -as [type]
    if ($null -ne $subMgr -and ('ToolFault.SuggestFeedbackProvider' -as [type])) {
        try {
            $subMgr::UnregisterSubsystem([System.Management.Automation.Subsystem.SubsystemKind]::FeedbackProvider, [ToolFault.SuggestFeedbackProvider]::ProviderId)
        } catch { }
    }
    $script:FeedbackProviderRegistered = $false
}

function Register-ToolFaultHintHandler {
    # Wraps commands of tools with onFailure setup, when typed at the prompt, so a failure can be followed by
    # a setup hint. Chains any previous PostCommandLookupAction and is restored by Unregister.
    if ($script:HintHandlerEnabled) { return }
    Update-ToolFaultHintIndex
    $script:CachedHintShim = New-ToolFaultHintShimScriptBlock
    $script:PreviousPostCommandLookupAction = $ExecutionContext.InvokeCommand.PostCommandLookupAction
    $mod = $ExecutionContext.SessionState.Module
    $body = {
        param($name, $e)
        try {
            if ($null -ne $script:PreviousPostCommandLookupAction) {
                $script:PreviousPostCommandLookupAction.Invoke($name, $e)
                if ($e.StopSearch) { return }
            }
            # Cheap, in-memory filter: this runs for every command lookup in the session.
            $origin = if ($null -ne $script:HintOriginOverride) { $script:HintOriginOverride } else { $e.CommandOrigin }
            if ($script:BypassHandler -or $origin -ne [System.Management.Automation.CommandOrigin]::Runspace) { return }
            $cmd = $e.Command
            if ($null -eq $cmd -or $cmd.CommandType -ne [System.Management.Automation.CommandTypes]::Application) { return }
            $key = Normalize-ToolFaultCommandName -Name $name
            if ($null -eq $script:HintCommandSet -or -not $script:HintCommandSet.Contains($key)) { return }
            $script:HintPaths[$key.ToLowerInvariant()] = $cmd.Source
            $e.CommandScriptBlock = $script:CachedHintShim
        } catch {
            Add-ToolFaultTrace "Hint handler error for '$name': $($_.Exception.Message)"
        }
    }
    $bound = if ($null -ne $mod) { $mod.NewBoundScriptBlock($body) } else { $body }
    $script:RegisteredHintHandler = [System.EventHandler[System.Management.Automation.CommandLookupEventArgs]]$bound
    $ExecutionContext.InvokeCommand.PostCommandLookupAction = $script:RegisteredHintHandler
    $script:HintHandlerEnabled = $true
}

function Unregister-ToolFaultHintHandler {
    if (-not $script:HintHandlerEnabled) { return }
    $current = $ExecutionContext.InvokeCommand.PostCommandLookupAction
    if ([object]::ReferenceEquals($current, $script:RegisteredHintHandler)) {
        $ExecutionContext.InvokeCommand.PostCommandLookupAction = $script:PreviousPostCommandLookupAction
    } else {
        Write-Warning 'ToolFault: PostCommandLookupAction was replaced by another module; leaving it in place.'
    }
    $script:PreviousPostCommandLookupAction = $null
    $script:RegisteredHintHandler = $null
    $script:HintHandlerEnabled = $false
}
