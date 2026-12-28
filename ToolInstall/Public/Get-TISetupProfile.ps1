function Get-TISetupProfile {
    <#
    .SYNOPSIS
        Shows the setup answers that ToolInstall remembers, such as your name and email for git.
    .DESCRIPTION
        ToolInstall offers these answers when a tool needs them, so you do not type them again. They never
        include passwords or tokens.
    .EXAMPLE
        Get-TISetupProfile

        Shows all the answers.
    .EXAMPLE
        (Get-TISetupProfile)['identity.email']

        Shows one answer.
    .OUTPUTS
        System.Collections.Hashtable
    .LINK
        Set-TISetupProfile
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    return (Get-TISetupProfileData)
}
