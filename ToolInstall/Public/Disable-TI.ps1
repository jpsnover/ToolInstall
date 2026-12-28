function Disable-TI {
    <#
    .SYNOPSIS
        Turns ToolInstall off, so that missing commands give the normal PowerShell error again.
    .DESCRIPTION
        Removes the hook that Enable-TI added to this session, and puts back the one that was there before.
        Tools that you installed stay installed.
    .PARAMETER Persist
        Also removes the line that Enable-TI -Persist added to your profile, so new sessions start with
        ToolInstall off. It also removes the block that ToolInstall manages in your profile, which holds
        the start-up lines of tools such as starship and zoxide, and the notepad alias.
    .PARAMETER WhatIf
        Shows what would change, without changing it.
    .PARAMETER Confirm
        Asks before each change.
    .EXAMPLE
        Disable-TI

        Turns ToolInstall off for this session only.
    .EXAMPLE
        Disable-TI -Persist -WhatIf

        Shows what would be removed from your profile, without removing it.
    .EXAMPLE
        Disable-TI -Persist

        Turns it off for this session and for new ones.
    .OUTPUTS
        None.
    .LINK
        Enable-TI
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$Persist
    )

    if ($script:HandlerEnabled) {
        if ($PSCmdlet.ShouldProcess('$ExecutionContext.InvokeCommand.CommandNotFoundAction', 'Restore previous command-not-found handler')) {
            $current = $ExecutionContext.InvokeCommand.CommandNotFoundAction
            if ($null -ne $script:RegisteredHandler -and -not [object]::ReferenceEquals($current, $script:RegisteredHandler)) {
                Write-TIFallback 'Another module has replaced the CommandNotFoundAction handler of ToolInstall' 'leaving the other handler in place' -Show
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
