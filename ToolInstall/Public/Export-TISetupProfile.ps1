function Export-TISetupProfile {
    <#
    .SYNOPSIS
        Writes the setup profile to a file, to carry to another machine. It holds no secrets.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory, Position = 0)][string]$Path)
    $data = Get-TISetupProfileData
    $doc = [ordered]@{ schema = 1; kind = 'ToolInstallSetupProfile'; answers = $data }
    if ($PSCmdlet.ShouldProcess($Path, 'Export setup profile')) {
        Write-TIUtf8File -Path $Path -Text ($doc | ConvertTo-Json -Depth 5)
    }
}
