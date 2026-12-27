function Get-TISetupProfile {
    <#
    .SYNOPSIS
        Returns the remembered non-secret setup answers (for example identity.name), as a hashtable.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    return (Get-TISetupProfileData)
}
