function Enable-TI {
    <#
    .SYNOPSIS
        Turns ToolInstall on, so that typing a missing command offers to install it.
    .DESCRIPTION
        Hooks PowerShell's command lookup in this session. When you type a command that is not installed,
        ToolInstall shows a plan, asks for consent, installs the tool and then runs what you typed. The same
        happens when a script or function that you run needs a missing command: the script waits for your
        answer and then goes on. Set-TIConfig -FaultOrigin changes where ToolInstall reacts.

        Importing the module does not do this by itself. Install-Tool, Invoke-TI and the other commands
        work without it. Use -Persist to turn it on in new sessions too, and Disable-TI to turn it off.
    .PARAMETER Persist
        Also adds a line to your PowerShell profile ($PROFILE), so new sessions start with ToolInstall on.
        Running it again updates that line instead of adding another. PowerShell 7 and Windows PowerShell
        have separate profiles, so run it once in each one you use.
    .PARAMETER SuggestOnly
        Shows which command would install the missing tool, but does not offer to install it. Only commands
        in the catalog get a suggestion. Needs PowerShell 7.4 or later.
    .PARAMETER Force
        Registers the hook again, even if it is already on. Use it if another module has replaced the hook.
    .PARAMETER PassThru
        Returns an object with the properties Enabled, Mode (Fault or SuggestOnly) and Persisted.
        Without it, the command returns nothing.
    .PARAMETER WhatIf
        Shows what would change, without changing it.
    .PARAMETER Confirm
        Asks before each change.
    .EXAMPLE
        Enable-TI

        Turns ToolInstall on for this session only.
    .EXAMPLE
        Enable-TI -Persist

        Turns it on now, and in new sessions through your profile.
    .EXAMPLE
        Enable-TI -SuggestOnly

        Only suggests how to install a missing command.
    .OUTPUTS
        None, or a status object with -PassThru.
    .LINK
        Disable-TI
    .LINK
        Set-TIConfig
    #>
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
        if ($PSVersionTable.PSVersion -lt [version]'7.4') {
            # Feedback providers do not exist here. Change nothing, and never persist a line that cannot work.
            Write-Error -ErrorRecord (New-TIError -Goal 'Turning on suggestions' -Problem "-SuggestOnly needs PowerShell 7.4 or later. This is $($PSVersionTable.PSVersion)." -NextSteps 'Run Enable-TI without -SuggestOnly: it asks before it installs anything', 'Or get a newer PowerShell: Install-Tool powershell' -ErrorId NeedsNewerPowerShell -Category NotImplemented)
            return
        }
        if ($PSCmdlet.ShouldProcess('FeedbackProvider subsystem', 'Register ToolInstall suggest-only feedback provider')) {
            if ($script:HandlerEnabled) {
                Disable-TI -Confirm:$false
            }
            $ok = Register-TIFeedbackProvider
            if (-not $ok) {
                Write-TIProblem -Goal 'Turning on suggestions' -Problem "This program ($($Host.Name), PowerShell $($PSVersionTable.PSVersion)) did not accept the feedback provider." -NextSteps "See the reason in the log: Get-Content '$(Join-Path (Get-TIDataDir) 'toolinstall.log')' -Tail 20", 'Run Enable-TI without -SuggestOnly: it does not need feedback providers'
            }
        }
    } else {
        $current = $ExecutionContext.InvokeCommand.CommandNotFoundAction
        if ($script:HandlerEnabled -and -not $Force) {
            if ($null -ne $script:RegisteredHandler -and -not [object]::ReferenceEquals($current, $script:RegisteredHandler)) {
                Write-TIFallback 'Another module has replaced the CommandNotFoundAction handler of ToolInstall' 'registering it again, which calls the other handler first' -Show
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
                    Write-TIFallback "Handler error for '$name'" 'the error of PowerShell itself' $_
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

    if (-not $WhatIfPreference) { Show-TIUpdateNotice }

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
