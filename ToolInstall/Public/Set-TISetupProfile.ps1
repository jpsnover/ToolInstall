function Set-TISetupProfile {
    <#
    .SYNOPSIS
        Saves or removes setup answers, so that ToolInstall does not have to ask for them.
    .DESCRIPTION
        Adds the answers you give to the ones already saved. Never put passwords or tokens here: names that
        look like one, such as api_key, are refused.
    .PARAMETER Value
        A hashtable of answers. The keys that the catalog uses today are identity.name and identity.email.
        Put each key in quotes, because it contains a dot. An empty value removes that answer.
    .PARAMETER Remove
        The keys of the answers to remove. A key that does not exist is ignored.
    .PARAMETER Replace
        Removes all the saved answers first, so that only the ones in -Value are left.
    .PARAMETER WhatIf
        Shows which file would be saved, without saving it.
    .PARAMETER Confirm
        Asks before saving.
    .EXAMPLE
        Set-TISetupProfile -Value @{ 'identity.name' = 'Ana Silva'; 'identity.email' = 'ana@example.com' }

        Saves the name and email to offer for git.
    .EXAMPLE
        Set-TISetupProfile -Remove identity.email

        Removes one answer.
    .EXAMPLE
        Set-TISetupProfile -Value @{ 'identity.name' = 'Ana Silva' } -Replace

        Keeps only this answer.
    .OUTPUTS
        None.
    .LINK
        Get-TISetupProfile
    .LINK
        Export-TISetupProfile
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Set')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Set', Position = 0)][hashtable]$Value,
        [Parameter(Mandatory, ParameterSetName = 'Remove')][string[]]$Remove,
        [Parameter(ParameterSetName = 'Set')][switch]$Replace
    )
    # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
    trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }

    $data = if ($Replace) { @{} } else { Get-TISetupProfileData }
    if ($PSCmdlet.ParameterSetName -eq 'Remove') {
        foreach ($k in $Remove) { $data.Remove($k) }
    } else {
        foreach ($k in $Value.Keys) {
            if ($k -match '(?i)token|secret|password|passwd|apikey|api_key') {
                throw (New-TIError -Goal "Saving the setup answer '$k'" -Problem "The name '$k' looks like a secret, and the setup profile holds no secrets: it is a plain text file." -NextSteps 'Sign in through the tool itself, for example: gh auth login', 'If it is not a secret, use another name' -ErrorId SecretRefused -Category SecurityError -TargetObject $k)
            }
            if ([string]::IsNullOrWhiteSpace([string]$Value[$k])) { $data.Remove($k) } else { $data[$k] = [string]$Value[$k] }
        }
    }
    if ($PSCmdlet.ShouldProcess((Get-TISetupProfilePath), 'Save setup profile')) {
        Save-TISetupProfileData -Answers $data
    }
}
