function Set-TIConfig {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope,
        [ValidateSet('Off', 'CurrentUser', 'AllUsers')][string]$AutoConsent,
        [int]$AutoConsentDelaySeconds,
        [ValidateSet('Catalog', 'Index', 'Any')][string]$AutoConsentTrust,
        [ValidateSet('Runspace', 'Any')][string]$FaultOrigin,
        [string[]]$Mechanisms,
        [string[]]$Resolvers,
        [bool]$LlmArguments,
        [bool]$Unattended,
        [string[]]$UnattendedAllowList,
        [int]$MaxDepth,
        [string[]]$NeverFault,
        [string[]]$AddNeverFault,
        [string[]]$RemoveNeverFault,
        [hashtable]$LlmConfig,
        [ValidateSet('Prompt', 'Skip')][string]$Setup,
        [bool]$SetupHints,
        [ValidateSet('Prompt', 'Off')][string]$IssueReports,
        [switch]$Reset
    )

    if ($PSBoundParameters.ContainsKey('AutoConsentDelaySeconds') -and $AutoConsentDelaySeconds -le 0) {
        throw [System.ArgumentOutOfRangeException]::new('AutoConsentDelaySeconds', 'AutoConsentDelaySeconds must be greater than 0. Zero is rejected.')
    }
    if ($PSBoundParameters.ContainsKey('MaxDepth') -and $MaxDepth -lt 1) {
        throw [System.ArgumentOutOfRangeException]::new('MaxDepth', 'MaxDepth must be at least 1.')
    }

    $cfg = if ($Reset) { Get-TIDefaultConfig } else { Get-TIUserConfigRaw }

    if ($PSBoundParameters.ContainsKey('Scope'))                   { $cfg['Scope']                   = $Scope }
    if ($PSBoundParameters.ContainsKey('AutoConsent'))             { $cfg['AutoConsent']             = $AutoConsent }
    if ($PSBoundParameters.ContainsKey('AutoConsentDelaySeconds')) { $cfg['AutoConsentDelaySeconds'] = $AutoConsentDelaySeconds }
    if ($PSBoundParameters.ContainsKey('AutoConsentTrust'))        { $cfg['AutoConsentTrust']        = $AutoConsentTrust }
    if ($PSBoundParameters.ContainsKey('FaultOrigin'))             { $cfg['FaultOrigin']             = $FaultOrigin }
    if ($PSBoundParameters.ContainsKey('Mechanisms'))              { $cfg['Mechanisms']              = @($Mechanisms) }
    if ($PSBoundParameters.ContainsKey('Resolvers'))               { $cfg['Resolvers']               = @($Resolvers) }
    if ($PSBoundParameters.ContainsKey('LlmArguments'))            { $cfg['LlmArguments']            = $LlmArguments }
    if ($PSBoundParameters.ContainsKey('Unattended'))              { $cfg['Unattended']              = $Unattended }
    if ($PSBoundParameters.ContainsKey('UnattendedAllowList'))     { $cfg['UnattendedAllowList']     = @($UnattendedAllowList) }
    if ($PSBoundParameters.ContainsKey('MaxDepth'))                { $cfg['MaxDepth']                = $MaxDepth }
    if ($PSBoundParameters.ContainsKey('NeverFault'))              { $cfg['NeverFault']              = @($NeverFault) }
    if ($PSBoundParameters.ContainsKey('Setup'))                   { $cfg['Setup']                   = $Setup }
    if ($PSBoundParameters.ContainsKey('SetupHints'))              { $cfg['SetupHints']              = $SetupHints }
    if ($PSBoundParameters.ContainsKey('IssueReports'))            { $cfg['IssueReports']            = $IssueReports }
    if ($PSBoundParameters.ContainsKey('LlmConfig'))               { $cfg['LlmConfig']               = $LlmConfig }

    if ($PSBoundParameters.ContainsKey('AddNeverFault')) {
        $list = [System.Collections.Generic.List[string]]::new()
        foreach ($n in @($cfg['NeverFault'])) { if (-not $list.Contains($n)) { $list.Add($n) } }
        foreach ($a in @($AddNeverFault)) {
            $norm = Normalize-TICommandName -Name $a
            if (-not [string]::IsNullOrWhiteSpace($norm) -and -not ($list | Where-Object { $_.Equals($norm, [System.StringComparison]::OrdinalIgnoreCase) })) {
                $list.Add($norm)
            }
        }
        $cfg['NeverFault'] = $list.ToArray()
    }

    if ($PSBoundParameters.ContainsKey('RemoveNeverFault')) {
        $rem = @($RemoveNeverFault | ForEach-Object { Normalize-TICommandName -Name $_ })
        $cfg['NeverFault'] = @($cfg['NeverFault'] | Where-Object { $_ -notin $rem })
    }

    # Check if enterprise policy restricts AutoConsent and warn the user
    $policy = Get-TIEnterprisePolicy
    if ($null -ne $policy -and $PSBoundParameters.ContainsKey('AutoConsent')) {
        if ($policy.ContainsKey('ForbidAutoConsent') -and [bool]$policy['ForbidAutoConsent'] -and $AutoConsent -ne 'Off') {
            Write-Warning 'ToolInstall: Enterprise policy forbids AutoConsent. Effective AutoConsent remains Off.'
        } elseif ($policy.ContainsKey('MaxAutoConsentScope') -and $policy['MaxAutoConsentScope'] -eq 'CurrentUser' -and $AutoConsent -eq 'AllUsers') {
            Write-Warning 'ToolInstall: Enterprise policy caps AutoConsent at CurrentUser.'
        }
    }

    if ($PSCmdlet.ShouldProcess((Get-TIConfigPath), 'Save ToolInstall user configuration')) {
        Save-TIUserConfig -UserConfig $cfg
    }

    return (Get-TIConfig)
}
