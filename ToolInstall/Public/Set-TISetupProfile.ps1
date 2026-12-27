function Set-TISetupProfile {
    <#
    .SYNOPSIS
        Saves non-secret setup answers so faults ask nothing. Never put tokens or passwords here.
    .EXAMPLE
        Set-TISetupProfile -Value @{ 'identity.name' = 'Jeffrey Snover'; 'identity.email' = '123+me@users.noreply.github.com' }
    .EXAMPLE
        Set-TISetupProfile -Remove 'identity.email'
    #>
    [CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Set')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Set', Position = 0)][hashtable]$Value,
        [Parameter(Mandatory, ParameterSetName = 'Remove')][string[]]$Remove,
        [Parameter(ParameterSetName = 'Set')][switch]$Replace
    )

    $data = if ($Replace) { @{} } else { Get-TISetupProfileData }
    if ($PSCmdlet.ParameterSetName -eq 'Remove') {
        foreach ($k in $Remove) { $data.Remove($k) }
    } else {
        foreach ($k in $Value.Keys) {
            if ($k -match '(?i)token|secret|password|passwd|apikey|api_key') {
                throw "Refusing to store '$k': the setup profile holds no secrets. Sign in through the tool itself."
            }
            if ([string]::IsNullOrWhiteSpace([string]$Value[$k])) { $data.Remove($k) } else { $data[$k] = [string]$Value[$k] }
        }
    }
    if ($PSCmdlet.ShouldProcess((Get-TISetupProfilePath), 'Save setup profile')) {
        Save-TISetupProfileData -Answers $data
    }
}
