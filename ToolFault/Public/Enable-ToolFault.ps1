function Enable-ToolFault {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$Persist,
        [switch]$SuggestOnly,
        [switch]$Force,
        [switch]$PassThru
    )

    Initialize-ToolFaultHandlerState
    $null = Get-ToolFaultEffectiveConfig -Refresh
    Initialize-ToolFaultCatalogIndex

    if ($SuggestOnly) {
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            # Feedback providers do not exist here. Change nothing, and never persist a line that cannot work.
            Write-Error 'ToolFault: -SuggestOnly needs PowerShell 7.4 or later. In Windows PowerShell, use Enable-ToolFault without it.'
            return
        }
        if ($PSCmdlet.ShouldProcess('FeedbackProvider subsystem', 'Register ToolFault suggest-only feedback provider')) {
            if ($script:HandlerEnabled) {
                Disable-ToolFault -Confirm:$false
            }
            $ok = Register-ToolFaultFeedbackProvider
            if (-not $ok) {
                Write-Warning 'ToolFault: Could not register IFeedbackProvider in this PowerShell host.'
            }
        }
    } else {
        $current = $ExecutionContext.InvokeCommand.CommandNotFoundAction
        if ($script:HandlerEnabled -and -not $Force) {
            if ($null -ne $script:RegisteredHandler -and -not [object]::ReferenceEquals($current, $script:RegisteredHandler)) {
                Write-Warning 'ToolFault: CommandNotFoundAction was overwritten by another module. Re-registering ToolFault handler.'
            } else {
                if ($Persist) {
                    Add-ToolFaultProfileLine -SuggestOnly:$false
                }
                if ($PassThru) {
                    return [pscustomobject]@{ Enabled = $true; Mode = 'Fault'; Persisted = [bool]$Persist }
                }
                return
            }
        }

        if ($PSCmdlet.ShouldProcess('$ExecutionContext.InvokeCommand.CommandNotFoundAction', 'Register ToolFault handler')) {
            if ($script:FeedbackProviderRegistered) {
                Unregister-ToolFaultFeedbackProvider
            }

            # Do not chain onto our own previous handler on -Force
            if (-not $script:HandlerEnabled -or (-not [object]::ReferenceEquals($current, $script:RegisteredHandler))) {
                $script:PreviousCommandNotFoundAction = $current
            }

            $shim = New-ToolFaultShimScriptBlock
            $mod = $ExecutionContext.SessionState.Module

            $handlerBody = {
                param($name, $e)
                try {
                    if ($null -ne $script:PreviousCommandNotFoundAction) {
                        $script:PreviousCommandNotFoundAction.Invoke($name, $e)
                        if ($e.StopSearch) { return }
                    }
                    if (Test-ToolFaultCandidate -Name $name -Origin $e.CommandOrigin) {
                        $norm = Normalize-ToolFaultCommandName -Name $name
                        $script:PendingPipelineBatch.Add([pscustomobject]@{
                            Name = $norm
                            Time = [DateTime]::UtcNow
                        })
                        $e.CommandScriptBlock = $script:CachedShimScriptBlock
                    }
                } catch {
                    Add-ToolFaultTrace "Handler error for '$name': $($_.Exception.Message)"
                }
            }

            $script:CachedShimScriptBlock = $shim
            $boundHandler = if ($null -ne $mod) { $mod.NewBoundScriptBlock($handlerBody) } else { $handlerBody }
            $script:RegisteredHandler = [System.EventHandler[System.Management.Automation.CommandLookupEventArgs]]$boundHandler
            $ExecutionContext.InvokeCommand.CommandNotFoundAction = $script:RegisteredHandler
            $script:HandlerEnabled = $true

            # Setup hints on later runs: wrap only commands of tools that declare onFailure setup.
            if ((Get-ToolFaultEffectiveConfig).SetupHints) { Register-ToolFaultHintHandler }
        }
    }

    if ($Persist) {
        if ($PSCmdlet.ShouldProcess($PROFILE, 'Add ToolFault startup line to PowerShell profile')) {
            Add-ToolFaultProfileLine -SuggestOnly:$SuggestOnly
        }
    }

    if ($PassThru) {
        return [pscustomobject]@{
            Enabled   = $script:HandlerEnabled -or $script:FeedbackProviderRegistered
            Mode      = if ($SuggestOnly) { 'SuggestOnly' } else { 'Fault' }
            Persisted = [bool]$Persist
        }
    }
}

function Add-ToolFaultProfileLine {
    param([switch]$SuggestOnly)
    $profilePath = $PROFILE
    if ([string]::IsNullOrWhiteSpace($profilePath)) { return }
    $parent = Split-Path -Parent $profilePath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $marker = '# ToolFault'
    $enableCmd = if ($SuggestOnly) { 'Enable-ToolFault -SuggestOnly' } else { 'Enable-ToolFault' }
    $line = "Import-Module ToolFault; $enableCmd $marker"

    if (Test-Path -LiteralPath $profilePath) {
        $file = Read-ToolFaultProfileFile -Path $profilePath
        $found = $false
        $lines = @(foreach ($l in $file.Lines) {
            if ($l.Contains($marker)) { $found = $true; $line } else { $l }
        })
        if (-not $found) { $lines += $line }
        Write-ToolFaultProfileFile -Path $profilePath -Lines $lines -Encoding $file.Encoding
        return
    }
    Write-ToolFaultProfileFile -Path $profilePath -Lines @($line) -Encoding ([System.Text.UTF8Encoding]::new($false))
}
