# Binary location, session PATH refresh, persistent PATH (Windows registry + WM_SETTINGCHANGE), and env/sessionInit.

function Test-TIExecutableFile {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$CommandName
    )
    if ([string]::IsNullOrWhiteSpace($Directory) -or -not (Test-Path -LiteralPath $Directory -PathType Container)) {
        return $null
    }

    $base = $CommandName
    if ($base -match '\.exe$') {
        $base = $base.Substring(0, $base.Length - 4)
    }

    $candidates = if ($IsWindows) {
        @("$base.exe", "$base.cmd", "$base.bat", "$base.com", $base)
    } else {
        @($base)
    }

    foreach ($c in $candidates) {
        $full = Join-Path $Directory $c
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            return (Resolve-Path -LiteralPath $full).Path
        }
    }
    return $null
}

function Get-TIRegistryPathSnapshot {
    if (-not $IsWindows) {
        return [pscustomobject]@{ User = @(); Machine = @() }
    }

    $readKey = {
        param([Microsoft.Win32.RegistryKey]$Root, [string]$SubKey)
        try {
            $k = $Root.OpenSubKey($SubKey, $false)
            if ($null -eq $k) { return @() }
            try {
                $val = $k.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                if ([string]::IsNullOrWhiteSpace($val)) { return @() }
                return @($val -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
            } finally {
                $k.Dispose()
            }
        } catch {
            Write-TIFallback "Could not read PATH from the registry key '$SubKey'" 'an empty list' $_
            return @()
        }
    }

    return [pscustomobject]@{
        User    = & $readKey ([Microsoft.Win32.Registry]::CurrentUser) 'Environment'
        Machine = & $readKey ([Microsoft.Win32.Registry]::LocalMachine) 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
    }
}

function Get-TIRegistryPathDiff {
    param(
        [psobject]$Before,
        [psobject]$After
    )
    if ($null -eq $Before -or $null -eq $After) { return @() }

    $oldSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($p in @($Before.User) + @($Before.Machine)) {
        $exp = Expand-TIPath -Path $p
        if (-not [string]::IsNullOrWhiteSpace($exp)) { $null = $oldSet.Add($exp.TrimEnd('\', '/')) }
    }

    $added = [System.Collections.Generic.List[string]]::new()
    foreach ($p in @($After.User) + @($After.Machine)) {
        $exp = Expand-TIPath -Path $p
        if ([string]::IsNullOrWhiteSpace($exp)) { continue }
        $norm = $exp.TrimEnd('\', '/')
        if (-not $oldSet.Contains($norm) -and (Test-Path -LiteralPath $norm -PathType Container)) {
            $null = $oldSet.Add($norm)
            $added.Add($norm)
        }
    }

    return $added.ToArray()
}

function Invoke-TIExternalProbe {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @()
    )
    $prevBypass = $script:BypassHandler
    $script:BypassHandler = $true
    try {
        $cmd = Get-Command -Name $FilePath -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $cmd) { return $null }
        $ErrorActionPreference = 'Continue'   # with Stop, Windows PowerShell throws on redirected stderr
        $out = & $cmd.Source @Arguments 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) {
            return (($out | Out-String).Trim())
        }
    } catch {
        Write-TIFallback "External probe '$FilePath' failed" 'the other ways to find the tool' $_
    } finally {
        $script:BypassHandler = $prevBypass
    }
    return $null
}

function Get-TIManagerLocations {
    param(
        [Parameter(Mandatory)][string]$Mechanism,
        [Parameter(Mandatory)][string]$CommandName,
        [string]$Scope = 'CurrentUser'
    )

    $dirs = [System.Collections.Generic.List[string]]::new()
    $directFiles = [System.Collections.Generic.List[string]]::new()

    switch ($Mechanism) {
        'winget' {
            if ($IsWindows) {
                $dirs.Add((Expand-TIPath '%LOCALAPPDATA%\Microsoft\WinGet\Links'))
                $dirs.Add((Expand-TIPath '%ProgramFiles%\WinGet\Links'))
                $dirs.Add((Expand-TIPath '%LOCALAPPDATA%\Microsoft\WindowsApps'))
            }
        }
        'scoop' {
            $which = Invoke-TIExternalProbe -FilePath 'scoop' -Arguments @('which', $CommandName)
            if ($which -and (Test-Path -LiteralPath $which -PathType Leaf)) {
                $directFiles.Add($which)
            }
            if ($IsWindows) {
                $dirs.Add((Expand-TIPath '%USERPROFILE%\scoop\shims'))
                $dirs.Add((Expand-TIPath '%ProgramData%\scoop\shims'))
            }
        }
        'brew' {
            $prefix = Invoke-TIExternalProbe -FilePath 'brew' -Arguments @('--prefix')
            if ($prefix) { $dirs.Add((Join-Path $prefix 'bin')) }
            $dirs.Add('/opt/homebrew/bin')
            $dirs.Add('/usr/local/bin')
        }
        'npm' {
            $prefix = Invoke-TIExternalProbe -FilePath 'npm' -Arguments @('prefix', '-g')
            if ($prefix) {
                if ($IsWindows) { $dirs.Add($prefix) }
                else { $dirs.Add((Join-Path $prefix 'bin')) }
            }
            if ($IsWindows) { $dirs.Add((Expand-TIPath '%APPDATA%\npm')) }
        }
        'uv' {
            $uvBin = Invoke-TIExternalProbe -FilePath 'uv' -Arguments @('tool', 'dir', '--bin')
            if ($uvBin) { $dirs.Add($uvBin) }
            if ($IsWindows) { $dirs.Add((Expand-TIPath '%USERPROFILE%\.local\bin')) }
            else { $dirs.Add((Expand-TIPath '~/.local/bin')) }
        }
        'dotnet-tool' {
            if ($IsWindows) { $dirs.Add((Expand-TIPath '%USERPROFILE%\.dotnet\tools')) }
            else { $dirs.Add((Expand-TIPath '~/.dotnet/tools')) }
        }
        'cargo' {
            if ($IsWindows) { $dirs.Add((Expand-TIPath '%USERPROFILE%\.cargo\bin')) }
            else { $dirs.Add((Expand-TIPath '~/.cargo/bin')) }
        }
        default {
            if (-not $IsWindows) {
                $dirs.Add('/usr/local/bin')
                $dirs.Add('/usr/bin')
            }
        }
    }

    return [pscustomobject]@{
        DirectFiles = $directFiles.ToArray()
        Directories = @($dirs | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    }
}

function Search-TIDirectoryBounded {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$CommandName,
        [int]$MaxDepth = 4
    )
    if ([string]::IsNullOrWhiteSpace($Root) -or -not (Test-Path -LiteralPath $Root -PathType Container)) {
        return $null
    }

    $queue = [System.Collections.Generic.Queue[psobject]]::new()
    $queue.Enqueue([pscustomobject]@{ Dir = $Root; Depth = 0 })

    while ($queue.Count -gt 0) {
        $item = $queue.Dequeue()
        $found = Test-TIExecutableFile -Directory $item.Dir -CommandName $CommandName
        if ($found) { return $found }

        if ($item.Depth -lt $MaxDepth) {
            try {
                foreach ($sub in [System.IO.Directory]::EnumerateDirectories($item.Dir)) {
                    $queue.Enqueue([pscustomobject]@{ Dir = $sub; Depth = ($item.Depth + 1) })
                }
            } catch { Write-TIFallback "Could not list '$($item.Dir)'" 'the other folders' $_ }
        }
    }
    return $null
}

function Find-TIBinary {
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [psobject]$Recipe,
        [string]$Scope = 'CurrentUser',
        [string[]]$RegistryDiffDirs = @(),
        [string[]]$ExtraSearchRoots = @()
    )

    $discoveredDirs = [System.Collections.Generic.List[string]]::new()
    $mechanism = if ($Recipe -and $Recipe.mechanism) { [string]$Recipe.mechanism } else { 'unknown' }

    # 1. Recipe's path.hints, expanded for the scope used
    if ($null -ne $Recipe -and $null -ne $Recipe.path -and $null -ne $Recipe.path.hints) {
        $hints = @($Recipe.path.hints)
        # Prioritize user-scoped hints for CurrentUser and machine-scoped hints for AllUsers
        $orderedHints = if ($Scope -eq 'CurrentUser') {
            @($hints | Where-Object { $_ -match '(?i)LOCALAPPDATA|APPDATA|USERPROFILE|~' }) +
            @($hints | Where-Object { $_ -notmatch '(?i)LOCALAPPDATA|APPDATA|USERPROFILE|~' })
        } else {
            @($hints | Where-Object { $_ -match '(?i)ProgramFiles|ProgramData|/usr|/opt' }) +
            @($hints | Where-Object { $_ -notmatch '(?i)ProgramFiles|ProgramData|/usr|/opt' })
        }

        # npm's global folder is often elsewhere (nvm, fnm, a custom prefix). Try the same hints there too.
        $npmHints = @($orderedHints | Where-Object { $mechanism -eq 'npm' -and $_ -match '^%APPDATA%\\npm\\.' })
        if ($npmHints.Count -gt 0) {
            $npmPrefix = Invoke-TIExternalProbe -FilePath 'npm' -Arguments @('prefix', '-g')
            if ($npmPrefix) { $orderedHints = @($npmHints | ForEach-Object { Join-Path $npmPrefix $_.Substring('%APPDATA%\npm\'.Length) }) + $orderedHints }
        }

        foreach ($h in $orderedHints) {
            $exp = Expand-TIPath -Path $h
            $found = Test-TIExecutableFile -Directory $exp -CommandName $CommandName
            if ($found) {
                $discoveredDirs.Add((Split-Path -Parent $found))
                return [pscustomobject]@{
                    Path            = $found
                    Source          = 'hints'
                    Directories     = @($discoveredDirs + $RegistryDiffDirs | Select-Object -Unique)
                }
            }
        }
    }

    # 2. Package manager's own answer
    $mgrLoc = Get-TIManagerLocations -Mechanism $mechanism -CommandName $CommandName -Scope $Scope
    foreach ($f in @($mgrLoc.DirectFiles)) {
        if (Test-Path -LiteralPath $f -PathType Leaf) {
            $discoveredDirs.Add((Split-Path -Parent $f))
            return [pscustomobject]@{
                Path        = (Resolve-Path -LiteralPath $f).Path
                Source      = 'manager'
                Directories = @($discoveredDirs + $RegistryDiffDirs | Select-Object -Unique)
            }
        }
    }
    foreach ($d in @($mgrLoc.Directories)) {
        $found = Test-TIExecutableFile -Directory $d -CommandName $CommandName
        if ($found) {
            $discoveredDirs.Add((Split-Path -Parent $found))
            return [pscustomobject]@{
                Path        = $found
                Source      = 'manager'
                Directories = @($discoveredDirs + $RegistryDiffDirs | Select-Object -Unique)
            }
        }
    }

    # 3. Before-and-after diff of Windows User and Machine PATH registry values
    # An empty diff can arrive as $null, which would otherwise be bound as one empty directory.
    foreach ($d in @($RegistryDiffDirs | Where-Object { $_ })) {
        $found = Test-TIExecutableFile -Directory $d -CommandName $CommandName
        if ($found) {
            $discoveredDirs.Add((Split-Path -Parent $found))
            return [pscustomobject]@{
                Path        = $found
                Source      = 'registry-diff'
                Directories = @($discoveredDirs + $RegistryDiffDirs | Select-Object -Unique)
            }
        }
    }

    # 4. Bounded search of install roots reported by manager / caller
    $roots = [System.Collections.Generic.List[string]]::new()
    foreach ($r in @($ExtraSearchRoots)) {
        if (-not [string]::IsNullOrWhiteSpace($r)) { $roots.Add((Expand-TIPath -Path $r)) }
    }
    if ($IsWindows -and $mechanism -eq 'winget') {
        $roots.Add((Expand-TIPath '%LOCALAPPDATA%\Microsoft\WinGet\Packages'))
    }
    foreach ($root in $roots) {
        $found = Search-TIDirectoryBounded -Root $root -CommandName $CommandName -MaxDepth 4
        if ($found) {
            $discoveredDirs.Add((Split-Path -Parent $found))
            return [pscustomobject]@{
                Path        = $found
                Source      = 'bounded-search'
                Directories = @($discoveredDirs + $RegistryDiffDirs | Select-Object -Unique)
            }
        }
    }

    # 5. Fallback: already on session PATH (e.g., preinstalled or refreshed)
    $prevBypass = $script:BypassHandler
    $script:BypassHandler = $true
    try {
        $cmd = Get-Command -Name $CommandName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd -and (Test-Path -LiteralPath $cmd.Source -PathType Leaf)) {
            $dir = Split-Path -Parent $cmd.Source
            return [pscustomobject]@{
                Path        = $cmd.Source
                Source      = 'session-path'
                Directories = @(@($dir) + $RegistryDiffDirs | Select-Object -Unique)
            }
        }
    } finally {
        $script:BypassHandler = $prevBypass
    }

    return $null
}

function Add-TISessionPath {
    param([string[]]$Directories)

    $added = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Directories -or $Directories.Count -eq 0) { return @() }

    $sep = [System.IO.Path]::PathSeparator
    $cmp = if ($IsWindows) { [System.StringComparer]::OrdinalIgnoreCase } else { [System.StringComparer]::Ordinal }
    $currentParts = @($env:PATH -split [regex]::Escape($sep) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $existing = [System.Collections.Generic.HashSet[string]]::new($cmp)
    foreach ($p in $currentParts) {
        $null = $existing.Add($p.TrimEnd('\', '/'))
    }

    $newParts = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $currentParts) { $newParts.Add($p) }

    foreach ($d in $Directories) {
        if ([string]::IsNullOrWhiteSpace($d)) { continue }
        $exp = (Expand-TIPath -Path $d).TrimEnd('\', '/')
        if (-not (Test-Path -LiteralPath $exp -PathType Container)) { continue }
        if ($existing.Add($exp)) {
            $newParts.Add($exp)
            $added.Add($exp)
        }
    }

    if ($added.Count -gt 0) {
        $env:PATH = $newParts -join $sep
        # Invalidate existing command cache since PATH changed
        $script:ExistingCmdCache = $null
    }

    return $added.ToArray()
}

function Add-TIPersistentPath {
    param(
        [string[]]$Directories,
        [string]$PersistMode = 'installer'
    )

    if ($PersistMode -ne 'toolinstall') {
        return @()
    }
    if (-not $IsWindows) {
        # Spec: On Unix ToolInstall does not edit shell rc files; persistence is via $PROFILE (Enable-TI -Persist).
        return @()
    }
    if ($null -eq $Directories -or $Directories.Count -eq 0) {
        return @()
    }

    $persisted = [System.Collections.Generic.List[string]]::new()
    try {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
        if ($null -eq $key) { return @() }
        try {
            $rawPath = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $parts = [System.Collections.Generic.List[string]]::new()
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

            foreach ($p in ($rawPath -split ';')) {
                if ([string]::IsNullOrWhiteSpace($p)) { continue }
                $trimmed = $p.Trim()
                $parts.Add($trimmed)
                $null = $seen.Add((Expand-TIPath -Path $trimmed).TrimEnd('\', '/'))
            }

            foreach ($d in $Directories) {
                if ([string]::IsNullOrWhiteSpace($d)) { continue }
                $exp = (Expand-TIPath -Path $d).TrimEnd('\', '/')
                if ($seen.Add($exp)) {
                    $portable = ConvertTo-TIPortablePath -Path $exp
                    $parts.Add($portable)
                    $persisted.Add($portable)
                }
            }

            if ($persisted.Count -gt 0) {
                $newVal = $parts -join ';'
                $key.SetValue('Path', $newVal, [Microsoft.Win32.RegistryValueKind]::ExpandString)
                Initialize-TINativeMethods
                if ('ToolInstall.NativeMethods' -as [type]) {
                    $null = [ToolInstall.NativeMethods]::BroadcastEnvironmentChange()
                }
            }
        } finally {
            $key.Dispose()
        }
    } catch {
        Write-TIFallback 'Failed persisting user Path' 'PATH in this window only' $_ -Show
    }

    return $persisted.ToArray()
}

function Apply-TIRecipeEnvironment {
    param([psobject]$Recipe)

    $envApplied = $null
    $sessionInitApplied = $null

    if ($null -ne $Recipe -and $null -ne $Recipe.PSObject.Properties['env'] -and $null -ne $Recipe.env) {
        $applied = [ordered]@{}
        $props = if ($Recipe.env -is [System.Collections.IDictionary]) {
            $Recipe.env.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Name = $_.Key; Value = $_.Value } }
        } else {
            $Recipe.env.PSObject.Properties
        }
        foreach ($p in $props) {
            $expanded = Expand-TIPath -Path ([string]$p.Value)
            [Environment]::SetEnvironmentVariable($p.Name, $expanded, 'Process')
            $applied[$p.Name] = ConvertTo-TIPortablePath -Path $expanded
        }
        if ($applied.Count -gt 0) { $envApplied = [pscustomobject]$applied }
    }

    if ($null -ne $Recipe -and $null -ne $Recipe.PSObject.Properties['sessionInit'] -and -not [string]::IsNullOrWhiteSpace($Recipe.sessionInit)) {
        $initCmd = [string]$Recipe.sessionInit
        try {
            $prevBypass = $script:BypassHandler
            $script:BypassHandler = $true
            try {
                $sb = [scriptblock]::Create($initCmd)
                $output = (& $sb | Out-String)
                if (-not [string]::IsNullOrWhiteSpace($output)) {
                    $evalSb = [scriptblock]::Create($output)
                    & $evalSb | Out-Null
                }
                $sessionInitApplied = $initCmd
            } finally {
                $script:BypassHandler = $prevBypass
            }
        } catch {
            Write-TIFallback "sessionInit '$initCmd' failed" 'the tool without its shell setup' $_ -Show
        }
    }

    return [pscustomobject]@{
        Env         = $envApplied
        SessionInit = $sessionInitApplied
    }
}

function Initialize-TILearnedSessionPaths {
    try {
        $dirs = Get-TILearnedPathDirectories
        if ($dirs.Count -gt 0) {
            $null = Add-TISessionPath -Directories $dirs
        }
    } catch {
        Write-TIFallback 'Initialize-TILearnedSessionPaths error' 'PATH as it is' $_
    }
}
