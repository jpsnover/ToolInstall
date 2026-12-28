function Get-TIConfig {
    <#
    .SYNOPSIS
        Shows ToolInstall's settings.
    .DESCRIPTION
        Returns the settings that are in effect: the defaults, then your own changes, then any limits from
        machine policy. PolicyApplied says whether there is a policy. The help for Set-TIConfig explains
        each setting.
    .PARAMETER Raw
        Returns your own settings and the defaults, without the limits of machine policy.
    .PARAMETER IncludePolicy
        Returns the settings in effect with more detail: the Setup and SetupHints settings, the policy
        itself, and the commands and sources that it limits. Ignored with -Raw.
    .EXAMPLE
        Get-TIConfig

        Shows the settings in effect.
    .EXAMPLE
        (Get-TIConfig).NeverFault

        Lists the commands that ToolInstall never offers to install.
    .EXAMPLE
        Get-TIConfig -IncludePolicy | Select-Object PolicyApplied, Policy, PolicyDenyCommands

        Shows what machine policy sets.
    .OUTPUTS
        ToolInstall.Config, or ToolInstall.UserConfig with -Raw.
    .LINK
        Set-TIConfig
    #>
    [CmdletBinding()]
    param(
        [switch]$Raw,
        [switch]$IncludePolicy
    )

    if ($Raw) {
        $rawCfg = Get-TIUserConfigRaw
        $obj = [pscustomobject]$rawCfg
        $obj.PSObject.TypeNames.Insert(0, 'ToolInstall.UserConfig')
        return $obj
    }

    $effective = Get-TIEffectiveConfig -Refresh
    if ($IncludePolicy) {
        return $effective
    }

    return [pscustomobject]@{
        PSTypeName              = 'ToolInstall.Config'
        Scope                   = $effective.Scope
        AutoConsent             = $effective.AutoConsent
        AutoConsentDelaySeconds = $effective.AutoConsentDelaySeconds
        AutoConsentTrust        = $effective.AutoConsentTrust
        FaultOrigin             = $effective.FaultOrigin
        Mechanisms              = $effective.Mechanisms
        Resolvers               = $effective.Resolvers
        LlmArguments            = $effective.LlmArguments
        Unattended              = $effective.Unattended
        UnattendedAllowList     = $effective.UnattendedAllowList
        MaxDepth                = $effective.MaxDepth
        NeverFault              = $effective.NeverFault
        IssueReports            = $effective.IssueReports
        CatalogUpdates          = $effective.CatalogUpdates
        UpdateNotices           = $effective.UpdateNotices
        HeldTools               = $effective.HeldTools
        LlmConfig               = $effective.LlmConfig
        PolicyApplied           = $effective.PolicyApplied
    }
}
