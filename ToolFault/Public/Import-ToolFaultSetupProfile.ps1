function Import-ToolFaultSetupProfile {
    <#
    .SYNOPSIS
        Merges a setup profile exported on another machine into this one.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory, Position = 0)][string]$Path, [switch]$Replace)
    $doc = ConvertFrom-ToolFaultJsonHashtable -Json (Get-Content -LiteralPath $Path -Raw -Encoding utf8 -ErrorAction Stop)
    if ($doc.kind -ne 'ToolFaultSetupProfile' -or $doc.answers -isnot [System.Collections.IDictionary]) {
        throw "'$Path' is not a ToolFault setup profile."
    }
    if ($PSCmdlet.ShouldProcess((Get-ToolFaultSetupProfilePath), "Import setup profile from '$Path'")) {
        Set-ToolFaultSetupProfile -Value ([hashtable]$doc.answers) -Replace:$Replace -Confirm:$false
    }
}
