# Four-tier resolver chain: Shipped, Learned, Index, LLM (with index confirmation), plus custom resolvers.

function Initialize-ToolFaultResolvers {
    if ($null -eq $script:CustomResolvers) {
        $script:CustomResolvers = [ordered]@{}
    }
}

function Test-ToolFaultSafePackageId {
    param(
        [Parameter(Mandatory)][string]$Mechanism,
        [Parameter(Mandatory)][string]$Package
    )

    if ([string]::IsNullOrWhiteSpace($Package)) { return $false }
    if ($Mechanism -eq 'url') { return $false }
    if ($Package -match '(?i)https?://|ftp://|[;\|\&\`\$<>\"\''\r\n\s]') {
        return $false
    }
    return ($Package -match '^[@A-Za-z0-9][A-Za-z0-9._/@+\-]{0,127}$')
}

function Invoke-ToolFaultShippedResolver {
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo)
    )

    Initialize-ToolFaultCatalogIndex -OS $Platform.OS
    $key = $CommandName.ToLowerInvariant()
    $results = [System.Collections.Generic.List[psobject]]::new()

    foreach ($t in @($script:ShippedTools)) {
        $matched = $false
        foreach ($c in @($t.commands)) {
            if ($c.Equals($key, [System.StringComparison]::OrdinalIgnoreCase)) {
                $matched = $true
                break
            }
        }
        if ($matched) {
            $merged = if ($script:ToolIdIndex.ContainsKey($t.id)) { $script:ToolIdIndex[$t.id] } else { $t }
            $results.Add([pscustomobject]@{
                Tool           = $merged
                ResolverSource = 'Shipped'
                Trust          = 'Catalog'
                Publisher      = $null
                Reason         = $null
            })
        }
    }

    return $results.ToArray()
}

function Get-ToolFaultSearchOrigin {
    # 'Index' or 'Llm' for a learned tool that a search found and nobody has reviewed; otherwise $null.
    param([Parameter(Mandatory)][psobject]$Tool)
    if ($Tool.category -ne 'discovered') { return $null }
    $from = @($Tool.recipes | ForEach-Object { if ($_.provenance) { [string]$_.provenance.source } })
    if ($from -contains 'llm') { return 'Llm' }
    if ($from -contains 'index') { return 'Index' }
    return $null
}

function Invoke-ToolFaultLearnedResolver {
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo)
    )

    Initialize-ToolFaultCatalogIndex -OS $Platform.OS
    $key = $CommandName.ToLowerInvariant()
    $results = [System.Collections.Generic.List[psobject]]::new()

    foreach ($t in @($script:LearnedTools)) {
        $matched = $false
        foreach ($c in @($t.commands)) {
            if ($c.Equals($key, [System.StringComparison]::OrdinalIgnoreCase)) {
                $matched = $true
                break
            }
        }
        if ($matched) {
            $merged = if ($script:ToolIdIndex.ContainsKey($t.id)) { $script:ToolIdIndex[$t.id] } else { $t }
            # Any package may claim any command name, so being saved after an attempt does not make a search
            # result as trusted as the catalog. Having worked here does.
            $origin = Get-ToolFaultSearchOrigin -Tool $merged
            $worked = @($merged.observations | Where-Object { $_ -and $_.result -eq 'ok' }).Count -gt 0
            if ($origin -and -not $worked) {
                # Searches used to record this machine's architecture without checking. Let winget choose.
                foreach ($r in @($merged.recipes | Where-Object { $_.mechanism -eq 'winget' })) { $r.arch = @('any') }
            }
            $results.Add([pscustomobject]@{
                Tool           = $merged
                ResolverSource = 'Learned'
                Trust          = if ($origin -and -not $worked) { $origin } else { 'Catalog' }
                Publisher      = $null
                Reason         = $null
            })
        }
    }

    return $results.ToArray()
}

function Invoke-ToolFaultCaptureCommand {
    param(
        [Parameter(Mandatory)][string]$Command,
        [string[]]$Arguments = @()
    )

    $prevBypass = $script:BypassHandler
    $script:BypassHandler = $true
    try {
        $app = Get-Command -Name $Command -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $app) {
            return [pscustomobject]@{ Found = $false; ExitCode = -1; Output = '' }
        }
        $ErrorActionPreference = 'Continue'   # with Stop, Windows PowerShell throws on redirected stderr
        # stderr lines arrive as error records; keep their text, not PowerShell's error formatting.
        $out = & $app.Source @Arguments 2>&1 | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { $_ } }
        $code = $LASTEXITCODE
        return [pscustomobject]@{
            Found    = $true
            ExitCode = $code
            Output   = ($out | Out-String)
        }
    } catch {
        return [pscustomobject]@{ Found = $false; ExitCode = -1; Output = $_.Exception.Message }
    } finally {
        $script:BypassHandler = $prevBypass
    }
}

function Parse-ToolFaultWingetSearchOutput {
    param([string]$Output)

    $items = [System.Collections.Generic.List[psobject]]::new()
    if ([string]::IsNullOrWhiteSpace($Output)) { return @() }

    $lines = $Output -split "`r?`n"
    $headerIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*-{5,}\s*$') {
            $headerIdx = $i - 1
            break
        }
    }
    if ($headerIdx -lt 0) { return @() }

    $header = $lines[$headerIdx]
    $idStart = $header.IndexOf('Id')
    if ($idStart -lt 0) { return @() }

    for ($j = $headerIdx + 2; $j -lt $lines.Count; $j++) {
        $line = $lines[$j]
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.Length -le $idStart) { continue }

        $name = $line.Substring(0, $idStart).Trim()
        $rest = $line.Substring($idStart).Trim()
        $tokens = $rest -split '\s+'
        if ($tokens.Count -ge 1) {
            $pkgId = $tokens[0]
            $ver = if ($tokens.Count -ge 2) { $tokens[1] } else { $null }
            $src = if ($tokens.Count -ge 3) { $tokens[$tokens.Count - 1] } else { 'winget' }
            if ($pkgId -match '^[A-Za-z0-9][A-Za-z0-9._\-]+$') {
                $items.Add([pscustomobject]@{
                    Name    = $name
                    Package = $pkgId
                    Version = $ver
                    Source  = if ($src -in @('winget', 'msstore')) { $src } else { 'winget' }
                })
            }
        }
    }

    return $items.ToArray()
}

function Confirm-ToolFaultPackageInIndex {
    param(
        [Parameter(Mandatory)][string]$Mechanism,
        [Parameter(Mandatory)][string]$Package,
        [Parameter(Mandatory)][string]$CommandName
    )

    if (-not (Test-ToolFaultSafePackageId -Mechanism $Mechanism -Package $Package)) {
        return [pscustomobject]@{ Confirmed = $false; Reason = 'Invalid package identifier or forbidden mechanism.' }
    }

    switch ($Mechanism) {
        'winget' {
            $res = Invoke-ToolFaultCaptureCommand -Command 'winget' -Arguments @('show', '--id', $Package, '--exact', '--accept-source-agreements')
            if ($res.Found -and $res.ExitCode -eq 0 -and $res.Output -match 'Found\s+') {
                $publisher = $null; $name = $Package; $ver = $null; $claimsCmd = $false
                if ($res.Output -match '(?m)^Publisher:\s*(.+)$') { $publisher = $Matches[1].Trim() }
                if ($res.Output -match '(?m)^Found\s+(.+?)\s+\[') { $name = $Matches[1].Trim() }
                if ($res.Output -match '(?m)^Version:\s*(.+)$')   { $ver = $Matches[1].Trim() }
                if ($res.Output -match "(?i)\b$([regex]::Escape($CommandName))\b") { $claimsCmd = $true }
                return [pscustomobject]@{ Confirmed = $true; Name = $name; Publisher = $publisher; Version = $ver; Source = 'winget'; ClaimsCommand = $claimsCmd }
            }
            return [pscustomobject]@{ Confirmed = $false; Reason = "Package '$Package' not found in winget." }
        }
        'npm' {
            $res = Invoke-ToolFaultCaptureCommand -Command 'npm' -Arguments @('view', $Package, 'name', 'version', 'bin', 'author', '--json')
            if ($res.Found -and $res.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($res.Output)) {
                try {
                    $meta = $res.Output | ConvertFrom-Json -ErrorAction Stop
                    $claimsCmd = $false
                    if ($null -ne $meta.bin) {
                        if ($meta.bin -is [string]) { $claimsCmd = ($meta.name -eq $CommandName) }
                        else {
                            foreach ($p in $meta.bin.PSObject.Properties) {
                                if ($p.Name -eq $CommandName) { $claimsCmd = $true; break }
                            }
                        }
                    }
                    $pub = if ($meta.author -is [string]) { $meta.author } elseif ($meta.author.name) { $meta.author.name } else { 'npmjs' }
                    return [pscustomobject]@{ Confirmed = $true; Name = $meta.name; Publisher = $pub; Version = $meta.version; Source = 'npmjs'; ClaimsCommand = $claimsCmd }
                } catch { }
            }
            return [pscustomobject]@{ Confirmed = $false; Reason = "Package '$Package' not found in npm registry." }
        }
        'uv' {
            try {
                Enable-ToolFaultTls12
                $uri = "https://pypi.org/pypi/$([Uri]::EscapeDataString($Package))/json"
                $meta = Invoke-RestMethod -Uri $uri -TimeoutSec 10 -UseBasicParsing -ErrorAction Stop
                if ($null -ne $meta -and $null -ne $meta.info) {
                    $pub = if ($meta.info.author) { $meta.info.author } elseif ($meta.info.maintainer) { $meta.info.maintainer } else { 'PyPI' }
                    return [pscustomobject]@{ Confirmed = $true; Name = $meta.info.name; Publisher = $pub; Version = $meta.info.version; Source = 'pypi'; ClaimsCommand = $true }
                }
            } catch { }
            return [pscustomobject]@{ Confirmed = $false; Reason = "Package '$Package' not found on PyPI." }
        }
        'scoop' {
            $res = Invoke-ToolFaultCaptureCommand -Command 'scoop' -Arguments @('info', $Package)
            if ($res.Found -and $res.ExitCode -eq 0 -and $res.Output -match '(?m)^Name\s*:') {
                return [pscustomobject]@{ Confirmed = $true; Name = $Package; Publisher = 'scoop'; Version = $null; Source = 'scoop'; ClaimsCommand = $true }
            }
            return [pscustomobject]@{ Confirmed = $false; Reason = "Package '$Package' not found in Scoop." }
        }
        'brew' {
            $res = Invoke-ToolFaultCaptureCommand -Command 'brew' -Arguments @('info', '--json=v2', $Package)
            if ($res.Found -and $res.ExitCode -eq 0) {
                return [pscustomobject]@{ Confirmed = $true; Name = $Package; Publisher = 'Homebrew'; Version = $null; Source = 'homebrew'; ClaimsCommand = $true }
            }
            return [pscustomobject]@{ Confirmed = $false; Reason = "Formula '$Package' not found in Homebrew." }
        }
        'apt' {
            $res = Invoke-ToolFaultCaptureCommand -Command 'apt-cache' -Arguments @('show', $Package)
            if ($res.Found -and $res.ExitCode -eq 0 -and $res.Output -match '(?m)^Package:') {
                return [pscustomobject]@{ Confirmed = $true; Name = $Package; Publisher = 'apt'; Version = $null; Source = 'apt'; ClaimsCommand = $true }
            }
            return [pscustomobject]@{ Confirmed = $false; Reason = "Package '$Package' not found in apt." }
        }
        'dnf' {
            $res = Invoke-ToolFaultCaptureCommand -Command 'dnf' -Arguments @('info', $Package)
            if ($res.Found -and $res.ExitCode -eq 0) {
                return [pscustomobject]@{ Confirmed = $true; Name = $Package; Publisher = 'dnf'; Version = $null; Source = 'dnf'; ClaimsCommand = $true }
            }
            return [pscustomobject]@{ Confirmed = $false; Reason = "Package '$Package' not found in dnf." }
        }
        'pacman' {
            $res = Invoke-ToolFaultCaptureCommand -Command 'pacman' -Arguments @('-Si', $Package)
            if ($res.Found -and $res.ExitCode -eq 0) {
                return [pscustomobject]@{ Confirmed = $true; Name = $Package; Publisher = 'pacman'; Version = $null; Source = 'pacman'; ClaimsCommand = $true }
            }
            return [pscustomobject]@{ Confirmed = $false; Reason = "Package '$Package' not found in pacman." }
        }
        'dotnet-tool' {
            $res = Invoke-ToolFaultCaptureCommand -Command 'dotnet' -Arguments @('tool', 'search', $Package, '--take', '5')
            if ($res.Found -and $res.ExitCode -eq 0 -and $res.Output -match "(?im)^$([regex]::Escape($Package))\s+") {
                return [pscustomobject]@{ Confirmed = $true; Name = $Package; Publisher = 'NuGet'; Version = $null; Source = 'nuget'; ClaimsCommand = $true }
            }
            return [pscustomobject]@{ Confirmed = $false; Reason = "Tool '$Package' not found on NuGet." }
        }
        'cargo' {
            $res = Invoke-ToolFaultCaptureCommand -Command 'cargo' -Arguments @('search', $Package, '--limit', '5')
            if ($res.Found -and $res.ExitCode -eq 0 -and $res.Output -match "(?im)^$([regex]::Escape($Package))\s*=") {
                return [pscustomobject]@{ Confirmed = $true; Name = $Package; Publisher = 'crates.io'; Version = $null; Source = 'crates.io'; ClaimsCommand = $true }
            }
            return [pscustomobject]@{ Confirmed = $false; Reason = "Crate '$Package' not found on crates.io." }
        }
        default {
            return [pscustomobject]@{ Confirmed = $false; Reason = "Unsupported mechanism '$Mechanism'." }
        }
    }
}

function New-ToolFaultSyntheticCandidate {
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [Parameter(Mandatory)][string]$Mechanism,
        [Parameter(Mandatory)][string]$Package,
        [string]$DisplayName,
        [string]$Source,
        [string]$Publisher,
        [string]$ResolverSource = 'Index',
        [string]$Trust = 'Index',
        [string]$Reason = $null,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo)
    )

    $requires = switch ($Mechanism) {
        'winget'      { @('winget') }
        'npm'         { @('node') }
        'uv'          { @('uv') }
        'dotnet-tool' { @('dotnet') }
        'cargo'       { @('rust') }
        'brew'        { @('brew') }
        'apt'         { @('apt') }
        'dnf'         { @('dnf') }
        default       { @() }
    }

    $scopes = switch ($Mechanism) {
        'uv'          { @('CurrentUser') }
        'dotnet-tool' { @('CurrentUser') }
        'cargo'       { @('CurrentUser') }
        'npm'         { @('CurrentUser') }
        'apt'         { @('AllUsers') }
        'dnf'         { @('AllUsers') }
        'pacman'      { @('AllUsers') }
        default       { @() }
    }

    $arch = switch ($Mechanism) {
        'npm' { @('any') }
        'uv'  { @('any') }
        'winget' { @('any') }   # a search does not say; winget picks the best installer for this machine
        default { @($Platform.NativeArch) }
    }

    $safeId = ($Package.ToLowerInvariant() -replace '[^a-z0-9\-]+', '-').Trim('-')
    $tool = [pscustomobject]@{
        id             = $safeId
        name           = if ($DisplayName) { $DisplayName } else { $Package }
        category       = 'discovered'
        commands       = @($CommandName)
        commandsSource = if ($ResolverSource -eq 'Index') { 'manifest' } else { 'curated' }
        verify         = [pscustomobject]@{ type = 'exists'; command = $CommandName }
        recipes        = @(
            [pscustomobject]@{
                mechanism  = $Mechanism
                package    = $Package
                source     = if ($Source) { $Source } else { $Mechanism }
                requires   = $requires
                arch       = $arch
                scopes     = $scopes
                minOS      = $null
                path       = [pscustomobject]@{ hints = @(); persist = 'manager' }
                provenance = [pscustomobject]@{
                    source    = $ResolverSource.ToLowerInvariant()
                    publisher = $Publisher
                    checked   = [DateTime]::UtcNow.ToString('yyyy-MM-dd')
                }
            }
        )
        observations   = @()
    }

    return [pscustomobject]@{
        Tool           = $tool
        ResolverSource = $ResolverSource
        Trust          = $Trust
        Publisher      = $Publisher
        Reason         = $Reason
    }
}

function Invoke-ToolFaultIndexResolver {
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo),
        [psobject]$Config = (Get-ToolFaultEffectiveConfig)
    )

    $results = [System.Collections.Generic.List[psobject]]::new()
    $allowedMechs = @($Config.Mechanisms)

    if ($Platform.OS -eq 'windows') {
        if ('winget' -in $allowedMechs) {
            $res = Invoke-ToolFaultCaptureCommand -Command 'winget' -Arguments @('search', '--command', $CommandName, '--accept-source-agreements')
            if ($res.Found -and $res.ExitCode -eq 0) {
                $parsed = Parse-ToolFaultWingetSearchOutput -Output $res.Output
                foreach ($p in ($parsed | Select-Object -First 5)) {
                    $pub = $null
                    $confirm = Confirm-ToolFaultPackageInIndex -Mechanism 'winget' -Package $p.Package -CommandName $CommandName
                    if ($confirm.Confirmed) { $pub = $confirm.Publisher }
                    $results.Add((New-ToolFaultSyntheticCandidate -CommandName $CommandName -Mechanism 'winget' -Package $p.Package -DisplayName $p.Name -Source $p.Source -Publisher $pub -ResolverSource 'Index' -Trust 'Index' -Platform $Platform))
                }
            }
        }
        if ('scoop' -in $allowedMechs -and $results.Count -eq 0) {
            $res = Invoke-ToolFaultCaptureCommand -Command 'scoop' -Arguments @('search', $CommandName)
            if ($res.Found -and $res.ExitCode -eq 0) {
                foreach ($line in ($res.Output -split "`r?`n")) {
                    if ($line -match "^\s*$([regex]::Escape($CommandName))\s+\(") {
                        $results.Add((New-ToolFaultSyntheticCandidate -CommandName $CommandName -Mechanism 'scoop' -Package $CommandName -DisplayName $CommandName -Source 'scoop' -Publisher 'scoop' -ResolverSource 'Index' -Trust 'Index' -Platform $Platform))
                        break
                    }
                }
            }
        }
    } elseif ($Platform.OS -eq 'macos') {
        if ('brew' -in $allowedMechs) {
            $res = Invoke-ToolFaultCaptureCommand -Command 'brew' -Arguments @('which-formula', $CommandName)
            if ($res.Found -and $res.ExitCode -eq 0) {
                foreach ($line in ($res.Output -split "`r?`n")) {
                    $formula = $line.Trim()
                    if ($formula -match '^[a-z0-9][a-z0-9@\.\-_]+$') {
                        $results.Add((New-ToolFaultSyntheticCandidate -CommandName $CommandName -Mechanism 'brew' -Package $formula -DisplayName $formula -Source 'homebrew' -Publisher 'Homebrew' -ResolverSource 'Index' -Trust 'Index' -Platform $Platform))
                    }
                }
            }
        }
    } else {
        if ('apt' -in $allowedMechs) {
            $res = Invoke-ToolFaultCaptureCommand -Command 'apt-file' -Arguments @('search', "bin/$CommandName")
            if ($res.Found -and $res.ExitCode -eq 0) {
                $seen = [System.Collections.Generic.HashSet[string]]::new()
                foreach ($line in ($res.Output -split "`r?`n")) {
                    if ($line -match "^([a-z0-9][a-z0-9+\-\.]+):\s+.*bin/$([regex]::Escape($CommandName))$") {
                        $pkg = $Matches[1]
                        if ($seen.Add($pkg)) {
                            $results.Add((New-ToolFaultSyntheticCandidate -CommandName $CommandName -Mechanism 'apt' -Package $pkg -DisplayName $pkg -Source 'apt' -Publisher 'apt' -ResolverSource 'Index' -Trust 'Index' -Platform $Platform))
                        }
                    }
                }
            }
        }
        if ('dnf' -in $allowedMechs -and $results.Count -eq 0) {
            $res = Invoke-ToolFaultCaptureCommand -Command 'dnf' -Arguments @('provides', "*/bin/$CommandName")
            if ($res.Found -and $res.ExitCode -eq 0) {
                foreach ($line in ($res.Output -split "`r?`n")) {
                    if ($line -match '^([a-zA-Z0-9][a-zA-Z0-9._\-]+)-\d+:') {
                        $pkg = $Matches[1]
                        $results.Add((New-ToolFaultSyntheticCandidate -CommandName $CommandName -Mechanism 'dnf' -Package $pkg -DisplayName $pkg -Source 'dnf' -Publisher 'dnf' -ResolverSource 'Index' -Trust 'Index' -Platform $Platform))
                        break
                    }
                }
            }
        }
        if ('pacman' -in $allowedMechs -and $results.Count -eq 0) {
            $res = Invoke-ToolFaultCaptureCommand -Command 'pacman' -Arguments @('-F', $CommandName)
            if ($res.Found -and $res.ExitCode -eq 0) {
                foreach ($line in ($res.Output -split "`r?`n")) {
                    if ($line -match '^[a-z0-9]+/([a-z0-9._\-]+)\s+') {
                        $pkg = $Matches[1]
                        $results.Add((New-ToolFaultSyntheticCandidate -CommandName $CommandName -Mechanism 'pacman' -Package $pkg -DisplayName $pkg -Source 'pacman' -Publisher 'pacman' -ResolverSource 'Index' -Trust 'Index' -Platform $Platform))
                        break
                    }
                }
            }
        }
    }

    return $results.ToArray()
}

function ConvertFrom-ToolFaultLlmResponse {
    param([string]$RawText)

    if ([string]::IsNullOrWhiteSpace($RawText)) { return @() }
    $jsonText = $RawText.Trim()
    if ($jsonText -match '(?s)```(?:json)?\s*([\{\[].*[\}\]])\s*```') {
        $jsonText = $Matches[1]
    }

    try {
        $parsed = $jsonText | ConvertFrom-Json -ErrorAction Stop
    } catch {
        Add-ToolFaultTrace "LLM output was not valid JSON: $($_.Exception.Message)"
        return @()
    }

    # Accept {"candidates": [...]} or a bare array of candidates
    $candList = if ($parsed -is [array]) { @($parsed) } elseif ($null -ne $parsed -and $null -ne $parsed.candidates) { @($parsed.candidates) } else { @() }
    if ($candList.Count -eq 0) {
        return @()
    }

    $valid = [System.Collections.Generic.List[psobject]]::new()
    foreach ($c in $candList) {
        if ($null -eq $c.mechanism -or $null -eq $c.package) { continue }
        $mech = [string]$c.mechanism
        $pkg = [string]$c.package
        if ($mech -eq 'url' -or -not (Test-ToolFaultSafePackageId -Mechanism $mech -Package $pkg)) {
            Add-ToolFaultTrace "Rejected unsafe LLM candidate: mechanism='$mech', package='$pkg'"
            continue
        }
        $valid.Add([pscustomobject]@{
            mechanism = $mech
            package   = $pkg
            reason    = if ($c.reason) { [string]$c.reason } else { 'LLM candidate' }
        })
    }

    return $valid.ToArray()
}

function New-ToolFaultLlmAdapterScriptBlock {
    param(
        [Parameter(Mandatory)][ValidateSet('OpenAI', 'Anthropic', 'Ollama')][string]$Provider,
        [string]$Endpoint,
        [string]$Model,
        [string]$ApiKey,
        [string]$ApiKeyEnvVar
    )

    $defaultEndpoint = switch ($Provider) {
        'OpenAI'    { 'https://api.openai.com/v1/chat/completions' }
        'Anthropic' { 'https://api.anthropic.com/v1/messages' }
        'Ollama'    { 'http://localhost:11434/api/chat' }
    }
    $defaultModel = switch ($Provider) {
        'OpenAI'    { 'gpt-4o-mini' }
        'Anthropic' { 'claude-opus-5-5' }
        'Ollama'    { 'llama3.2' }
    }
    $defaultKeyEnv = switch ($Provider) {
        'OpenAI'    { 'OPENAI_API_KEY' }
        'Anthropic' { 'ANTHROPIC_API_KEY' }
        'Ollama'    { $null }
    }

    $cfg = @{
        Provider     = $Provider
        Endpoint     = if ($Endpoint) { $Endpoint } else { $defaultEndpoint }
        Model        = if ($Model) { $Model } else { $defaultModel }
        ApiKey       = $ApiKey
        ApiKeyEnvVar = if ($ApiKeyEnvVar) { $ApiKeyEnvVar } else { $defaultKeyEnv }
    }

    return {
        param($Request)
        $key = $cfg.ApiKey
        if ([string]::IsNullOrWhiteSpace($key) -and -not [string]::IsNullOrWhiteSpace($cfg.ApiKeyEnvVar)) {
            $key = [Environment]::GetEnvironmentVariable($cfg.ApiKeyEnvVar)
        }
        if ($cfg.Provider -ne 'Ollama' -and [string]::IsNullOrWhiteSpace($key)) {
            return @()
        }

        $sysPrompt = 'You map a missing CLI command name to official package manager package IDs. Return ONLY valid JSON matching {"candidates":[{"mechanism":"winget|scoop|brew|apt|dnf|pacman|npm|uv|dotnet-tool|cargo","package":"exact-package-id","reason":"short reason"}]}. Never return URLs, download links, or shell scripts.'
        $userPrompt = (@{
            command           = $Request.Command
            os                = $Request.OS
            osVersion         = $Request.OSVersion
            arch              = $Request.Arch
            allowedMechanisms = @($Request.AllowedMechanisms)
        } | ConvertTo-Json -Compress)

        $rawContent = $null
        if ($cfg.Provider -eq 'OpenAI') {
            $headers = @{ Authorization = "Bearer $key" }
            $body = @{
                model           = $cfg.Model
                response_format = @{ type = 'json_object' }
                messages        = @(
                    @{ role = 'system'; content = $sysPrompt }
                    @{ role = 'user';   content = $userPrompt }
                )
            } | ConvertTo-Json -Depth 10
            $resp = Invoke-RestMethod -Method Post -Uri $cfg.Endpoint -UseBasicParsing -ContentType 'application/json; charset=utf-8' -Headers $headers -Body $body -TimeoutSec 20 -ErrorAction Stop
            $rawContent = $resp.choices[0].message.content
        } elseif ($cfg.Provider -eq 'Anthropic') {
            $headers = @{
                'x-api-key'         = $key
                'anthropic-version' = '2023-06-01'
                'anthropic-beta'    = 'server-side-fallback-2026-07-01'
            }
            # Structured outputs constrain the reply to the candidate schema; nothing returned is executed.
            $schema = @{
                type                 = 'object'
                additionalProperties = $false
                required             = @('candidates')
                properties           = @{
                    candidates = @{
                        type  = 'array'
                        items = @{
                            type                 = 'object'
                            additionalProperties = $false
                            required             = @('mechanism', 'package', 'reason')
                            properties           = @{
                                mechanism = @{ type = 'string'; enum = @('winget', 'scoop', 'brew', 'apt', 'dnf', 'pacman', 'npm', 'uv', 'dotnet-tool', 'cargo') }
                                package   = @{ type = 'string' }
                                reason    = @{ type = 'string' }
                            }
                        }
                    }
                }
            }
            $body = @{
                model         = $cfg.Model
                max_tokens    = 16000
                fallbacks     = 'default'
                output_config = @{ effort = 'low'; format = @{ type = 'json_schema'; schema = $schema } }
                system        = $sysPrompt
                messages      = @(
                    @{ role = 'user'; content = $userPrompt }
                )
            } | ConvertTo-Json -Depth 12
            $resp = Invoke-RestMethod -Method Post -Uri $cfg.Endpoint -UseBasicParsing -ContentType 'application/json; charset=utf-8' -Headers $headers -Body $body -TimeoutSec 120 -ErrorAction Stop
            if ($resp.stop_reason -eq 'refusal') {
                Add-ToolFaultTrace "Anthropic LLM resolver declined the request ($($resp.stop_details.category))."
                return $null
            }
            $rawContent = ($resp.content | Where-Object { $_.type -eq 'text' } | Select-Object -First 1).text
        } elseif ($cfg.Provider -eq 'Ollama') {
            $body = @{
                model    = $cfg.Model
                stream   = $false
                format   = 'json'
                messages = @(
                    @{ role = 'system'; content = $sysPrompt }
                    @{ role = 'user';   content = $userPrompt }
                )
            } | ConvertTo-Json -Depth 10
            $resp = Invoke-RestMethod -Method Post -Uri $cfg.Endpoint -UseBasicParsing -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec 20 -ErrorAction Stop
            $rawContent = $resp.message.content
        }

        return $rawContent
    }.GetNewClosure()
}

function Invoke-ToolFaultLlmResolver {
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo),
        [psobject]$Config = (Get-ToolFaultEffectiveConfig)
    )

    Initialize-ToolFaultResolvers

    $llmResolver = $null
    if ($script:CustomResolvers.Contains('Llm')) {
        $llmResolver = $script:CustomResolvers['Llm'].ScriptBlock
    } elseif ($null -ne $Config.LlmConfig -and -not [string]::IsNullOrWhiteSpace($Config.LlmConfig.Provider)) {
        $llmResolver = New-ToolFaultLlmAdapterScriptBlock -Provider $Config.LlmConfig.Provider -Endpoint $Config.LlmConfig.Endpoint -Model $Config.LlmConfig.Model -ApiKeyEnvVar $Config.LlmConfig.ApiKeyEnvVar
    }

    if ($null -eq $llmResolver) {
        return @()
    }

    $request = [pscustomobject]@{
        Command           = $CommandName
        OS                = $Platform.OS
        OSVersion         = $Platform.OSVersion
        Arch              = $Platform.NativeArch
        AllowedMechanisms = @($Config.Mechanisms)
    }

    $rawOutput = $null
    try {
        Enable-ToolFaultTls12
        $rawOutput = & $llmResolver $request
    } catch {
        Add-ToolFaultTrace "LLM resolver error: $($_.Exception.Message)"
        return @()
    }

    $candidates = if ($rawOutput -is [string]) {
        ConvertFrom-ToolFaultLlmResponse -RawText $rawOutput
    } elseif ($null -ne $rawOutput) {
        $json = @{ candidates = @($rawOutput) } | ConvertTo-Json -Depth 6
        ConvertFrom-ToolFaultLlmResponse -RawText $json
    } else {
        @()
    }

    $confirmedResults = [System.Collections.Generic.List[psobject]]::new()
    foreach ($cand in @($candidates)) {
        if ($cand.mechanism -notin @($Config.Mechanisms)) { continue }

        $check = Confirm-ToolFaultPackageInIndex -Mechanism $cand.mechanism -Package $cand.package -CommandName $CommandName
        if (-not $check.Confirmed) {
            Add-ToolFaultTrace "Discarding unconfirmed LLM candidate '$($cand.mechanism):$($cand.package)': $($check.Reason)"
            continue
        }

        $confirmedResults.Add((New-ToolFaultSyntheticCandidate `
            -CommandName $CommandName `
            -Mechanism $cand.mechanism `
            -Package $cand.package `
            -DisplayName $check.Name `
            -Source $check.Source `
            -Publisher $check.Publisher `
            -ResolverSource 'Llm' `
            -Trust 'Llm' `
            -Reason $cand.reason `
            -Platform $Platform))
    }

    return $confirmedResults.ToArray()
}

function Resolve-ToolFaultCommandCandidates {
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo),
        [psobject]$Config = (Get-ToolFaultEffectiveConfig),
        [switch]$SkipNetwork,
        [scriptblock]$ConfirmNetworkSearch = $null
    )

    Initialize-ToolFaultResolvers

    $allCandidates = [System.Collections.Generic.List[psobject]]::new()
    $seenKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    $addUnique = {
        param($items)
        foreach ($item in @($items)) {
            if ($null -eq $item -or $null -eq $item.Tool) { continue }
            $k = "$($item.Tool.id)|$($item.ResolverSource)"
            if ($seenKeys.Add($k)) {
                $allCandidates.Add($item)
            }
        }
    }

    $networkApproved = $null

    foreach ($resolverName in @($Config.Resolvers)) {
        if ($resolverName -in @('Index', 'Llm') -and $allCandidates.Count -gt 0) {
            break
        }

        if ($resolverName -in @('Index', 'Llm')) {
            if ($SkipNetwork) { continue }
            if ($null -eq $networkApproved -and $null -ne $ConfirmNetworkSearch) {
                $networkApproved = [bool](& $ConfirmNetworkSearch $CommandName)
            }
            if ($networkApproved -eq $false) {
                break
            }
        }

        if ($script:CustomResolvers.Contains($resolverName) -and $resolverName -ne 'Llm') {
            try {
                $custom = $script:CustomResolvers[$resolverName]
                $req = [pscustomobject]@{
                    Command   = $CommandName
                    OS        = $Platform.OS
                    OSVersion = $Platform.OSVersion
                    Arch      = $Platform.NativeArch
                    Config    = $Config
                }
                $res = & $custom.ScriptBlock $req
                & $addUnique $res
            } catch {
                Add-ToolFaultTrace "Custom resolver '$resolverName' failed: $($_.Exception.Message)"
            }
            continue
        }

        switch ($resolverName) {
            'Shipped' { & $addUnique (Invoke-ToolFaultShippedResolver -CommandName $CommandName -Platform $Platform) }
            'Learned' { & $addUnique (Invoke-ToolFaultLearnedResolver -CommandName $CommandName -Platform $Platform) }
            'Index'   { & $addUnique (Invoke-ToolFaultIndexResolver   -CommandName $CommandName -Platform $Platform -Config $Config) }
            'Llm'     { & $addUnique (Invoke-ToolFaultLlmResolver     -CommandName $CommandName -Platform $Platform -Config $Config) }
        }
    }

    # Once the catalog has a tool for the command, an unreviewed search result for it no longer counts,
    # unless the user chose it.
    if (@($allCandidates | Where-Object { $_.ResolverSource -eq 'Shipped' }).Count -gt 0) {
        $preferred = Get-ToolFaultLearnedPreference -Command $CommandName
        return @($allCandidates | Where-Object { $_.ResolverSource -ne 'Learned' -or $_.Tool.id -eq $preferred -or -not (Get-ToolFaultSearchOrigin -Tool $_.Tool) })
    }
    return $allCandidates.ToArray()
}
