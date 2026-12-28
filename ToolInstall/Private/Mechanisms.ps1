# Package manager command builders, runners, elevation helpers, URL hash verification, and stderr dependency detection.

function Resolve-TIMechanismExecutable {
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

function Test-TIWindowsSudoEnabled {
    # True only when Windows sudo is enabled in inline mode, the one mode whose output returns to the caller.
    # HKLM\...\Sudo\Enabled: 1 = new window, 2 = input disabled, 3 = inline.
    if (-not $IsWindows) { return $false }
    try {
        $mode = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Sudo' -Name Enabled -ErrorAction Stop).Enabled
        return ([int]$mode -eq 3)
    } catch {
        Write-TIFallback 'Windows sudo is not set up here' 'the administrator prompt of Windows' $_
        return $false
    }
}

function Test-TIProtectedPath {
    # True when the file sits in a folder only administrators can modify, so running it elevated
    # cannot be hijacked by a non-elevated process replacing the file.
    param([Parameter(Mandatory)][string]$Path)

    if (-not $IsWindows) { return $true }
    try { $full = [System.IO.Path]::GetFullPath($Path) } catch { Write-TIFallback "'$Path' is not a valid path" 'treating it as a folder that others can change' $_; return $false }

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

function Resolve-TIElevationTarget {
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
            Write-TIFallback "Could not resolve app alias '$full'" 'the path of the alias itself' $_
        }
    }
    return $full
}

function New-TIElevatedChildCommand {
    # Builds the -EncodedCommand for the elevated child. The child runs exactly one executable with exactly the
    # given arguments, then sends exit code and output back over a named pipe. Nothing is read from disk.
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$PipeName
    )

    $spec = @{ FilePath = $FilePath; CommandLine = (ConvertTo-TICommandLine -Arguments $Arguments); Pipe = $PipeName } | ConvertTo-Json -Compress
    $specB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($spec))

    $child = @'
$ErrorActionPreference = 'Stop'
$spec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__SPEC__')) | ConvertFrom-Json
$pipe = [IO.Pipes.NamedPipeClientStream]::new('.', [string]$spec.Pipe, [IO.Pipes.PipeDirection]::Out)
$w = $null
try { $pipe.Connect(10000); $w = [IO.StreamWriter]::new($pipe); $w.AutoFlush = $true } catch { $w = $null }
function Send($o) { if ($null -ne $w) { try { $w.WriteLine(($o | ConvertTo-Json -Compress)) } catch { [Console]::Error.WriteLine("ToolInstall: the window that started this no longer listens. $($_.Exception.Message)") } } }
$code = -1
try {
    $psi = [Diagnostics.ProcessStartInfo]::new([string]$spec.FilePath)
    $psi.Arguments = [string]$spec.CommandLine
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    $readers = @{ o = $p.StandardOutput; e = $p.StandardError }
    $tasks = @{ o = $readers.o.ReadLineAsync(); e = $readers.e.ReadLineAsync() }
    while ($tasks.Count -gt 0) {
        $null = [Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($tasks.Values), 500)
        foreach ($k in @($tasks.Keys)) {
            while ($tasks.ContainsKey($k) -and $tasks[$k].IsCompleted) {
                $line = $tasks[$k].Result
                if ($null -eq $line) { $tasks.Remove($k); break }
                Send @{ s = $k; l = $line }
                $tasks[$k] = $readers[$k].ReadLineAsync()
            }
        }
    }
    $p.WaitForExit()
    $code = $p.ExitCode
} catch {
    Send @{ s = 'e'; l = $_.Exception.Message }
}
Send @{ exit = $code }
if ($null -ne $w) { $w.Dispose() }
$pipe.Dispose()
exit $code
'@
    $child = $child.Replace('__SPEC__', $specB64)
    return [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($child))
}

function Start-TIElevatedProcess {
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
    Set-TIProcessArguments -StartInfo $psi -Arguments $ArgumentList
    $psi.UseShellExecute = $true
    $psi.Verb = 'runas'
    if ($Hidden) { $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden }
    return [System.Diagnostics.Process]::Start($psi)
}

function Test-TIUacCancel {
    param([System.Exception]$Exception)
    for ($e = $Exception; $null -ne $e; $e = $e.InnerException) {
        if ($e -is [System.ComponentModel.Win32Exception] -and $e.NativeErrorCode -eq 1223) { return $true }
    }
    return $false
}

function Format-TIProgressLine {
    # A package manager's output line, made fit for a progress bar: no escape sequences, no control
    # characters, no spinner frames, at most 90 characters.
    param([string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line)) { return $null }
    $clean = [regex]::Replace($Line, '\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07', '')
    $clean = [regex]::Replace($clean, '[\x00-\x1f\x7f]', ' ').Trim()
    if ($clean.Length -lt 3 -or $clean -match '^[\-\\|/\s]+$') { return $null }
    if ($clean.Length -gt 90) { $clean = $clean.Substring(0, 87) + '...' }
    return $clean
}

function Write-TIInstallProgress {
    # One progress record for an install step: '[2/3] TypeScript (npm typescript) 0:12 - <latest line>'.
    param([hashtable]$Progress, [string]$Line, [TimeSpan]$Elapsed, [switch]$Completed)
    if ($null -eq $Progress -or [string]::IsNullOrWhiteSpace($Progress.Activity)) { return }
    $id = if ($Progress.Id) { [int]$Progress.Id } else { 7171 }
    if ($Completed) {
        Write-Progress -Id $id -Activity $Progress.Activity -Completed
        return
    }
    $time = '{0}:{1:00}' -f [int][Math]::Floor($Elapsed.TotalMinutes), $Elapsed.Seconds
    $status = "$($Progress.Status) $time"
    if ($Line) { $status += " - $Line" }
    $percent = if ($null -ne $Progress.Percent) { [int]$Progress.Percent } else { -1 }
    Write-Progress -Id $id -Activity $Progress.Activity -Status $status -PercentComplete $percent
}

function Receive-TIProcessOutput {
    # Reads a started process's stdout and stderr as lines arrive, keeps all of it, and updates the progress
    # bar with the latest line about four times a second. Returns @{ StdOut; StdErr } after the process exits.
    param([Parameter(Mandatory)][System.Diagnostics.Process]$Process, [hashtable]$Progress)

    $buffers = @{ o = [System.Text.StringBuilder]::new(); e = [System.Text.StringBuilder]::new() }
    $readers = @{ o = $Process.StandardOutput; e = $Process.StandardError }
    $tasks = @{ o = $readers.o.ReadLineAsync(); e = $readers.e.ReadLineAsync() }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $last = $null
    $nextUpdate = 0
    while ($tasks.Count -gt 0) {
        $null = [System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]@($tasks.Values), 250)
        foreach ($k in @($tasks.Keys)) {
            while ($tasks.ContainsKey($k) -and $tasks[$k].IsCompleted) {
                $line = $tasks[$k].Result
                if ($null -eq $line) { $tasks.Remove($k); break }
                $null = $buffers[$k].AppendLine($line)
                $shown = Format-TIProgressLine -Line $line
                if ($shown) { $last = $shown }
                $tasks[$k] = $readers[$k].ReadLineAsync()
            }
        }
        if ($null -ne $Progress -and $sw.ElapsedMilliseconds -ge $nextUpdate) {
            Write-TIInstallProgress -Progress $Progress -Line $last -Elapsed $sw.Elapsed
            $nextUpdate = $sw.ElapsedMilliseconds + 250
        }
    }
    $Process.WaitForExit()
    if ($null -ne $Progress) { Write-TIInstallProgress -Progress $Progress -Completed }
    return [pscustomobject]@{ StdOut = $buffers.o.ToString(); StdErr = $buffers.e.ToString() }
}

function Invoke-TIElevatedCaptured {
    # Runs one command elevated through UAC and captures its exit code and output via a named pipe.
    # Returns $null when this PowerShell cannot be used as the elevated host (it is not in a protected folder).
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [hashtable]$Progress
    )

    $hostExe = Get-TIHostPath
    if ([string]::IsNullOrWhiteSpace($hostExe) -or -not (Test-TIProtectedPath -Path $hostExe)) {
        Write-TIFallback "'$hostExe' is in a folder that a normal user can change, so it will not run as administrator" 'running the package manager without capturing its output'
        return $null
    }

    $pipeName = 'toolinstall-' + [Guid]::NewGuid().ToString('N')
    $server = New-TIPipeServer -Name $pipeName
    try {
        $encoded = New-TIElevatedChildCommand -FilePath $FilePath -Arguments $Arguments -PipeName $pipeName
        $proc = Start-TIElevatedProcess -FilePath $hostExe -ArgumentList @('-NoProfile', '-NonInteractive', '-NoLogo', '-WindowStyle', 'Hidden', '-EncodedCommand', $encoded) -Hidden

        $connect = $server.WaitForConnectionAsync()
        while (-not $connect.IsCompleted -and -not $proc.HasExited) {
            $null = $connect.Wait(200)
        }
        # The child connects just before it exits; give a finished child a moment to reach the pipe.
        if (-not $connect.IsCompleted) { $null = $connect.Wait(2000) }

        # The child streams one JSON line per output line ({s, l}) and a final {exit}.
        $out = [System.Text.StringBuilder]::new(); $err = [System.Text.StringBuilder]::new()
        $exitCode = $null; $last = $null
        $sw = [System.Diagnostics.Stopwatch]::StartNew(); $nextUpdate = 0
        if ($connect.IsCompleted -and -not $connect.IsFaulted) {
            $reader = [System.IO.StreamReader]::new($server)
            $task = $reader.ReadLineAsync()
            while ($true) {
                if ($task.Wait(250)) {
                    $line = $task.Result
                    if ($null -eq $line) { break }
                    try { $msg = $line | ConvertFrom-Json -ErrorAction Stop } catch { Write-TIFallback 'Could not read a line from the elevated process' 'the other lines' $_; $msg = $null }
                    if ($null -ne $msg) {
                        if ($null -ne $msg.PSObject.Properties['exit']) { $exitCode = [int]$msg.exit }
                        elseif ($msg.s -eq 'o') { $null = $out.AppendLine([string]$msg.l) }
                        else { $null = $err.AppendLine([string]$msg.l) }
                        if ($null -ne $msg.PSObject.Properties['l']) {
                            $shown = Format-TIProgressLine -Line ([string]$msg.l)
                            if ($shown) { $last = $shown }
                        }
                    }
                    $task = $reader.ReadLineAsync()
                }
                if ($null -ne $Progress -and $sw.ElapsedMilliseconds -ge $nextUpdate) {
                    Write-TIInstallProgress -Progress $Progress -Line $last -Elapsed $sw.Elapsed
                    $nextUpdate = $sw.ElapsedMilliseconds + 250
                }
            }
        }
        $proc.WaitForExit()
        if ($null -ne $Progress) { Write-TIInstallProgress -Progress $Progress -Completed }

        if ($null -ne $exitCode) {
            return [pscustomobject]@{ ExitCode = $exitCode; StdOut = $out.ToString(); StdErr = $err.ToString(); Elevated = $true; Cancelled = $false }
        }
        return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = $out.ToString(); StdErr = 'Elevated step returned no output.'; Elevated = $true; Cancelled = $false }
    } finally {
        $server.Dispose()
    }
}

function Get-TIElevationRequirement {
    param(
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][string]$Scope,
        [psobject]$Platform = (Get-TIPlatformInfo)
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
            $method = if (Test-TIWindowsSudoEnabled) { 'sudo' } else { 'RunAs' }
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

function Get-TIWingetBootstrapScript {
    # Adds winget to a Windows that lacks it (Windows Sandbox, Server, LTSC) the way Microsoft documents.
    # It runs elevated, so the module is installed to and loaded from Program Files only: a copy in the
    # user's own module folder could have been planted there by a program without administrator rights.
    return @'
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
try {
    if ($PSVersionTable.PSVersion.Major -lt 6 -and [int][Net.ServicePointManager]::SecurityProtocol -ne 0) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
    $find = {
        Get-Module -ListAvailable -Name Microsoft.WinGet.Client |
            Where-Object { $_.ModuleBase.StartsWith($env:ProgramFiles + "\", [StringComparison]::OrdinalIgnoreCase) } |
            Sort-Object Version -Descending | Select-Object -First 1
    }
    $module = & $find
    if (-not $module) {
        "Installing the Microsoft.WinGet.Client module"
        if (Get-Command Install-PSResource -ErrorAction Ignore) {
            Install-PSResource -Name Microsoft.WinGet.Client -Repository PSGallery -Scope AllUsers -TrustRepository -Quiet
        } else {
            $null = Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Scope AllUsers -Force
            Install-Module -Name Microsoft.WinGet.Client -Repository PSGallery -Scope AllUsers -Force
        }
        $module = & $find
        if (-not $module) { throw "Microsoft.WinGet.Client was installed but could not be found." }
    }
    Import-Module (Join-Path $module.ModuleBase "Microsoft.WinGet.Client.psd1")
    "Installing winget"
    $why = $null
    try {
        Repair-WinGetPackageManager -AllUsers
    } catch {
        # When App Installer is here but not registered, this looks on GitHub for the release that matches it, and
        # fails with "Not Found" for a version that was never released there. The latest release always exists.
        "The first attempt failed: $($_.Exception.Message)"
        "Trying the latest version of winget"
        try { Repair-WinGetPackageManager -AllUsers -Latest } catch { $why = $_.Exception.Message; "That failed too: $why" }
    }
    $alias = Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps\winget.exe"
    for ($i = 0; $i -lt 30 -and -not (Test-Path -LiteralPath $alias); $i++) {
        if ($i -eq 5) {
            "Registering winget for this user"
            try { Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe } catch { "$_" }
        }
        Start-Sleep -Seconds 1
    }
    if (-not (Test-Path -LiteralPath $alias)) { throw $(if ($why) { $why } else { "winget was installed, but its command did not appear for this user." }) }
    "winget is ready"
    exit 0
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
'@
}

function Get-TIInstallCommandSpec {
    param(
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][string]$Scope,
        [string]$Arch,
        [psobject]$Platform = (Get-TIPlatformInfo)
    )

    $mech = [string]$Recipe.mechanism
    $pkg = [string]$Recipe.package
    $src = if ($Recipe.PSObject.Properties['source'] -and $Recipe.source) { [string]$Recipe.source } else { $null }
    $declaredScopes = @($Recipe.scopes)
    $elev = Get-TIElevationRequirement -Recipe $Recipe -Scope $Scope -Platform $Platform

    $filePath = $null
    $cmdArgList = [System.Collections.Generic.List[string]]::new()

    switch ($mech) {
        'preinstalled' {
            $filePath = $null
        }
        'winget' {
            $filePath = Resolve-TIMechanismExecutable 'winget'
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
            } elseif ($Scope -eq 'AllUsers' -and $declaredScopes.Count -eq 0 -and $Recipe.PSObject.Properties['installerTypes'] -and
                @($Recipe.installerTypes).Count -gt 0 -and @(@($Recipe.installerTypes) -notmatch '^(zip/)?portable$').Count -eq 0) {
                # Portable packages declare no scope and winget then installs them per user, which it refuses to do
                # from an administrator terminal. winget accepts --scope for them whatever the manifest says.
                $cmdArgList.Add('--scope'); $cmdArgList.Add('machine')
            }
            if (-not [string]::IsNullOrWhiteSpace($Arch) -and $Arch -notin @('any', 'neutral')) {
                $cmdArgList.Add('--architecture'); $cmdArgList.Add($Arch)
            }
            $cmdArgList.Add('--accept-package-agreements')
            $cmdArgList.Add('--accept-source-agreements')
        }
        'scoop' {
            $filePath = Resolve-TIMechanismExecutable 'scoop'
            $cmdArgList.Add('install')
            if ($Scope -eq 'AllUsers') { $cmdArgList.Add('--global') }
            $cmdArgList.Add($pkg)
        }
        'brew' {
            $filePath = Resolve-TIMechanismExecutable 'brew'
            $cmdArgList.Add('install')
            if ($Recipe.PSObject.Properties['installerTypes'] -and (@($Recipe.installerTypes) -contains 'cask')) {
                $cmdArgList.Add('--cask')
            }
            $cmdArgList.Add($pkg)
        }
        'apt' {
            $filePath = Resolve-TIMechanismExecutable 'apt-get'
            $cmdArgList.Add('install'); $cmdArgList.Add('-y'); $cmdArgList.Add($pkg)
        }
        'dnf' {
            $filePath = Resolve-TIMechanismExecutable 'dnf'
            $cmdArgList.Add('install'); $cmdArgList.Add('-y'); $cmdArgList.Add($pkg)
        }
        'pacman' {
            $filePath = Resolve-TIMechanismExecutable 'pacman'
            $cmdArgList.Add('-S'); $cmdArgList.Add('--noconfirm'); $cmdArgList.Add($pkg)
        }
        'npm' {
            $filePath = Resolve-TIMechanismExecutable 'npm'
            $cmdArgList.Add('install'); $cmdArgList.Add('-g'); $cmdArgList.Add($pkg)
        }
        'uv' {
            $filePath = Resolve-TIMechanismExecutable 'uv'
            $cmdArgList.Add('tool'); $cmdArgList.Add('install')
            if ($Arch -eq 'x64' -and $Platform.OS -eq 'windows' -and $Platform.NativeArch -eq 'arm64') {
                # x64-only packages cannot build under ARM64 Python; they run under emulation with x64 Python.
                $cmdArgList.Add('--python'); $cmdArgList.Add('cpython-3.13-windows-x86_64-none')
            }
            $cmdArgList.Add($pkg)
        }
        'dotnet-tool' {
            $filePath = Resolve-TIMechanismExecutable 'dotnet'
            $cmdArgList.Add('tool'); $cmdArgList.Add('install'); $cmdArgList.Add('--global'); $cmdArgList.Add($pkg)
        }
        'cargo' {
            $filePath = Resolve-TIMechanismExecutable 'cargo'
            $cmdArgList.Add('install'); $cmdArgList.Add($pkg)
        }
        'winget-bootstrap' {
            $filePath = Get-TIHostPath
            $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes((Get-TIWingetBootstrapScript)))
            foreach ($a in '-NoProfile', '-NonInteractive', '-NoLogo', '-OutputFormat', 'Text', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded) { $cmdArgList.Add($a) }
        }
        'url' {
            $filePath = 'url-download'
            $cmdArgList.Add($pkg)
        }
        default {
            throw (New-TIError -Goal "Installing the package '$pkg'" -Problem "The recipe uses '$mech', which this version of ToolInstall does not know." -NextSteps 'Update the module: Update-Module ToolInstall', "See the recipe: Get-TIRecipe | Where-Object { `$_.recipes.package -eq '$pkg' }" -ErrorId UnknownMechanism -Category NotImplemented -TargetObject $mech)
        }
    }

    $argArray = $cmdArgList.ToArray()
    $display = if ($null -eq $filePath) {
        "(preinstalled: $pkg)"
    } elseif ($mech -eq 'winget-bootstrap') {
        'Install-Module Microsoft.WinGet.Client; Repair-WinGetPackageManager -AllUsers'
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

function Get-TIUninstallCommandSpec {
    param(
        [Parameter(Mandatory)][psobject]$Recipe,
        [string]$Scope = 'CurrentUser',
        [psobject]$Platform = (Get-TIPlatformInfo)
    )

    $mech = [string]$Recipe.mechanism
    $pkg = [string]$Recipe.package
    $elev = Get-TIElevationRequirement -Recipe $Recipe -Scope $Scope -Platform $Platform

    $filePath = $null
    $cmdArgList = [System.Collections.Generic.List[string]]::new()

    switch ($mech) {
        'preinstalled' { $filePath = $null }
        'winget' {
            $filePath = Resolve-TIMechanismExecutable 'winget'
            $cmdArgList.Add('uninstall'); $cmdArgList.Add('--id'); $cmdArgList.Add($pkg); $cmdArgList.Add('--exact')
            # Nobody can answer a question here: winget's output is captured.
            $cmdArgList.Add('--silent'); $cmdArgList.Add('--accept-source-agreements'); $cmdArgList.Add('--disable-interactivity')
        }
        'scoop' {
            $filePath = Resolve-TIMechanismExecutable 'scoop'
            $cmdArgList.Add('uninstall')
            if ($Scope -eq 'AllUsers') { $cmdArgList.Add('--global') }
            $cmdArgList.Add($pkg)
        }
        'brew' {
            $filePath = Resolve-TIMechanismExecutable 'brew'
            $cmdArgList.Add('uninstall'); $cmdArgList.Add($pkg)
        }
        'apt' {
            $filePath = Resolve-TIMechanismExecutable 'apt-get'
            $cmdArgList.Add('remove'); $cmdArgList.Add('-y'); $cmdArgList.Add($pkg)
        }
        'dnf' {
            $filePath = Resolve-TIMechanismExecutable 'dnf'
            $cmdArgList.Add('remove'); $cmdArgList.Add('-y'); $cmdArgList.Add($pkg)
        }
        'pacman' {
            $filePath = Resolve-TIMechanismExecutable 'pacman'
            $cmdArgList.Add('-R'); $cmdArgList.Add('--noconfirm'); $cmdArgList.Add($pkg)
        }
        'npm' {
            $filePath = Resolve-TIMechanismExecutable 'npm'
            $cmdArgList.Add('uninstall'); $cmdArgList.Add('-g'); $cmdArgList.Add($pkg)
        }
        'uv' {
            $filePath = Resolve-TIMechanismExecutable 'uv'
            $cmdArgList.Add('tool'); $cmdArgList.Add('uninstall'); $cmdArgList.Add($pkg)
        }
        'dotnet-tool' {
            $filePath = Resolve-TIMechanismExecutable 'dotnet'
            $cmdArgList.Add('tool'); $cmdArgList.Add('uninstall'); $cmdArgList.Add('--global'); $cmdArgList.Add($pkg)
        }
        'cargo' {
            $filePath = Resolve-TIMechanismExecutable 'cargo'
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

function Invoke-TIProcess {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [switch]$Elevate,
        [string]$ElevationMethod = 'none',
        [hashtable]$Progress,
        [switch]$Passthrough
    )

    # Injectable hook for unit/integration testing without hitting real package managers
    if ($null -ne $script:ProcessRunnerOverride) {
        return (& $script:ProcessRunnerOverride $FilePath $Arguments ([bool]$Elevate) $ElevationMethod ([bool]$Passthrough))
    }

    $plat = Get-TIPlatformInfo
    $actuallyElevated = [bool]$Elevate -and (-not $plat.IsElevated)

    if ($actuallyElevated) {
        $target = Resolve-TIElevationTarget -FilePath $FilePath
        if (-not (Test-TIProtectedPath -Path $target)) {
            return [pscustomobject]@{
                ExitCode  = -1
                StdOut    = ''
                StdErr    = "ToolInstall will not run '$target' elevated: it is in a folder a non-administrator can modify."
                Elevated  = $false
                Cancelled = $false
                Refused   = $true
            }
        }

        try {
            if ($ElevationMethod -eq 'sudo') {
                $sudoExe = Resolve-TIMechanismExecutable 'sudo'
                $psi = [System.Diagnostics.ProcessStartInfo]::new()
                $psi.FileName = $sudoExe
                Set-TIProcessArguments -StartInfo $psi -Arguments (@($target) + @($Arguments))
                $psi.UseShellExecute = $false
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $proc = [System.Diagnostics.Process]::Start($psi)
                $got = Receive-TIProcessOutput -Process $proc -Progress $Progress
                return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = $got.StdOut; StdErr = $got.StdErr; Elevated = $true; Cancelled = $false }
            }

            # Windows UAC: run only the exact package manager command, with output captured over a pipe.
            $captured = Invoke-TIElevatedCaptured -FilePath $target -Arguments $Arguments -Progress $Progress
            if ($null -ne $captured) { return $captured }

            # Fallback when this PowerShell cannot host the elevated child: run the command itself, exit code only.
            $proc = Start-TIElevatedProcess -FilePath $target -ArgumentList $Arguments
            $proc.WaitForExit()
            return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = ''; StdErr = ''; Elevated = $true; Cancelled = $false }
        } catch {
            if (Test-TIUacCancel -Exception $_.Exception) {
                return [pscustomobject]@{ ExitCode = 1223; StdOut = ''; StdErr = 'The elevation prompt was declined.'; Elevated = $false; Cancelled = $true }
            }
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = "Elevated step could not start: $($_.Exception.Message)"; Elevated = $false; Cancelled = $false; NotStarted = $true }
        }
    }

    # Passthrough: the package manager keeps the terminal for stdout, so it draws its own progress bar.
    # stderr is still teed and kept, for missing-dependency detection.
    if ($Passthrough) {
        try {
            $tee = Invoke-TITeeProcess -FilePath $FilePath -Arguments $Arguments
            return [pscustomobject]@{ ExitCode = $tee.ExitCode; StdOut = ''; StdErr = $tee.StdErrTail; Elevated = $plat.IsElevated }
        } catch {
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = $_.Exception.Message; Elevated = $false; NotStarted = $true }
        }
    }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    Set-TIProcessArguments -StartInfo $psi -Arguments $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $got = Receive-TIProcessOutput -Process $proc -Progress $Progress
        return [pscustomobject]@{
            ExitCode = $proc.ExitCode
            StdOut   = $got.StdOut
            StdErr   = $got.StdErr
            Elevated = $plat.IsElevated
        }
    } catch {
        return [pscustomobject]@{
            ExitCode = -1
            StdOut   = ''
            StdErr   = $_.Exception.Message
            Elevated = $false
            NotStarted = $true
        }
    }
}

function Invoke-TIUrlInstall {
    param(
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][string]$ResolverSource
    )

    if ($ResolverSource -ne 'Shipped') {
        throw (New-TIError -Goal "Installing from '$($Recipe.package)'" -Problem "The recipe downloads a file directly and comes from the '$ResolverSource' source. That is allowed only for the catalog of the project." -NextSteps 'Install the tool from its own website', "Remove the recipe from '$(Get-TILearnedCatalogPath)' if you did not add it" -ErrorId UrlNotAllowed -Category SecurityError -TargetObject $Recipe.package)
    }
    $expectedHash = if ($Recipe.PSObject.Properties['sha256']) { [string]$Recipe.sha256 } else { $null }
    if ([string]::IsNullOrWhiteSpace($expectedHash)) {
        throw (New-TIError -Goal "Installing from '$($Recipe.package)'" -Problem 'The recipe has no SHA-256 hash, so the download could not be checked.' -NextSteps 'Get the newest catalog, which may have it: Update-TICatalog', 'Install the tool from its own website' -ErrorId MissingHash -Category SecurityError -TargetObject $Recipe.package)
    }

    $uri = [string]$Recipe.package
    if ($uri -notmatch '^https://') {
        throw (New-TIError -Goal "Installing from '$uri'" -Problem 'The address does not start with https://, so others could change the file on its way.' -NextSteps 'Get the newest catalog, which may have a safe address: Update-TICatalog', 'Install the tool from its own website' -ErrorId NotHttps -Category SecurityError -TargetObject $uri)
    }

    $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("toolinstall-url-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
    try {
        $fileName = [System.IO.Path]::GetFileName(([Uri]$uri).AbsolutePath)
        if ([string]::IsNullOrWhiteSpace($fileName)) { $fileName = 'installer.ps1' }
        $dest = Join-Path $tmpDir $fileName

        try { Save-TIWebFile -Uri $uri -OutFile $dest }
        catch { throw (New-TIError -Goal "Downloading '$uri'" -Problem (Get-TIErrorProblem $_) -NextSteps "Check that this PC can reach $(([Uri]$uri).Host): Test-NetConnection $(([Uri]$uri).Host) -Port 443", 'Get the newest catalog, which may have a new address: Update-TICatalog' -ErrorRecord $_ -ErrorId DownloadFailed -Category ConnectionError -TargetObject $uri) }
        $actualHash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
        if (-not $actualHash.Equals($expectedHash.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
            throw (New-TIError -Goal "Installing from '$uri'" -Problem "The downloaded file is not the one that was reviewed. Expected SHA-256 $expectedHash, got $actualHash. Nothing was run." -NextSteps 'Get the newest catalog, which may have the new file: Update-TICatalog', 'Do not run the file by hand until its publisher explains the change' -ErrorId HashMismatch -Category SecurityError -TargetObject $uri)
        }

        $ext = [System.IO.Path]::GetExtension($dest).ToLowerInvariant()
        if ($ext -eq '.ps1') {
            $hostExe = Get-TIHostPath
            return (Invoke-TIProcess -FilePath $hostExe -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $dest))
        } elseif ($ext -eq '.sh') {
            return (Invoke-TIProcess -FilePath '/bin/sh' -Arguments @($dest))
        } else {
            return (Invoke-TIProcess -FilePath $dest -Arguments @())
        }
    } finally {
        Remove-TITempItem $tmpDir
    }
}

function Find-TIMissingDependencyFromStderr {
    param(
        [string]$StdErr,
        [string]$StdOut = ''
    )

    $combined = "$StdErr`n$StdOut"
    if ([string]::IsNullOrWhiteSpace($combined)) { return $null }

    $patterns = @(
        "(?i)'([A-Za-z0-9._\-]+)'\s+is not recognized as an? (?:internal or external command|name of a cmdlet)",
        "(?i)([A-Za-z0-9._\-]+):\s+command not found",
        # Quotes or a PATH/executable suffix are required: "cannot find the file specified" names no tool.
        "(?i)(?:cannot|could not|unable to)\s+find\s+'([A-Za-z0-9._\-]+)'",
        "(?i)(?:cannot|could not|unable to)\s+find\s+([A-Za-z0-9._\-]+)\s+(?:in\s+%?PATH%?|executable)",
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

function Invoke-TIVerifyCommand {
    param(
        [Parameter(Mandatory)][psobject]$Tool,
        [Parameter(Mandatory)][string]$BinaryPath,
        [Parameter(Mandatory)][string]$PlannedArch,
        [psobject]$Platform = (Get-TIPlatformInfo)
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

    # uv writes a launcher for its own architecture, whatever Python runs the tool.
    $mechs = @($Tool.recipes | Where-Object { $_ } | ForEach-Object { [string]$_.mechanism } | Select-Object -Unique)
    if ($mechs.Count -eq 1 -and $mechs[0] -eq 'uv') { $PlannedArch = 'any' }
    # winget gives the architecture of the installer. A 32-bit installer often holds a 64-bit program (smartmontools,
    # tesseract), so after one of those any program that this PC can run is right.
    if ($mechs.Count -eq 1 -and $mechs[0] -eq 'winget' -and $PlannedArch -eq 'x86') { $PlannedArch = 'any' }

    $archInfo = Get-TIBinaryArchitecture -Path $BinaryPath
    $archMatched = Test-TIBinaryArchMatch -BinaryArchInfo $archInfo -PlannedArch $PlannedArch -Platform $Platform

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
            $sibling = Test-TIExecutableFile -Directory (Split-Path -Parent $BinaryPath) -CommandName $vCmd
            if ($sibling) { $verifyPath = $sibling }
        }
    }

    $procRes = Invoke-TIProcess -FilePath $verifyPath -Arguments $vArgs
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

function Test-TIInstallPassthrough {
    # True when a package manager may own the terminal for its own progress bar: a person is at an
    # interactive console and stdout is not redirected.
    if ($null -ne $script:InstallPassthroughOverride) { return [bool]$script:InstallPassthroughOverride }
    if (-not (Test-TIInteractive)) { return $false }
    try { return (-not [Console]::IsOutputRedirected) } catch { Write-TIFallback 'Could not tell whether the output is redirected' 'the progress bar of ToolInstall' $_; return $false }
}
