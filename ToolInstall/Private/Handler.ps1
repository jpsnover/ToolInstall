# Pure in-memory candidate filter, CommandNotFoundAction chaining, module-bound shim, and suggest-only IFeedbackProvider.

function Initialize-TIHandlerState {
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

function Normalize-TICommandName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    $n = $Name.Trim()
    if ($n.EndsWith('.exe', [System.StringComparison]::OrdinalIgnoreCase) -and $n.Length -gt 4) {
        $n = $n.Substring(0, $n.Length - 4)
    }
    return $n
}

function Test-TIOwnScript {
    # Whether a missing command comes from a script or function that the user runs, going by the call stack, nearest
    # caller first. Not from code that runs by itself or only tries a command: modules, the prompt, tab completion,
    # event actions, and a profile while it loads. In memory only, because the handler calls this.
    param([object[]]$Caller = @())
    # PowerShell started to run one command or script, such as a scheduled task: nobody may be there to answer.
    if ($null -eq $script:CommandLineSession) { $script:CommandLineSession = Test-TICommandLineSession }
    if ($script:CommandLineSession -or $Caller.Count -eq 0) { return $false }
    $profiles = @("$global:PROFILE") + @(if ($global:PROFILE) { $global:PROFILE.PSObject.Properties | Where-Object MemberType -eq 'NoteProperty' | ForEach-Object { "$($_.Value)" } })
    foreach ($frame in $Caller) {
        $command = $frame.InvocationInfo.MyCommand
        if ($null -eq $command -or $command.ModuleName) { return $false }   # called by PowerShell itself, or by a module
        if ($command.Name -in 'prompt', 'TabExpansion2', 'PSConsoleHostReadLine') { return $false }
        if ($command.CommandType -eq 'ExternalScript' -and ("$($frame.ScriptName)" -like '*.psm1' -or $frame.ScriptName -in $profiles)) { return $false }
    }
    return $true
}

function Test-TICandidate {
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

    $normalized = Normalize-TICommandName -Name $Name
    if ([string]::IsNullOrWhiteSpace($normalized)) { return $false }

    # Check CommandOrigin policy (in-memory cached config)
    $cfg = $script:CachedEffectiveConfig
    $faultOrigin = if ($null -ne $cfg) { $cfg.FaultOrigin } else { 'Script' }
    if ($Origin -ne [System.Management.Automation.CommandOrigin]::Runspace -and $faultOrigin -ne 'Any') {
        if ($faultOrigin -ne 'Script') { return $false }
        # The first two callers are this function and the handler.
        if (-not (Test-TIOwnScript -Caller @(Get-PSCallStack | Select-Object -Skip 2))) { return $false }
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

function Get-TIPipelinePeers {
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
                    $null = $lineCmds.Add((Normalize-TICommandName -Name $cn))
                }
            }
        }
    } catch { Write-TIFallback 'Could not read the other commands of the pipeline' 'only the missing command' $_ }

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

# Made from text, so that it belongs to no file: PowerShell 7 puts an error that comes from a file on one line, which
# would lose the four parts.
$script:FaultCall = [scriptblock]::Create('param($Name, $Peers) Invoke-TI -Name $Name -AdditionalCommands $Peers')
$script:FaultCheck = [scriptblock]::Create('param($Name, $Tool) Assert-TIFaultResult -Name $Name -Tool $Tool')

function Assert-TIFaultResult {
    # A function of its own, so that its error ends only the statement with the missing command.
    [CmdletBinding()]
    param([string]$Name, [psobject]$Tool)
    if ($null -eq $Tool -or [string]::IsNullOrWhiteSpace($Tool.Path)) {
        $PSCmdlet.ThrowTerminatingError((New-TINotFoundError -Term $Name -Reason 'The install ended, but its program was not found.' -Decision Approved))
    }
}

function Get-TICallerErrorAction {
    # $ErrorActionPreference where the missing command was called. A module does not see the one of its caller.
    param([object[]]$Caller = @())
    foreach ($frame in $Caller) {
        $variables = $frame.GetFrameVariables()
        if ($variables.ContainsKey('ErrorActionPreference')) { return [string]$variables['ErrorActionPreference'].Value }
    }
    return [string]$global:ErrorActionPreference
}

function New-TIShimScriptBlock {
    # Bound to the ToolInstall module so $script: state stays intact (never GetNewClosure()).
    $mod = $ExecutionContext.SessionState.Module
    $body = {
        begin {
            $invName = Normalize-TICommandName -Name $MyInvocation.InvocationName
            $lineKey = "$($MyInvocation.Line)"
            $shouldRun = $true
            $tool = $null
            $sp = $null
            $ready = $false
            # PowerShell ends only the statement with a missing command, and a script goes on, unless the caller has
            # $ErrorActionPreference = 'Stop'. Errors below are not caught here, so this makes them do the same. In a
            # pipeline the other commands must not run without this one: '... | Out-File x' would empty x.
            $callerAction = Get-TICallerErrorAction -Caller @(Get-PSCallStack | Select-Object -Skip 1)
            $ErrorActionPreference = if ($MyInvocation.PipelineLength -gt 1) { 'Stop' } else { $callerAction }

            # Check if an earlier stage in this same pipeline already resolved/installed or declined this command
            if ($MyInvocation.PipelineLength -gt 1 -and
                $script:PipelineBatchCache.ContainsKey($lineKey) -and
                $script:PipelineBatchCache[$lineKey].ContainsKey($invName)) {
                $cached = $script:PipelineBatchCache[$lineKey][$invName]
                if ($cached.Failed) {
                    throw (New-TINotFoundError -Term $MyInvocation.InvocationName -Reason 'It was not installed. The other commands of this pipeline were looked up with it, and that failed or was declined.' -Decision $script:LastFaultDecision)
                }
                $tool = $cached.Tool
                $ready = $true
            } else {
                $peers = Get-TIPipelinePeers -CurrentCommand $invName -InvocationLine $MyInvocation.Line -PipelineLength $MyInvocation.PipelineLength
                if ($MyInvocation.PipelineLength -gt 1 -and $peers.Count -gt 0) {
                    try {
                        $tool = & $script:FaultCall $invName $peers
                        # Cache resolved paths for peer commands in this pipeline
                        $batchMap = @{}
                        if ($tool.PSObject.Properties['BatchTools'] -and $null -ne $tool.BatchTools) {
                            foreach ($k in $tool.BatchTools.Keys) {
                                $batchMap[$k] = [pscustomobject]@{ Failed = $false; Tool = $tool.BatchTools[$k] }
                            }
                        }
                        $script:PipelineBatchCache[$lineKey] = $batchMap
                        $ready = $true
                    } catch {
                        $failMap = @{}
                        foreach ($p in $peers) {
                            $failMap[$p] = [pscustomobject]@{ Failed = $true; Tool = $null }
                        }
                        $script:PipelineBatchCache[$lineKey] = $failMap
                        throw
                    }
                } else {
                    # After an error this goes on with the next statement, and $tool stays empty.
                    $tool = & $script:FaultCall $invName $peers
                    $ready = $null -ne $tool
                }
            }
            if ($ready) {
                & $script:FaultCheck $MyInvocation.InvocationName $tool
                $ready = -not [string]::IsNullOrWhiteSpace($tool.Path)
            }
            $ErrorActionPreference = $callerAction

            if (-not $ready) {
                $shouldRun = $false
            } elseif ($tool.PSObject.Properties['Resume'] -and $tool.Resume -eq $false) {
                Write-TIProblem -Goal "Running '$invName' after installing it" -Problem "It is installed, at '$($tool.Path)', but it cannot run in this window yet." -NextSteps "Open a new PowerShell window and run '$invName' there", 'If it still does not run, restart Windows'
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
                $captureSteps = @(Get-TICaptureSteps -Tool $toolDef)
                if ($captureSteps.Count -gt 0 -and $toolPath -notmatch '\.ps1$' -and (Test-TIResumeCaptureSafe -Invocation $MyInvocation)) {
                    Invoke-TICapturedResume -FilePath $toolPath -Arguments $args -Tool $toolDef -Steps $captureSteps -CommandLine ((@($MyInvocation.InvocationName) + @($args | ForEach-Object { if ("$_" -match '\s') { "'$_'" } else { "$_" } })) -join ' ')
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

function Test-TIHandlerContention {
    if (-not $script:HandlerEnabled) { return $false }
    $current = $ExecutionContext.InvokeCommand.CommandNotFoundAction
    if ($null -ne $script:RegisteredHandler -and -not [object]::ReferenceEquals($current, $script:RegisteredHandler)) {
        Write-TIProblem -Goal 'Offering to install commands that are missing' -Problem 'Another module or script has replaced the command-not-found handler of ToolInstall in this window.' -NextSteps 'Run Enable-TI -Force to put it back', "To keep both, load the other module before ToolInstall in your profile: $PROFILE"
        return $true
    }
    return $false
}

function Register-TIFeedbackProvider {
    $fbInterface = 'System.Management.Automation.Subsystem.Feedback.IFeedbackProvider' -as [type]
    $subMgr = 'System.Management.Automation.Subsystem.SubsystemManager' -as [type]
    if ($null -eq $fbInterface -or $null -eq $subMgr) {
        Write-TIFallback "PowerShell $($PSVersionTable.PSVersion) has no feedback providers, which need 7.4 or later" 'no suggestions'
        return $false
    }

    if (-not ('ToolInstall.SuggestFeedbackProvider' -as [type])) {
        $code = @(
            'using System;'
            'using System.Collections.Generic;'
            'using System.Threading;'
            'using System.Management.Automation.Subsystem.Feedback;'
            'namespace ToolInstall {'
            '  public sealed class SuggestFeedbackProvider : IFeedbackProvider {'
            '    public static readonly Guid ProviderId = new Guid("7c9e6679-7425-40de-944b-e07fc1f90ae7");'
            '    public static Func<string, string> SuggestionResolver;'
            '    public Guid Id => ProviderId;'
            '    public string Name => "ToolInstall";'
            '    public string Description => "Suggests ToolInstall install plans for missing commands.";'
            '    public FeedbackTrigger Trigger => FeedbackTrigger.CommandNotFound;'
            '    public FeedbackItem GetFeedback(FeedbackContext context, CancellationToken token) {'
            '      if (context == null || context.LastError == null || SuggestionResolver == null) return null;'
            '      string cmd = context.LastError.TargetObject as string;'
            '      if (string.IsNullOrWhiteSpace(cmd)) return null;'
            '      try {'
            '        string suggestion = SuggestionResolver(cmd);'
            '        if (string.IsNullOrWhiteSpace(suggestion)) return null;'
            '        return new FeedbackItem("ToolInstall can install this command:", new List<string> { suggestion });'
            '      } catch { return null; }'
            '    }'
            '  }'
            '}'
        ) -join "`n"
        try {
            Add-Type -TypeDefinition $code -ErrorAction Stop
        } catch {
            Write-TIFallback 'Failed compiling SuggestFeedbackProvider' 'no suggestions' $_
            return $false
        }
    }

    $mod = $ExecutionContext.SessionState.Module
    $resolverSb = {
        param([string]$cmd)
        $norm = Normalize-TICommandName -Name $cmd
        if ([string]::IsNullOrWhiteSpace($norm)) { return $null }
        Initialize-TICatalogIndex
        if ($script:CommandIndex.ContainsKey($norm.ToLowerInvariant())) {
            $tool = $script:CommandIndex[$norm.ToLowerInvariant()][0]
            $r = @($tool.recipes)[0]
            return "Run 'Invoke-TI -Name $norm' ($($tool.name) via $($r.mechanism) $($r.package))"
        }
        return $null
    }
    $boundResolver = if ($null -ne $mod) { $mod.NewBoundScriptBlock($resolverSb) } else { $resolverSb }

    [ToolInstall.SuggestFeedbackProvider]::SuggestionResolver = [Func[string, string]]{
        param([string]$c)
        return (& $boundResolver $c)
    }.GetNewClosure()

    try {
        $provider = [ToolInstall.SuggestFeedbackProvider]::new()
        $subMgr::RegisterSubsystem([System.Management.Automation.Subsystem.SubsystemKind]::FeedbackProvider, $provider)
        $script:FeedbackProviderRegistered = $true
        return $true
    } catch {
        Write-TIFallback 'Failed registering FeedbackProvider' 'no suggestions' $_
        return $false
    }
}

function Unregister-TIFeedbackProvider {
    if (-not $script:FeedbackProviderRegistered) { return }
    $subMgr = 'System.Management.Automation.Subsystem.SubsystemManager' -as [type]
    if ($null -ne $subMgr -and ('ToolInstall.SuggestFeedbackProvider' -as [type])) {
        try {
            $subMgr::UnregisterSubsystem([System.Management.Automation.Subsystem.SubsystemKind]::FeedbackProvider, [ToolInstall.SuggestFeedbackProvider]::ProviderId)
        } catch { Write-TIFallback 'Could not unregister the feedback provider' 'leaving it until PowerShell closes' $_ }
    }
    $script:FeedbackProviderRegistered = $false
}

function Register-TIHintHandler {
    # Wraps commands of tools with onFailure setup, when typed at the prompt, so a failure can be followed by
    # a setup hint. Chains any previous PostCommandLookupAction and is restored by Unregister.
    if ($script:HintHandlerEnabled) { return }
    Update-TIHintIndex
    $script:CachedHintShim = New-TIHintShimScriptBlock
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
            $key = Normalize-TICommandName -Name $name
            if ($null -eq $script:HintCommandSet -or -not $script:HintCommandSet.Contains($key)) { return }
            $script:HintPaths[$key.ToLowerInvariant()] = $cmd.Source
            $e.CommandScriptBlock = $script:CachedHintShim
        } catch {
            Write-TIFallback "Hint handler error for '$name'" 'running the command without setup hints' $_
        }
    }
    $bound = if ($null -ne $mod) { $mod.NewBoundScriptBlock($body) } else { $body }
    $script:RegisteredHintHandler = [System.EventHandler[System.Management.Automation.CommandLookupEventArgs]]$bound
    $ExecutionContext.InvokeCommand.PostCommandLookupAction = $script:RegisteredHintHandler
    $script:HintHandlerEnabled = $true
}

function Unregister-TIHintHandler {
    if (-not $script:HintHandlerEnabled) { return }
    $current = $ExecutionContext.InvokeCommand.PostCommandLookupAction
    if ([object]::ReferenceEquals($current, $script:RegisteredHintHandler)) {
        $ExecutionContext.InvokeCommand.PostCommandLookupAction = $script:PreviousPostCommandLookupAction
    } else {
        Write-TIFallback 'Another module has replaced the PostCommandLookupAction handler of ToolInstall' 'leaving the other handler in place' -Show
    }
    $script:PreviousPostCommandLookupAction = $null
    $script:RegisteredHintHandler = $null
    $script:HintHandlerEnabled = $false
}
