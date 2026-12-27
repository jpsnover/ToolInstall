function Import-TISetupProfile {
    <#
    .SYNOPSIS
        Merges a setup profile exported on another machine into this one.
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
