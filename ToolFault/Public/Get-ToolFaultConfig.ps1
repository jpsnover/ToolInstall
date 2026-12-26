function Get-ToolFaultConfig {
    [CmdletBinding()]
    param(
        [switch]$Raw,
        [switch]$IncludePolicy
    )

    if ($Raw) {
        $rawCfg = Get-ToolFaultUserConfigRaw
        $obj = [pscustomobject]$rawCfg
        $obj.PSObject.TypeNames.Insert(0, 'ToolFault.UserConfig')
        return $obj
    }

    $effective = Get-ToolFaultEffectiveConfig -Refresh
    if ($IncludePolicy) {
        return $effective
    }

    return [pscustomobject]@{
        PSTypeName              = 'ToolFault.Config'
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
