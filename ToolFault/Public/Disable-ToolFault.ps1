function Disable-ToolFault {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$Persist
    )

    if ($script:HandlerEnabled) {
        if ($PSCmdlet.ShouldProcess('$ExecutionContext.InvokeCommand.CommandNotFoundAction', 'Restore previous command-not-found handler')) {
            $current = $ExecutionContext.InvokeCommand.CommandNotFoundAction
            if ($null -ne $script:RegisteredHandler -and -not [object]::ReferenceEquals($current, $script:RegisteredHandler)) {
                Write-Warning 'ToolFault: CommandNotFoundAction was overwritten by another module; leaving current handler intact.'
            } else {
                $ExecutionContext.InvokeCommand.CommandNotFoundAction = $script:PreviousCommandNotFoundAction
            }
            $script:PreviousCommandNotFoundAction = $null
            $script:RegisteredHandler = $null
            $script:HandlerEnabled = $false
        }
    }

    if ($script:HintHandlerEnabled -and $PSCmdlet.ShouldProcess('$ExecutionContext.InvokeCommand.PostCommandLookupAction', 'Remove ToolFault setup-hint handler')) {
        Unregister-ToolFaultHintHandler
    }

    if ($script:FeedbackProviderRegistered) {
        if ($PSCmdlet.ShouldProcess('FeedbackProvider subsystem', 'Unregister ToolFault suggest-only feedback provider')) {
            Unregister-ToolFaultFeedbackProvider
        }
    }

    if ($Persist -and -not [string]::IsNullOrWhiteSpace($PROFILE) -and (Test-Path -LiteralPath $PROFILE)) {
        if ($PSCmdlet.ShouldProcess($PROFILE, 'Remove ToolFault startup line from PowerShell profile')) {
            $file = Read-ToolFaultProfileFile -Path $PROFILE
            $lines = @($file.Lines | Where-Object { $_ -notmatch '# ToolFault' })
            Write-ToolFaultProfileFile -Path $PROFILE -Lines $lines -Encoding $file.Encoding
        }
    }
    if ($Persist) {
        $managed = Get-ToolFaultProfilePath
        if (-not [string]::IsNullOrWhiteSpace($managed) -and (Test-Path -LiteralPath $managed) -and
            $PSCmdlet.ShouldProcess($managed, 'Remove the ToolFault-managed shell init block')) {
            $null = Set-ToolFaultProfileBlock -Lines @()
        }
    }
}
