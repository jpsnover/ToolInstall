function Enable-TI {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$Persist,
        [switch]$SuggestOnly,
        [switch]$Force,
        [switch]$PassThru
    )

    Initialize-TIHandlerState
    $null = Get-TIEffectiveConfig -Refresh
    Initialize-TICatalogIndex

    if ($SuggestOnly) {
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            # Feedback providers do not exist here. Change nothing, and never persist a line that cannot work.
            Write-Error 'ToolInstall: -SuggestOnly needs PowerShell 7.4 or later. In Windows PowerShell, use Enable-TI without it.'
            return
        }
        if ($PSCmdlet.ShouldProcess('FeedbackProvider subsystem', 'Register ToolInstall suggest-only feedback provider')) {
            if ($script:HandlerEnabled) {
                Disable-TI -Confirm:$false
            }
            $ok = Register-TIFeedbackProvider
            if (-not $ok) {
                Write-Warning 'ToolInstall: Could not register IFeedbackProvider in this PowerShell host.'
            }
        }
    } else {
        $current = $ExecutionContext.InvokeCommand.CommandNotFoundAction
        if ($script:HandlerEnabled -and -not $Force) {
            if ($null -ne $script:RegisteredHandler -and -not [object]::ReferenceEquals($current, $script:RegisteredHandler)) {
                Write-Warning 'ToolInstall: CommandNotFoundAction was overwritten by another module. Re-registering ToolInstall handler.'
            } else {
                if ($Persist) {
                    Add-TIProfileLine -SuggestOnly:$false
                }
                if ($PassThru) {
                    return [pscustomobject]@{ Enabled = $true; Mode = 'Fault'; Persisted = [bool]$Persist }
                }
                return
            }
        }

        if ($PSCmdlet.ShouldProcess('$ExecutionContext.InvokeCommand.CommandNotFoundAction', 'Register ToolInstall handler')) {
            if ($script:FeedbackProviderRegistered) {
                Unregister-TIFeedbackProvider
            }

            # Do not chain onto our own previous handler on -Force
            if (-not $script:HandlerEnabled -or (-not [object]::ReferenceEquals($current, $script:RegisteredHandler))) {
                $script:PreviousCommandNotFoundAction = $current
            }

            $shim = New-TIShimScriptBlock
            $mod = $ExecutionContext.SessionState.Module

            $handlerBody = {
                param($name, $e)
                try {
                    if ($null -ne $script:PreviousCommandNotFoundAction) {
                        $script:PreviousCommandNotFoundAction.Invoke($name, $e)
                        if ($e.StopSearch) { return }
                    }
                    if (Test-TICandidate -Name $name -Origin $e.CommandOrigin) {
                        $norm = Normalize-TICommandName -Name $name
                        $script:PendingPipelineBatch.Add([pscustomobject]@{
                            Name = $norm
                            Time = [DateTime]::UtcNow
                        })
                        $e.CommandScriptBlock = $script:CachedShimScriptBlock
                    }
                } catch {
                    Add-TITrace "Handler error for '$name': $($_.Exception.Message)"
                }
            }

            $script:CachedShimScriptBlock = $shim
            $boundHandler = if ($null -ne $mod) { $mod.NewBoundScriptBlock($handlerBody) } else { $handlerBody }
            $script:RegisteredHandler = [System.EventHandler[System.Management.Automation.CommandLookupEventArgs]]$boundHandler
            $ExecutionContext.InvokeCommand.CommandNotFoundAction = $script:RegisteredHandler
            $script:HandlerEnabled = $true

            # Setup hints on later runs: wrap only commands of tools that declare onFailure setup.
            if ((Get-TIEffectiveConfig).SetupHints) { Register-TIHintHandler }
        }
    }

    if ($Persist) {
        if ($PSCmdlet.ShouldProcess($PROFILE, 'Add ToolInstall startup line to PowerShell profile')) {
            Add-TIProfileLine -SuggestOnly:$SuggestOnly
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

function Add-TIProfileLine {
    param([switch]$SuggestOnly)
    $profilePath = $PROFILE
    if ([string]::IsNullOrWhiteSpace($profilePath)) { return }
    $parent = Split-Path -Parent $profilePath
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $marker = '# ToolInstall'
    $enableCmd = if ($SuggestOnly) { 'Enable-TI -SuggestOnly' } else { 'Enable-TI' }
    $line = "Import-Module ToolInstall; $enableCmd $marker"

    if (Test-Path -LiteralPath $profilePath) {
        $file = Read-TIProfileFile -Path $profilePath
        $found = $false
        $lines = @(foreach ($l in $file.Lines) {
            if ($l.Contains($marker)) { $found = $true; $line } else { $l }
        })
        if (-not $found) { $lines += $line }
        Write-TIProfileFile -Path $profilePath -Lines $lines -Encoding $file.Encoding
        return
    }
    Write-TIProfileFile -Path $profilePath -Lines @($line) -Encoding ([System.Text.UTF8Encoding]::new($false))
}
