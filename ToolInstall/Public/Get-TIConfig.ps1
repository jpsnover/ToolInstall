function Get-TIConfig {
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
        LlmConfig               = $effective.LlmConfig
        PolicyApplied           = $effective.PolicyApplied
    }
}
