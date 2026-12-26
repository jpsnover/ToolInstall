# User configuration and machine-level enterprise policy management.

function Get-ToolFaultDataDir {
    if (-not [string]::IsNullOrWhiteSpace($env:TOOLFAULT_DATA_DIR)) {
        return $env:TOOLFAULT_DATA_DIR
    }
    if ($IsWindows) {
        $base = $env:LOCALAPPDATA
        if ([string]::IsNullOrWhiteSpace($base)) {
            $base = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
        }
        return Join-Path $base 'ToolFault'
    } else {
        $xdg = $env:XDG_CONFIG_HOME
        if ([string]::IsNullOrWhiteSpace($xdg)) {
            $xdg = Join-Path $HOME '.config'
        }
        return Join-Path $xdg 'toolfault'
    }
}

function Get-ToolFaultConfigPath {
    return Join-Path (Get-ToolFaultDataDir) 'config.json'
}

function Get-ToolFaultPolicyPath {
    if (-not [string]::IsNullOrWhiteSpace($env:TOOLFAULT_POLICY_PATH)) {
        return $env:TOOLFAULT_POLICY_PATH
    }
    if ($IsWindows) {
        $base = $env:ProgramData
        if ([string]::IsNullOrWhiteSpace($base)) { $base = 'C:\ProgramData' }
        return Join-Path (Join-Path $base 'ToolFault') 'policy.json'
    } else {
        return '/etc/toolfault/policy.json'
    }
}

function Get-ToolFaultDefaultConfig {
    $plat = Get-ToolFaultPlatformInfo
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
        FaultOrigin             = 'Runspace'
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
        LlmConfig               = @{
            Provider     = $null
            Endpoint     = $null
            Model        = $null
            ApiKeyEnvVar = $null
        }
    }
}

function Get-ToolFaultUserConfigRaw {
    $defaults = Get-ToolFaultDefaultConfig
    $path = Get-ToolFaultConfigPath
    if (Test-Path -LiteralPath $path) {
        try {
            $loaded = ConvertFrom-ToolFaultJsonHashtable -Json (Get-Content -LiteralPath $path -Raw -Encoding utf8 -ErrorAction Stop)
            foreach ($k in $loaded.Keys) {
                if ($defaults.Contains($k)) {
                    $defaults[$k] = $loaded[$k]
                }
            }
        } catch {
            Add-ToolFaultTrace "Failed reading user config at '$path': $($_.Exception.Message)"
        }
    }
    return $defaults
}

function Get-ToolFaultEnterprisePolicy {
    $path = Get-ToolFaultPolicyPath
    if (-not (Test-Path -LiteralPath $path)) {
        return $null
    }
    try {
        $pol = ConvertFrom-ToolFaultJsonHashtable -Json (Get-Content -LiteralPath $path -Raw -Encoding utf8 -ErrorAction Stop)
        return $pol
    } catch {
        Add-ToolFaultTrace "Failed reading enterprise policy at '$path': $($_.Exception.Message)"
        return $null
    }
}

function Get-ToolFaultEffectiveConfig {
    param([switch]$Refresh)

    if (-not $Refresh -and $null -ne $script:CachedEffectiveConfig) {
        return $script:CachedEffectiveConfig
    }

    $cfg = Get-ToolFaultUserConfigRaw
    $policy = Get-ToolFaultEnterprisePolicy
    $policyApplied = $false
    $allowedSources = $null
    $denyCommands = @()
    $issuesForbidden = $false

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
        PSTypeName              = 'ToolFault.Config'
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

function Save-ToolFaultUserConfig {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$UserConfig)

    $dataDir = Get-ToolFaultDataDir
    if (-not (Test-Path -LiteralPath $dataDir)) {
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    }
    $path = Get-ToolFaultConfigPath
    $tmp = "$path.tmp.$([Guid]::NewGuid().ToString('N'))"
    $json = $UserConfig | ConvertTo-Json -Depth 10
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $path -Force

    $null = Get-ToolFaultEffectiveConfig -Refresh
}
