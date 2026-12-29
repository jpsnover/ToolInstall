# User configuration and machine-level enterprise policy management.

function Get-TIDataDir {
    if (-not [string]::IsNullOrWhiteSpace($env:TOOLINSTALL_DATA_DIR)) {
        return $env:TOOLINSTALL_DATA_DIR
    }
    if ($IsWindows) {
        $base = $env:LOCALAPPDATA
        if ([string]::IsNullOrWhiteSpace($base)) {
            $base = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
        }
        return Join-Path $base 'ToolInstall'
    } else {
        $xdg = $env:XDG_CONFIG_HOME
        if ([string]::IsNullOrWhiteSpace($xdg)) {
            $xdg = Join-Path $HOME '.config'
        }
        return Join-Path $xdg 'toolinstall'
    }
}

function Get-TIConfigPath {
    return Join-Path (Get-TIDataDir) 'config.json'
}

function Get-TIPolicyPath {
    if (-not [string]::IsNullOrWhiteSpace($env:TOOLINSTALL_POLICY_PATH)) {
        return $env:TOOLINSTALL_POLICY_PATH
    }
    if ($IsWindows) {
        $base = $env:ProgramData
        if ([string]::IsNullOrWhiteSpace($base)) { $base = 'C:\ProgramData' }
        return Join-Path (Join-Path $base 'ToolInstall') 'policy.json'
    } else {
        return '/etc/toolinstall/policy.json'
    }
}

function Get-TIDefaultConfig {
    $plat = Get-TIPlatformInfo
    $defaultMechanisms = switch ($plat.OS) {
        'windows' { @('winget', 'scoop', 'npm', 'uv', 'dotnet-tool', 'cargo') }
        'macos'   { @('brew', 'npm', 'uv', 'dotnet-tool', 'cargo') }
        default   { @('apt', 'dnf', 'pacman', 'brew', 'npm', 'uv', 'dotnet-tool', 'cargo') }
    }

    return [ordered]@{
        Scope                   = 'CurrentUser'
        AutoConsent             = 'Off'
        AutoConsentDelaySeconds = 10
        AutoConsentTrust        = 'Catalog'
        FaultOrigin             = 'Script'
        Mechanisms              = $defaultMechanisms
        Resolvers               = @('Shipped', 'Learned', 'Index', 'Llm')
        LlmArguments            = $false
        Unattended              = $false
        UnattendedAllowList     = @()
        MaxDepth                = 5
        NeverFault              = @()
        Setup                   = 'Prompt'
        SetupHints              = $true
        IssueReports            = 'Prompt'
        CatalogUpdates          = 'Prompt'
        UpdateNotices           = 'Weekly'
        HeldTools               = @()
        LlmConfig               = @{
            Provider     = $null
            Endpoint     = $null
            Model        = $null
            ApiKeyEnvVar = $null
        }
    }
}

function Get-TIUserConfigRaw {
    $defaults = Get-TIDefaultConfig
    $path = Get-TIConfigPath
    if (Test-Path -LiteralPath $path) {
        try {
            $loaded = ConvertFrom-TIJsonHashtable -Json (Get-Content -LiteralPath $path -Raw -Encoding utf8 -ErrorAction Stop)
            foreach ($k in $loaded.Keys) {
                if ($defaults.Contains($k)) {
                    $defaults[$k] = $loaded[$k]
                }
            }
            # Up to 0.3.9 every setting was saved, also those that nobody had changed. So Runspace in such a file is
            # most likely only the default of that time, and would keep missing commands in scripts from being offered.
            if (-not $loaded.ContainsKey('SettingsVersion') -and $loaded['FaultOrigin'] -eq 'Runspace') {
                $defaults['FaultOrigin'] = 'Script'
                Write-TIFallback "'$path' was saved by an older version, with its default FaultOrigin 'Runspace'" "the new default 'Script'; Set-TIConfig -FaultOrigin Runspace goes back"
            }
        } catch {
            Write-TIFallback "Failed reading user config at '$path'" 'the default settings' $_ -ShowOnce
        }
    }
    return $defaults
}

function Get-TIEnterprisePolicy {
    $path = Get-TIPolicyPath
    if (-not (Test-Path -LiteralPath $path)) {
        return $null
    }
    try {
        $pol = ConvertFrom-TIJsonHashtable -Json (Get-Content -LiteralPath $path -Raw -Encoding utf8 -ErrorAction Stop)
        return $pol
    } catch {
        Write-TIFallback "Failed reading enterprise policy at '$path'" 'no machine policy' $_ -ShowOnce
        return $null
    }
}

function Get-TIEffectiveConfig {
    param([switch]$Refresh)

    if (-not $Refresh -and $null -ne $script:CachedEffectiveConfig) {
        return $script:CachedEffectiveConfig
    }

    $cfg = Get-TIUserConfigRaw
    $policy = Get-TIEnterprisePolicy
    $policyApplied = $false
    $allowedSources = $null
    $denyCommands = @()
    $issuesForbidden = $false
    $catalogUpdatesForbidden = $false

    if ($null -ne $policy) {
        $policyApplied = $true

        if ($policy.ContainsKey('AllowedMechanisms') -and $null -ne $policy['AllowedMechanisms']) {
            $allowed = @($policy['AllowedMechanisms'])
            $cfg['Mechanisms'] = @($cfg['Mechanisms'] | Where-Object { $_ -in $allowed })
        }

        if ($policy.ContainsKey('AllowedSources') -and $null -ne $policy['AllowedSources']) {
            $allowedSources = @($policy['AllowedSources'])
        }

        if ($policy.ContainsKey('DenyCommands') -and $null -ne $policy['DenyCommands']) {
            $denyCommands = @($policy['DenyCommands'])
        }

        if ($policy.ContainsKey('CatalogOnly') -and [bool]$policy['CatalogOnly']) {
            $cfg['Resolvers'] = @($cfg['Resolvers'] | Where-Object { $_ -in @('Shipped', 'Learned') })
        }

        if ($policy.ContainsKey('ForbidAutoConsent') -and [bool]$policy['ForbidAutoConsent']) {
            $cfg['AutoConsent'] = 'Off'
        } elseif ($policy.ContainsKey('MaxAutoConsentScope') -and $policy['MaxAutoConsentScope'] -eq 'CurrentUser') {
            if ($cfg['AutoConsent'] -eq 'AllUsers') {
                $cfg['AutoConsent'] = 'CurrentUser'
            }
        }

        if ($policy.ContainsKey('ForbidIssueReports') -and [bool]$policy['ForbidIssueReports']) {
            $issuesForbidden = $true
            $cfg['IssueReports'] = 'Off'
        }

        if ($policy.ContainsKey('ForbidCatalogUpdates') -and [bool]$policy['ForbidCatalogUpdates']) {
            $catalogUpdatesForbidden = $true
            $cfg['CatalogUpdates'] = 'Off'
        }

        if ($policy.ContainsKey('ForbidUpdateNotices') -and [bool]$policy['ForbidUpdateNotices']) {
            $cfg['UpdateNotices'] = 'Off'
        }

        if ($policy.ContainsKey('ForbidLlmArguments') -and [bool]$policy['ForbidLlmArguments']) {
            $cfg['LlmArguments'] = $false
        }

        if ($policy.ContainsKey('Unattended')) {
            $cfg['Unattended'] = [bool]$policy['Unattended']
        }

        if ($policy.ContainsKey('UnattendedAllowList') -and $null -ne $policy['UnattendedAllowList']) {
            $cfg['UnattendedAllowList'] = @($policy['UnattendedAllowList'])
        }

        if ($policy.ContainsKey('FaultOrigin') -and -not [string]::IsNullOrWhiteSpace($policy['FaultOrigin'])) {
            $cfg['FaultOrigin'] = [string]$policy['FaultOrigin']
        }
    }

    # Normalize arrays & HashSets for fast in-memory handler checks (no I/O in handler!)
    $neverSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in @($cfg['NeverFault'])) {
        if (-not [string]::IsNullOrWhiteSpace($n)) { $null = $neverSet.Add($n.Trim()) }
    }
    foreach ($d in @($denyCommands)) {
        if (-not [string]::IsNullOrWhiteSpace($d)) { $null = $neverSet.Add($d.Trim()) }
    }

    $obj = [pscustomobject]@{
        PSTypeName              = 'ToolInstall.Config'
        Scope                   = [string]$cfg['Scope']
        AutoConsent             = [string]$cfg['AutoConsent']
        AutoConsentDelaySeconds = [int]$cfg['AutoConsentDelaySeconds']
        AutoConsentTrust        = [string]$cfg['AutoConsentTrust']
        FaultOrigin             = [string]$cfg['FaultOrigin']
        Mechanisms              = @($cfg['Mechanisms'])
        Resolvers               = @($cfg['Resolvers'])
        LlmArguments            = [bool]$cfg['LlmArguments']
        Unattended              = [bool]$cfg['Unattended']
        UnattendedAllowList     = @($cfg['UnattendedAllowList'])
        MaxDepth                = [int]$cfg['MaxDepth']
        NeverFault              = @($cfg['NeverFault'])
        SetupHints              = [bool]$cfg['SetupHints']
        IssueReports            = if ([string]$cfg['IssueReports'] -eq 'Off') { 'Off' } else { 'Prompt' }
        IssueReportsForbidden   = $issuesForbidden
        CatalogUpdates          = if ([string]$cfg['CatalogUpdates'] -eq 'Off') { 'Off' } else { 'Prompt' }
        CatalogUpdatesForbidden = $catalogUpdatesForbidden
        UpdateNotices           = if ([string]$cfg['UpdateNotices'] -eq 'Off') { 'Off' } else { 'Weekly' }
        HeldTools               = @($cfg['HeldTools'] | Where-Object { $_ })
        Setup                   = if ([string]$cfg['Setup'] -in @('Prompt', 'Skip')) { [string]$cfg['Setup'] } else { 'Prompt' }
        LlmConfig               = $cfg['LlmConfig']
        PolicyApplied           = $policyApplied
        PolicyAllowedSources    = $allowedSources
        PolicyDenyCommands      = @($denyCommands)
        Policy                  = $policy
    }

    $script:CachedEffectiveConfig = $obj
    $script:CachedNeverFaultSet = $neverSet
    return $obj
}

function Save-TIUserConfig {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$UserConfig)

    $dataDir = Get-TIDataDir
    if (-not (Test-Path -LiteralPath $dataDir)) {
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    }
    $path = Get-TIConfigPath
    $tmp = "$path.tmp.$([Guid]::NewGuid().ToString('N'))"
    $data = [ordered]@{ SettingsVersion = 2 }
    foreach ($k in $UserConfig.Keys) { $data[$k] = $UserConfig[$k] }
    $json = $data | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $path -Force

    $null = Get-TIEffectiveConfig -Refresh
}
