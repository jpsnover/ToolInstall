function Import-TISetupProfile {
    <#
    .SYNOPSIS
        Reads setup answers from a file that Export-TISetupProfile wrote.
    .DESCRIPTION
        Adds the answers in the file to yours. If both have the same answer, the one in the file is kept.
        A file that is not a ToolInstall setup profile is refused.
    .PARAMETER Path
        The file to read.
    .PARAMETER Replace
        Removes all your saved answers first, so that only the ones in the file are left.
    .PARAMETER WhatIf
        Shows what would be imported, without saving it.
    .PARAMETER Confirm
        Asks before importing.
    .EXAMPLE
        Import-TISetupProfile .\setup-profile.json

        Adds the answers in the file to yours.
    .EXAMPLE
        Import-TISetupProfile -Path $env:OneDrive\setup-profile.json -Replace

        Uses only the answers in the file.
    .OUTPUTS
        None.
    .LINK
        Export-TISetupProfile
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory, Position = 0)][string]$Path, [switch]$Replace)
    $doc = ConvertFrom-TIJsonHashtable -Json (Get-Content -LiteralPath $Path -Raw -Encoding utf8 -ErrorAction Stop)
    if ($doc.kind -ne 'ToolInstallSetupProfile' -or $doc.answers -isnot [System.Collections.IDictionary]) {
        throw "'$Path' is not a ToolInstall setup profile."
    }
    if ($PSCmdlet.ShouldProcess((Get-TISetupProfilePath), "Import setup profile from '$Path'")) {
        Set-TISetupProfile -Value ([hashtable]$doc.answers) -Replace:$Replace -Confirm:$false
    }
}
