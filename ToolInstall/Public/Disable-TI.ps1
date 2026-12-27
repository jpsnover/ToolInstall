function Disable-TI {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$Persist
    )

    if ($script:HandlerEnabled) {
        if ($PSCmdlet.ShouldProcess('$ExecutionContext.InvokeCommand.CommandNotFoundAction', 'Restore previous command-not-found handler')) {
            $current = $ExecutionContext.InvokeCommand.CommandNotFoundAction
            if ($null -ne $script:RegisteredHandler -and -not [object]::ReferenceEquals($current, $script:RegisteredHandler)) {
                Write-Warning 'ToolInstall: CommandNotFoundAction was overwritten by another module; leaving current handler intact.'
            } else {
                $ExecutionContext.InvokeCommand.CommandNotFoundAction = $script:PreviousCommandNotFoundAction
            }
            $script:PreviousCommandNotFoundAction = $null
            $script:RegisteredHandler = $null
            $script:HandlerEnabled = $false
        }
    }

    if ($script:HintHandlerEnabled -and $PSCmdlet.ShouldProcess('$ExecutionContext.InvokeCommand.PostCommandLookupAction', 'Remove ToolInstall setup-hint handler')) {
        Unregister-TIHintHandler
    }

    if ($script:FeedbackProviderRegistered) {
        if ($PSCmdlet.ShouldProcess('FeedbackProvider subsystem', 'Unregister ToolInstall suggest-only feedback provider')) {
            Unregister-TIFeedbackProvider
        }
    }

    if ($Persist -and -not [string]::IsNullOrWhiteSpace($PROFILE) -and (Test-Path -LiteralPath $PROFILE)) {
        if ($PSCmdlet.ShouldProcess($PROFILE, 'Remove ToolInstall startup line from PowerShell profile')) {
            $file = Read-TIProfileFile -Path $PROFILE
            $lines = @($file.Lines | Where-Object { $_ -notmatch '# ToolInstall' })
            Write-TIProfileFile -Path $PROFILE -Lines $lines -Encoding $file.Encoding
        }
    }
    if ($Persist) {
        $managed = Get-TIProfilePath
        if (-not [string]::IsNullOrWhiteSpace($managed) -and (Test-Path -LiteralPath $managed) -and
            $PSCmdlet.ShouldProcess($managed, 'Remove the ToolInstall-managed shell init block')) {
            $null = Set-TIProfileBlock -Lines @()
        }
    }
}
