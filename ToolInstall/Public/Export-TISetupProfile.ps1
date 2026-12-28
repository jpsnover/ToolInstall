function Export-TISetupProfile {
    <#
    .SYNOPSIS
        Writes your setup answers to a file, to use on another PC.
    .DESCRIPTION
        The file is JSON. It holds no passwords or tokens, but it can hold your name and email address.
    .PARAMETER Path
        The file to write. A file that exists is replaced.
    .PARAMETER WhatIf
        Shows which file would be written, without writing it.
    .PARAMETER Confirm
        Asks before writing.
    .EXAMPLE
        Export-TISetupProfile .\setup-profile.json

        Writes the answers to a file in this folder.
    .EXAMPLE
        Export-TISetupProfile -Path $env:OneDrive\setup-profile.json

        Writes them to OneDrive, where another PC can read them.
    .OUTPUTS
        None.
    .LINK
        Import-TISetupProfile
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory, Position = 0)][string]$Path)
    $data = Get-TISetupProfileData
    $doc = [ordered]@{ schema = 1; kind = 'ToolInstallSetupProfile'; answers = $data }
    if ($PSCmdlet.ShouldProcess($Path, 'Export setup profile')) {
        Write-TIUtf8File -Path $Path -Text ($doc | ConvertTo-Json -Depth 5)
    }
}
