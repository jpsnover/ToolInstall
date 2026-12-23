function Export-ToolFaultSetupProfile {
    <#
    .SYNOPSIS
        Writes the setup profile to a file, to carry to another machine. It holds no secrets.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory, Position = 0)][string]$Path)
    $data = Get-ToolFaultSetupProfileData
    $doc = [ordered]@{ schema = 1; kind = 'ToolFaultSetupProfile'; answers = $data }
    if ($PSCmdlet.ShouldProcess($Path, 'Export setup profile')) {
        $doc | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Path -Encoding utf8
    }
}
