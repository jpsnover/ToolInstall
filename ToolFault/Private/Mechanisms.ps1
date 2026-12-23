# Package manager command builders, runners, elevation helpers, URL hash verification, and stderr dependency detection.

function Resolve-ToolFaultMechanismExecutable {
    param([Parameter(Mandatory)][string]$ExecutableName)

    $prevBypass = $script:BypassHandler
    $script:BypassHandler = $true
    try {
        $cmd = Get-Command -Name $ExecutableName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd) {
            return $cmd.Source
        }
    } finally {
        $script:BypassHandler = $prevBypass
    }
    return $ExecutableName
}

function Test-ToolFaultWindowsSudoEnabled {
    # True only when Windows sudo is enabled in inline mode, the one mode whose output returns to the caller.
    # HKLM\...\Sudo\Enabled: 1 = new window, 2 = input disabled, 3 = inline.
    if (-not $IsWindows) { return $false }
    try {
        $mode = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Sudo' -Name Enabled -ErrorAction Stop).Enabled
        return ([int]$mode -eq 3)
    } catch {
        return $false
    }
}

function Test-ToolFaultProtectedPath {
    # True when the file sits in a folder only administrators can modify, so running it elevated
    # cannot be hijacked by a non-elevated process replacing the file.
    param([Parameter(Mandatory)][string]$Path)

    if (-not $IsWindows) { return $true }
    try { $full = [System.IO.Path]::GetFullPath($Path) } catch { return $false }

    $roots = @($env:windir, $env:ProgramFiles, ${env:ProgramFiles(x86)}, ${env:ProgramW6432}) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
    foreach ($root in $roots) {
        $prefix = $root.TrimEnd('\') + '\'
        if ($full.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Resolve-ToolFaultElevationTarget {
    # App execution aliases (for example winget.exe) live in %LOCALAPPDATA%\Microsoft\WindowsApps, which the
    # user can write to. Resolve them to the real binary inside the package before running elevated.
    param([Parameter(Mandatory)][string]$FilePath)

    if (-not $IsWindows) { return $FilePath }
    $full = [System.IO.Path]::GetFullPath($FilePath)
    $aliasDir = (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps').TrimEnd('\') + '\'
    if (-not $full.StartsWith($aliasDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $full
    }

    $packageByAlias = @{ 'winget.exe' = 'Microsoft.DesktopAppInstaller' }
    $leaf = [System.IO.Path]::GetFileName($full).ToLowerInvariant()
    if ($packageByAlias.ContainsKey($leaf)) {
        try {
            $pkg = Get-AppxPackage -Name $packageByAlias[$leaf] -ErrorAction Stop | Sort-Object Version -Descending | Select-Object -First 1
            if ($null -ne $pkg) {
                $real = Join-Path $pkg.InstallLocation $leaf
                if (Test-Path -LiteralPath $real -PathType Leaf) { return $real }
            }
        } catch {
            Add-ToolFaultTrace "Could not resolve app alias '$full': $($_.Exception.Message)"
        }
    }
    return $full
}

function New-ToolFaultElevatedChildCommand {
    # Builds the -EncodedCommand for the elevated child. The child runs exactly one executable with exactly the
    # given arguments, then sends exit code and output back over a named pipe. Nothing is read from disk.
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$PipeName
    )

    $spec = @{ FilePath = $FilePath; Arguments = @($Arguments); Pipe = $PipeName } | ConvertTo-Json -Compress
    $specB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($spec))

    $child = @'
$ErrorActionPreference = 'Stop'
$spec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__SPEC__')) | ConvertFrom-Json
$code = -1; $out = ''; $err = ''
try {
    $psi = [Diagnostics.ProcessStartInfo]::new([string]$spec.FilePath)
    foreach ($a in @($spec.Arguments | Where-Object { $null -ne $_ })) { $psi.ArgumentList.Add([string]$a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $out = $p.StandardOutput.ReadToEnd()
    $p.WaitForExit()
    $err = $errTask.Result
    $code = $p.ExitCode
} catch {
    $err = $_.Exception.Message
}
$pipe = [IO.Pipes.NamedPipeClientStream]::new('.', [string]$spec.Pipe, [IO.Pipes.PipeDirection]::Out)
try {
    $pipe.Connect(10000)
    $w = [IO.StreamWriter]::new($pipe)
    $w.Write((@{ ExitCode = $code; StdOut = $out; StdErr = $err } | ConvertTo-Json -Compress))
    $w.Flush()
} catch { } finally { $pipe.Dispose() }
exit $code
'@
    $child = $child.Replace('__SPEC__', $specB64)
    return [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($child))
}

function Start-ToolFaultElevatedProcess {
    # Starts a process through UAC. Process.Start with the runas verb reports a declined prompt as
    # Win32 error 1223 regardless of display language, unlike Start-Process.
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [switch]$Hidden
    )
    if ($null -ne $script:ElevatedStartOverride) {
        return (& $script:ElevatedStartOverride $FilePath $ArgumentList ([bool]$Hidden))
    }
    $psi = [System.Diagnostics.ProcessStartInfo]::new($FilePath)
    foreach ($a in $ArgumentList) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $true
    $psi.Verb = 'runas'
    if ($Hidden) { $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden }
    return [System.Diagnostics.Process]::Start($psi)
}

function Test-ToolFaultUacCancel {
    param([System.Exception]$Exception)
    for ($e = $Exception; $null -ne $e; $e = $e.InnerException) {
        if ($e -is [System.ComponentModel.Win32Exception] -and $e.NativeErrorCode -eq 1223) { return $true }
    }
    return $false
}

function Invoke-ToolFaultElevatedCaptured {
    # Runs one command elevated through UAC and captures its exit code and output via a named pipe.
    # Returns $null when this PowerShell cannot be used as the elevated host (it is not in a protected folder).
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @()
    )

    $hostExe = [Environment]::ProcessPath
    if ([string]::IsNullOrWhiteSpace($hostExe) -or -not (Test-ToolFaultProtectedPath -Path $hostExe)) {
        Add-ToolFaultTrace "Elevated output capture skipped: PowerShell host '$hostExe' is not in a protected folder."
        return $null
    }

    $pipeName = 'toolfault-' + [Guid]::NewGuid().ToString('N')
    $server = [System.IO.Pipes.NamedPipeServerStream]::new(
        $pipeName, [System.IO.Pipes.PipeDirection]::In, 1,
        [System.IO.Pipes.PipeTransmissionMode]::Byte,
        ([System.IO.Pipes.PipeOptions]::Asynchronous -bor [System.IO.Pipes.PipeOptions]::CurrentUserOnly))
    try {
        $encoded = New-ToolFaultElevatedChildCommand -FilePath $FilePath -Arguments $Arguments -PipeName $pipeName
        $proc = Start-ToolFaultElevatedProcess -FilePath $hostExe -ArgumentList @('-NoProfile', '-NonInteractive', '-NoLogo', '-WindowStyle', 'Hidden', '-EncodedCommand', $encoded) -Hidden

        $connect = $server.WaitForConnectionAsync()
        while (-not $connect.IsCompleted -and -not $proc.HasExited) {
            $null = $connect.Wait(200)
        }
        # The child connects just before it exits; give a finished child a moment to reach the pipe.
        if (-not $connect.IsCompleted) { $null = $connect.Wait(2000) }

        $payload = $null
        if ($connect.IsCompleted -and -not $connect.IsFaulted) {
            $reader = [System.IO.StreamReader]::new($server)
            $text = $reader.ReadToEnd()
            if (-not [string]::IsNullOrWhiteSpace($text)) {
                try { $payload = $text | ConvertFrom-Json -ErrorAction Stop } catch { $payload = $null }
            }
        }
        $proc.WaitForExit()

        if ($null -ne $payload) {
            return [pscustomobject]@{ ExitCode = [int]$payload.ExitCode; StdOut = [string]$payload.StdOut; StdErr = [string]$payload.StdErr; Elevated = $true; Cancelled = $false }
        }
        return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = ''; StdErr = 'Elevated step returned no output.'; Elevated = $true; Cancelled = $false }
    } finally {
        $server.Dispose()
    }
}

function Get-ToolFaultElevationRequirement {
    param(
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][string]$Scope,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo)
    )

    $mech = [string]$Recipe.mechanism
    $elevList = @()
    if ($null -ne $Recipe.PSObject.Properties['elevation'] -and $null -ne $Recipe.elevation) {
        $elevList = @($Recipe.elevation)
    }

    $needsElevatedCaller = $false
    $elevatesSelf = ($elevList -contains 'elevatesSelf')
    $warning = $null

    if ($elevList -contains 'elevationRequired') {
        $needsElevatedCaller = $true
    }

    switch ($mech) {
        'apt'    { $needsElevatedCaller = $true }
        'dnf'    { $needsElevatedCaller = $true }
        'pacman' { $needsElevatedCaller = $true }
        'scoop'  { if ($Scope -eq 'AllUsers') { $needsElevatedCaller = $true } }
        'winget' {
            if ($Scope -eq 'AllUsers' -and -not $elevatesSelf) {
                $needsElevatedCaller = $true
            }
            if (@($Recipe.scopes).Count -eq 0) {
                $warning = 'Installer decides scope; elevation may be requested.'
            }
        }
    }

    $method = 'none'
    if ($needsElevatedCaller -and -not $Platform.IsElevated) {
        if ($Platform.OS -eq 'windows') {
            $method = if (Test-ToolFaultWindowsSudoEnabled) { 'sudo' } else { 'RunAs' }
        } else {
            $method = 'sudo'
        }
    } elseif ($elevatesSelf) {
        $method = 'elevatesSelf'
    }

    return [pscustomobject]@{
        NeedsElevatedCaller = $needsElevatedCaller
        ElevatesSelf        = $elevatesSelf
        Method              = $method
        Warning             = $warning
    }
}

function Get-ToolFaultInstallCommandSpec {
    param(
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][string]$Scope,
        [string]$Arch,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo)
    )

    $mech = [string]$Recipe.mechanism
    $pkg = [string]$Recipe.package
    $src = if ($Recipe.PSObject.Properties['source'] -and $Recipe.source) { [string]$Recipe.source } else { $null }
    $declaredScopes = @($Recipe.scopes)
    $elev = Get-ToolFaultElevationRequirement -Recipe $Recipe -Scope $Scope -Platform $Platform

    $filePath = $null
    $cmdArgList = [System.Collections.Generic.List[string]]::new()

    switch ($mech) {
        'preinstalled' {
            $filePath = $null
        }
        'winget' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'winget'
            $cmdArgList.Add('install')
            $cmdArgList.Add('--id'); $cmdArgList.Add($pkg)
            $cmdArgList.Add('--exact')
            if ($src -in @('winget', 'msstore')) {
                $cmdArgList.Add('--source'); $cmdArgList.Add($src)
            }
            if ($Scope -eq 'CurrentUser' -and ($declaredScopes -contains 'CurrentUser')) {
                $cmdArgList.Add('--scope'); $cmdArgList.Add('user')
            } elseif ($Scope -eq 'AllUsers' -and ($declaredScopes -contains 'AllUsers')) {
                $cmdArgList.Add('--scope'); $cmdArgList.Add('machine')
            }
            if (-not [string]::IsNullOrWhiteSpace($Arch) -and $Arch -notin @('any', 'neutral')) {
                $cmdArgList.Add('--architecture'); $cmdArgList.Add($Arch)
            }
            $cmdArgList.Add('--accept-package-agreements')
            $cmdArgList.Add('--accept-source-agreements')
        }
        'scoop' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'scoop'
            $cmdArgList.Add('install')
            if ($Scope -eq 'AllUsers') { $cmdArgList.Add('--global') }
            $cmdArgList.Add($pkg)
        }
        'brew' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'brew'
            $cmdArgList.Add('install')
            if ($Recipe.PSObject.Properties['installerTypes'] -and (@($Recipe.installerTypes) -contains 'cask')) {
                $cmdArgList.Add('--cask')
            }
            $cmdArgList.Add($pkg)
        }
        'apt' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'apt-get'
            $cmdArgList.Add('install'); $cmdArgList.Add('-y'); $cmdArgList.Add($pkg)
        }
        'dnf' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'dnf'
            $cmdArgList.Add('install'); $cmdArgList.Add('-y'); $cmdArgList.Add($pkg)
        }
        'pacman' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'pacman'
            $cmdArgList.Add('-S'); $cmdArgList.Add('--noconfirm'); $cmdArgList.Add($pkg)
        }
        'npm' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'npm'
            $cmdArgList.Add('install'); $cmdArgList.Add('-g'); $cmdArgList.Add($pkg)
        }
        'uv' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'uv'
            $cmdArgList.Add('tool'); $cmdArgList.Add('install'); $cmdArgList.Add($pkg)
        }
        'dotnet-tool' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'dotnet'
            $cmdArgList.Add('tool'); $cmdArgList.Add('install'); $cmdArgList.Add('--global'); $cmdArgList.Add($pkg)
        }
        'cargo' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'cargo'
            $cmdArgList.Add('install'); $cmdArgList.Add($pkg)
        }
        'url' {
            $filePath = 'url-download'
            $cmdArgList.Add($pkg)
        }
        default {
            throw "Unsupported install mechanism '$mech'."
        }
    }

    $argArray = $cmdArgList.ToArray()
    $display = if ($null -eq $filePath) {
        "(preinstalled: $pkg)"
    } else {
        $baseName = [System.IO.Path]::GetFileName($filePath)
        $prefix = if ($elev.NeedsElevatedCaller -and -not $Platform.IsElevated) {
            if ($elev.Method -eq 'sudo') { 'sudo ' } else { '[RunAs] ' }
        } else { '' }
        "$prefix$baseName $($argArray -join ' ')"
    }

    return [pscustomobject]@{
        Mechanism           = $mech
        FilePath            = $filePath
        Arguments           = $argArray
        DisplayCommand      = $display
        NeedsElevatedCaller = $elev.NeedsElevatedCaller
        ElevatesSelf        = $elev.ElevatesSelf
        ElevationMethod     = $elev.Method
        ElevationWarning    = $elev.Warning
    }
}

function Get-ToolFaultUninstallCommandSpec {
    param(
        [Parameter(Mandatory)][psobject]$Recipe,
        [string]$Scope = 'CurrentUser',
        [psobject]$Platform = (Get-ToolFaultPlatformInfo)
    )

    $mech = [string]$Recipe.mechanism
    $pkg = [string]$Recipe.package
    $elev = Get-ToolFaultElevationRequirement -Recipe $Recipe -Scope $Scope -Platform $Platform

    $filePath = $null
    $cmdArgList = [System.Collections.Generic.List[string]]::new()

    switch ($mech) {
        'preinstalled' { $filePath = $null }
        'winget' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'winget'
            $cmdArgList.Add('uninstall'); $cmdArgList.Add('--id'); $cmdArgList.Add($pkg); $cmdArgList.Add('--exact')
        }
        'scoop' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'scoop'
            $cmdArgList.Add('uninstall')
            if ($Scope -eq 'AllUsers') { $cmdArgList.Add('--global') }
            $cmdArgList.Add($pkg)
        }
        'brew' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'brew'
            $cmdArgList.Add('uninstall'); $cmdArgList.Add($pkg)
        }
        'apt' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'apt-get'
            $cmdArgList.Add('remove'); $cmdArgList.Add('-y'); $cmdArgList.Add($pkg)
        }
        'dnf' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'dnf'
            $cmdArgList.Add('remove'); $cmdArgList.Add('-y'); $cmdArgList.Add($pkg)
        }
        'pacman' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'pacman'
            $cmdArgList.Add('-R'); $cmdArgList.Add('--noconfirm'); $cmdArgList.Add($pkg)
        }
        'npm' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'npm'
            $cmdArgList.Add('uninstall'); $cmdArgList.Add('-g'); $cmdArgList.Add($pkg)
        }
        'uv' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'uv'
            $cmdArgList.Add('tool'); $cmdArgList.Add('uninstall'); $cmdArgList.Add($pkg)
        }
        'dotnet-tool' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'dotnet'
            $cmdArgList.Add('tool'); $cmdArgList.Add('uninstall'); $cmdArgList.Add('--global'); $cmdArgList.Add($pkg)
        }
        'cargo' {
            $filePath = Resolve-ToolFaultMechanismExecutable 'cargo'
            $cmdArgList.Add('uninstall'); $cmdArgList.Add($pkg)
        }
        default { $filePath = $null }
    }

    return [pscustomobject]@{
        Mechanism           = $mech
        FilePath            = $filePath
        Arguments           = $cmdArgList.ToArray()
        NeedsElevatedCaller = $elev.NeedsElevatedCaller
        ElevationMethod     = $elev.Method
    }
}

function Invoke-ToolFaultProcess {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [switch]$Elevate,
        [string]$ElevationMethod = 'none'
    )

    # Injectable hook for unit/integration testing without hitting real package managers
    if ($null -ne $script:ProcessRunnerOverride) {
        return (& $script:ProcessRunnerOverride $FilePath $Arguments ([bool]$Elevate) $ElevationMethod)
    }

    $plat = Get-ToolFaultPlatformInfo
    $actuallyElevated = [bool]$Elevate -and (-not $plat.IsElevated)

    if ($actuallyElevated) {
        $target = Resolve-ToolFaultElevationTarget -FilePath $FilePath
        if (-not (Test-ToolFaultProtectedPath -Path $target)) {
            return [pscustomobject]@{
                ExitCode  = -1
                StdOut    = ''
                StdErr    = "ToolFault will not run '$target' elevated: it is in a folder a non-administrator can modify."
                Elevated  = $false
                Cancelled = $false
                Refused   = $true
            }
        }

        try {
            if ($ElevationMethod -eq 'sudo') {
                $sudoExe = Resolve-ToolFaultMechanismExecutable 'sudo'
                $psi = [System.Diagnostics.ProcessStartInfo]::new()
                $psi.FileName = $sudoExe
                foreach ($a in (@($target) + @($Arguments))) { $psi.ArgumentList.Add($a) }
                $psi.UseShellExecute = $false
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $proc = [System.Diagnostics.Process]::Start($psi)
                $errTask = $proc.StandardError.ReadToEndAsync()
                $stdout = $proc.StandardOutput.ReadToEnd()
                $proc.WaitForExit()
                return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = $stdout; StdErr = $errTask.Result; Elevated = $true; Cancelled = $false }
            }

            # Windows UAC: run only the exact package manager command, with output captured over a pipe.
            $captured = Invoke-ToolFaultElevatedCaptured -FilePath $target -Arguments $Arguments
            if ($null -ne $captured) { return $captured }

            # Fallback when this PowerShell cannot host the elevated child: run the command itself, exit code only.
            $proc = Start-ToolFaultElevatedProcess -FilePath $target -ArgumentList $Arguments
            $proc.WaitForExit()
            return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = ''; StdErr = ''; Elevated = $true; Cancelled = $false }
        } catch {
            if (Test-ToolFaultUacCancel -Exception $_.Exception) {
                return [pscustomobject]@{ ExitCode = 1223; StdOut = ''; StdErr = 'The elevation prompt was declined.'; Elevated = $false; Cancelled = $true }
            }
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = "Elevated step could not start: $($_.Exception.Message)"; Elevated = $false; Cancelled = $false }
        }
    }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $stdout = $proc.StandardOutput.ReadToEnd()
        $stderr = $proc.StandardError.ReadToEnd()
        $proc.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $proc.ExitCode
            StdOut   = $stdout
            StdErr   = $stderr
            Elevated = $plat.IsElevated
        }
    } catch {
        return [pscustomobject]@{
            ExitCode = -1
            StdOut   = ''
            StdErr   = $_.Exception.Message
            Elevated = $false
        }
    }
}

function Invoke-ToolFaultUrlInstall {
    param(
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][string]$ResolverSource
    )

    if ($ResolverSource -ne 'Shipped') {
        throw "Security policy violation: 'url' recipes are permitted only in the reviewed shipped catalog."
    }
    $expectedHash = if ($Recipe.PSObject.Properties['sha256']) { [string]$Recipe.sha256 } else { $null }
    if ([string]::IsNullOrWhiteSpace($expectedHash)) {
        throw "Security policy violation: 'url' recipe '$($Recipe.package)' is missing a pinned SHA-256 hash."
    }

    $uri = [string]$Recipe.package
    if ($uri -notmatch '^https://') {
        throw "Security policy violation: 'url' recipe must use HTTPS."
    }

    $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("toolfault-url-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
    try {
        $fileName = [System.IO.Path]::GetFileName(([Uri]$uri).AbsolutePath)
        if ([string]::IsNullOrWhiteSpace($fileName)) { $fileName = 'installer.ps1' }
        $dest = Join-Path $tmpDir $fileName

        Invoke-WebRequest -Uri $uri -OutFile $dest -TimeoutSec 60 -ErrorAction Stop
        $actualHash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
        if (-not $actualHash.Equals($expectedHash.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "SHA-256 mismatch for '$uri'. Expected '$expectedHash', got '$actualHash'."
        }

        $ext = [System.IO.Path]::GetExtension($dest).ToLowerInvariant()
        if ($ext -eq '.ps1') {
            $pwsh = (Get-Process -Id $PID).Path
            return (Invoke-ToolFaultProcess -FilePath $pwsh -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $dest))
        } elseif ($ext -eq '.sh') {
            return (Invoke-ToolFaultProcess -FilePath '/bin/sh' -Arguments @($dest))
        } else {
            return (Invoke-ToolFaultProcess -FilePath $dest -Arguments @())
        }
    } finally {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Find-ToolFaultMissingDependencyFromStderr {
    param(
        [string]$StdErr,
        [string]$StdOut = ''
    )

    $combined = "$StdErr`n$StdOut"
    if ([string]::IsNullOrWhiteSpace($combined)) { return $null }

    $patterns = @(
        "(?i)'([A-Za-z0-9._\-]+)'\s+is not recognized as an? (?:internal or external command|name of a cmdlet)",
        "(?i)([A-Za-z0-9._\-]+):\s+command not found",
        "(?i)(?:cannot|could not|unable to)\s+find\s+'?([A-Za-z0-9._\-]+)'?(?:\s+in\s+PATH|\s+executable)?",
        "(?i)missing required (?:tool|command|binary):\s*'?([A-Za-z0-9._\-]+)'?",
        "(?i)executable file not found in %?PATH%?:\s*'?([A-Za-z0-9._\-]+)'?"
    )

    foreach ($pat in $patterns) {
        if ($combined -match $pat) {
            $candidate = $Matches[1].Trim()
            if ($candidate -match '\.exe$') {
                $candidate = $candidate.Substring(0, $candidate.Length - 4)
            }
            if ($candidate -match '^[A-Za-z0-9][A-Za-z0-9._\-]{0,40}$') {
                return $candidate
            }
        }
    }
    return $null
}

function Invoke-ToolFaultVerifyCommand {
    param(
        [Parameter(Mandatory)][psobject]$Tool,
        [Parameter(Mandatory)][string]$BinaryPath,
        [Parameter(Mandatory)][string]$PlannedArch,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo)
    )

    if (-not (Test-Path -LiteralPath $BinaryPath -PathType Leaf)) {
        return [pscustomobject]@{
            Passed          = $false
            BinaryExists    = $false
            BinArch         = $null
            ArchMatched     = $false
            Runtime         = $null
            VerifyRan       = $false
            VerifyExitCode  = -1
            ToolVersion     = $null
            Output          = ''
            Error           = "Binary not found at '$BinaryPath'."
        }
    }

    $archInfo = Get-ToolFaultBinaryArchitecture -Path $BinaryPath
    $archMatched = Test-ToolFaultBinaryArchMatch -BinaryArchInfo $archInfo -PlannedArch $PlannedArch -Platform $Platform

    if (-not $archMatched) {
        return [pscustomobject]@{
            Passed         = $false
            BinaryExists   = $true
            BinArch        = $archInfo.Architecture
            ArchMatched    = $false
            Runtime        = $archInfo.Runtime
            VerifyRan      = $false
            VerifyExitCode = -1
            ToolVersion    = $null
            Output         = ''
            Error          = "Binary architecture mismatch: planned '$PlannedArch', landed '$($archInfo.Architecture)'."
        }
    }

    $verify = $Tool.verify
    $verifyType = if ($null -ne $verify -and $verify.type) { [string]$verify.type } else { 'exists' }

    if ($verifyType -eq 'exists') {
        return [pscustomobject]@{
            Passed         = $true
            BinaryExists   = $true
            BinArch        = $archInfo.Architecture
            ArchMatched    = $true
            Runtime        = $archInfo.Runtime
            VerifyRan      = $false
            VerifyExitCode = 0
            ToolVersion    = $null
            Output         = ''
            Error          = $null
        }
    }

    # type == 'run'
    $vArgs = if ($null -ne $verify -and $null -ne $verify.args) { @($verify.args) } else { @('--version') }
    $verifyPath = $BinaryPath
    if ($null -ne $verify -and $verify.command) {
        $vCmd = [string]$verify.command
        $binBase = [System.IO.Path]::GetFileNameWithoutExtension($BinaryPath)
        if (-not $vCmd.Equals($binBase, [System.StringComparison]::OrdinalIgnoreCase)) {
            $sibling = Test-ToolFaultExecutableFile -Directory (Split-Path -Parent $BinaryPath) -CommandName $vCmd
            if ($sibling) { $verifyPath = $sibling }
        }
    }

    $procRes = Invoke-ToolFaultProcess -FilePath $verifyPath -Arguments $vArgs
    $combinedOut = ("$($procRes.StdOut)`n$($procRes.StdErr)").Trim()
    $toolVer = $null
    if ($combinedOut -match '(?i)v?(\d+\.\d+(?:\.\d+)?(?:[\-\+][A-Za-z0-9\.]+)?)') {
        $toolVer = $Matches[1]
    }

    $passed = ($procRes.ExitCode -eq 0)
    return [pscustomobject]@{
        Passed         = $passed
        BinaryExists   = $true
        BinArch        = $archInfo.Architecture
        ArchMatched    = $true
        Runtime        = $archInfo.Runtime
        VerifyRan      = $true
        VerifyExitCode = $procRes.ExitCode
        ToolVersion    = $toolVer
        Output         = $combinedOut
        Error          = if ($passed) { $null } else { "Verify command exited with code $($procRes.ExitCode): $combinedOut" }
    }
}
