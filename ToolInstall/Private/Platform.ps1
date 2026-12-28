# Platform detection, OS/architecture fit, elevation checks, and binary header inspection.

function Initialize-TINativeMethods {
    if (-not $IsWindows) { return }
    if ('ToolInstall.NativeMethods' -as [type]) { return }

    $code = @(
        'using System;'
        'using System.Runtime.InteropServices;'
        'namespace ToolInstall {'
        '  public static class NativeMethods {'
        '    public const uint HWND_BROADCAST = 0xffff;'
        '    public const uint WM_SETTINGCHANGE = 0x001A;'
        '    public const uint SMTO_ABORTIFHUNG = 0x0002;'
        '    [DllImport("kernel32.dll", SetLastError = true)]'
        '    public static extern IntPtr GetCurrentProcess();'
        '    [DllImport("kernel32.dll", SetLastError = true)]'
        '    [return: MarshalAs(UnmanagedType.Bool)]'
        '    public static extern bool IsWow64Process2(IntPtr hProcess, out ushort pProcessMachine, out ushort pNativeMachine);'
        '    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]'
        '    public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);'
        '    public static ushort GetNativeMachine() {'
        '      ushort pm, nm;'
        '      if (IsWow64Process2(GetCurrentProcess(), out pm, out nm)) return nm;'
        '      return 0;'
        '    }'
        '    public static bool BroadcastEnvironmentChange() {'
        '      UIntPtr result;'
        '      IntPtr ret = SendMessageTimeout(new IntPtr(HWND_BROADCAST), WM_SETTINGCHANGE, UIntPtr.Zero, "Environment", SMTO_ABORTIFHUNG, 5000, out result);'
        '      return ret != IntPtr.Zero;'
        '    }'
        '  }'
        '}'
    ) -join "`n"

    try {
        Add-Type -TypeDefinition $code -ErrorAction Stop
    } catch {
        Write-TIFallback 'NativeMethods Add-Type failed' 'the processor type that .NET reports' $_
    }
}

function ConvertFrom-TIArchitectureEnum {
    param([AllowNull()][object]$Arch)
    if ($null -eq $Arch) {
        # Seen in Windows PowerShell 5.1 on some PCs: .NET gives nothing. Windows sets this for each process.
        $name = [string]$env:PROCESSOR_ARCHITECTURE
        Write-TIFallback '.NET did not give the processor type' "PROCESSOR_ARCHITECTURE, which is '$name'"
        return $(switch ($name) { 'AMD64' { 'x64' } default { $name.ToLowerInvariant() } })
    }
    switch ($Arch) {
        ([System.Runtime.InteropServices.Architecture]::Arm64) { return 'arm64' }
        ([System.Runtime.InteropServices.Architecture]::X64)   { return 'x64' }
        ([System.Runtime.InteropServices.Architecture]::X86)   { return 'x86' }
        ([System.Runtime.InteropServices.Architecture]::Arm)   { return 'arm' }
        default { return $Arch.ToString().ToLowerInvariant() }
    }
}

function ConvertFrom-TIWindowsMachineType {
    param([uint16]$Machine)
    switch ($Machine) {
        0xAA64 { return 'arm64' }
        0x8664 { return 'x64' }
        0x014C { return 'x86' }
        0x01C0 { return 'arm' }
        0x01C4 { return 'arm' }
        default { return $null }
    }
}

function Get-TIElevationType {
    # Elevated: running elevated. Limited: an administrator with a filtered UAC token; elevating is one click.
    # Standard: a standard user; elevating needs an administrator's credentials. Unknown: could not tell.
    if ($null -ne $script:ElevationTypeOverride) { return [string]$script:ElevationTypeOverride }
    if ($null -ne $script:CachedElevationType) { return $script:CachedElevationType }
    $script:CachedElevationType = Get-TIElevationTypeUncached
    return $script:CachedElevationType
}

function Get-TIElevationTypeUncached {
    if (-not $IsWindows) {
        if (Test-TIElevated) { return 'Elevated' }
        return 'Unknown'
    }
    if (Test-TIElevated) { return 'Elevated' }

    if (-not ('ToolInstall.TokenInfo' -as [type])) {
        $code = @(
            'using System;'
            'using System.Runtime.InteropServices;'
            'namespace ToolInstall {'
            '  public static class TokenInfo {'
            '    [DllImport("advapi32.dll", SetLastError = true)]'
            '    static extern bool OpenProcessToken(IntPtr processHandle, uint desiredAccess, out IntPtr tokenHandle);'
            '    [DllImport("advapi32.dll", SetLastError = true)]'
            '    static extern bool GetTokenInformation(IntPtr tokenHandle, int infoClass, out int info, int infoLength, out int returnLength);'
            '    [DllImport("kernel32.dll")]'
            '    static extern IntPtr GetCurrentProcess();'
            '    [DllImport("kernel32.dll")]'
            '    static extern bool CloseHandle(IntPtr handle);'
            '    // 1 = default (no split token), 2 = full (elevated), 3 = limited (filtered admin), 0 = unknown'
            '    public static int GetElevationType() {'
            '      IntPtr token;'
            '      if (!OpenProcessToken(GetCurrentProcess(), 0x0008, out token)) return 0;'
            '      try { int value, len; return GetTokenInformation(token, 18, out value, 4, out len) ? value : 0; }'
            '      finally { CloseHandle(token); }'
            '    }'
            '  }'
            '}'
        ) -join "`n"
        try { Add-Type -TypeDefinition $code -ErrorAction Stop } catch {
            Write-TIFallback 'TokenInfo Add-Type failed' 'an unknown account type' $_
            return 'Unknown'
        }
    }
    switch ([ToolInstall.TokenInfo]::GetElevationType()) {
        2 { return 'Elevated' }
        3 { return 'Limited' }
        1 { return 'Standard' }   # not elevated and no split token: a standard user (or UAC turned off)
        default { return 'Unknown' }
    }
}

function Test-TIElevated {
    if ($IsWindows) {
        try {
            $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
            $principal = [System.Security.Principal.WindowsPrincipal]::new($identity)
            return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
        } catch {
            Write-TIFallback 'Could not tell whether this is an administrator session' 'a normal session' $_
            return $false
        }
    } else {
        try {
            $uid = & id -u 2>$null
            return ($uid -eq '0')
        } catch {
            Write-TIFallback 'Could not tell whether this is the root user' 'a normal user' $_
            return $false
        }
    }
}

function Get-TIPlatformInfo {
    param([switch]$Refresh)

    if (-not $Refresh -and $null -ne $script:CachedPlatformInfo) {
        return $script:CachedPlatformInfo
    }

    $os = if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' }
    $osArch = ConvertFrom-TIArchitectureEnum ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)
    $procArch = ConvertFrom-TIArchitectureEnum ([System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture)
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        # Under emulation .NET Framework reports the emulated architecture as the OS architecture.
        # The machine environment block in the registry holds the real one.
        $machineArch = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -ErrorAction SilentlyContinue).PROCESSOR_ARCHITECTURE
        switch ($machineArch) {
            'ARM64' { $osArch = 'arm64' }
            'AMD64' { $osArch = 'x64' }
            'x86'   { $osArch = 'x86' }
        }
    }
    $nativeArch = $osArch

    $osVersion = [System.Environment]::OSVersion.Version.ToString()
    $osBuild = [System.Environment]::OSVersion.Version.Build
    $windowsType = $null
    $hasRosetta = $false
    $linuxDistro = $null
    $linuxVersion = $null
    $libcFamily = $null
    $libcVersion = $null

    if ($IsWindows) {
        # RuntimeInformation.OSArchitecture already reports the OS architecture under emulation on .NET 6+.
        # IsWow64Process2 confirms it later, at plan time (Confirm-TINativeArch), not at import:
        # compiling the native helper is the costliest part of a cold import.
        # Windows and Windows Server share build numbers; this says which one it is (Client, Server or Server Core).
        $kind = [Microsoft.Win32.Registry]::GetValue('HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion', 'InstallationType', $null)
        $windowsType = if ($kind -like 'Server*') { 'server' } elseif ($kind -eq 'Client') { 'client' } else { $null }
    } elseif ($IsMacOS) {
        try {
            $ver = (& sw_vers -productVersion 2>$null)
            if ($ver) { $osVersion = $ver.Trim() }
        } catch { Write-TIFallback 'sw_vers did not give the macOS version' 'the version that .NET reports' $_ }
        if ($nativeArch -eq 'arm64') {
            $hasRosetta = (Test-Path '/Library/Apple/usr/share/rosetta/rosetta') -or
                          (Test-Path '/usr/libexec/rosetta/runtime')
        }
    } elseif ($IsLinux) {
        if (Test-Path '/etc/os-release') {
            $lines = Get-Content -Path '/etc/os-release' -ErrorAction SilentlyContinue
            foreach ($line in $lines) {
                if ($line -match '^ID=(.+)$') {
                    $linuxDistro = $Matches[1].Trim('"', "'")
                } elseif ($line -match '^VERSION_ID=(.+)$') {
                    $linuxVersion = $Matches[1].Trim('"', "'")
                }
            }
            if ($linuxVersion) { $osVersion = $linuxVersion }
        }
        try {
            $lddOut = (& ldd --version 2>&1) -join "`n"
            if ($lddOut -match 'musl') {
                $libcFamily = 'musl'
                if ($lddOut -match 'Version\s+([0-9\.]+)') { $libcVersion = $Matches[1] }
            } elseif ($lddOut -match 'GNU|GLIBC|EGLIBC') {
                $libcFamily = 'glibc'
                if ($lddOut -match '([0-9]+\.[0-9]+)\s*$') { $libcVersion = $Matches[1] }
            }
        } catch { Write-TIFallback 'Could not read the version of the C library' 'an unknown C library' $_ }
    }

    $info = [pscustomobject]@{
        PSTypeName   = 'ToolInstall.PlatformInfo'
        OS           = $os
        OSVersion    = $osVersion
        OSBuild      = $osBuild
        WindowsType  = $windowsType
        NativeArch   = $nativeArch
        ProcessArch  = $procArch
        IsElevated   = (Test-TIElevated)
        HasRosetta   = $hasRosetta
        LinuxDistro  = $linuxDistro
        LinuxVersion = $linuxVersion
        LibcFamily   = $libcFamily
        LibcVersion  = $libcVersion
    }

    $script:CachedPlatformInfo = $info
    return $info
}

function Confirm-TINativeArch {
    # Confirms NativeArch with IsWow64Process2 once per session, and corrects the cached platform info.
    param([psobject]$Platform = (Get-TIPlatformInfo))
    if (-not $IsWindows -or $script:NativeArchConfirmed) { return $Platform }
    $script:NativeArchConfirmed = $true
    Initialize-TINativeMethods
    if ('ToolInstall.NativeMethods' -as [type]) {
        try {
            $mapped = ConvertFrom-TIWindowsMachineType -Machine ([ToolInstall.NativeMethods]::GetNativeMachine())
            if ($mapped -and $mapped -ne $Platform.NativeArch) {
                Add-TITrace "IsWow64Process2 corrected NativeArch from $($Platform.NativeArch) to $mapped."
                $Platform.NativeArch = $mapped
            }
        } catch {
            Write-TIFallback 'IsWow64Process2 unavailable, keeping OSArchitecture' 'the processor type that .NET reports' $_
        }
    }
    return $Platform
}

function Get-TIArchPreference {
    param(
        [psobject]$Platform = (Get-TIPlatformInfo)
    )

    $os = $Platform.OS
    $arch = $Platform.NativeArch

    if ($os -eq 'windows') {
        switch ($arch) {
            'arm64' {
                return @(
                    [pscustomobject]@{ Arch = 'arm64'; Emulated = $false; Rank = 0 }
                    [pscustomobject]@{ Arch = 'x64';   Emulated = $true;  Rank = 1 }
                    [pscustomobject]@{ Arch = 'x86';   Emulated = $true;  Rank = 2 }
                )
            }
            'x64' {
                return @(
                    [pscustomobject]@{ Arch = 'x64'; Emulated = $false; Rank = 0 }
                    [pscustomobject]@{ Arch = 'x86'; Emulated = $true;  Rank = 1 }
                )
            }
            default {
                return @(
                    [pscustomobject]@{ Arch = $arch; Emulated = $false; Rank = 0 }
                )
            }
        }
    } elseif ($os -eq 'macos') {
        if ($arch -eq 'arm64') {
            $list = [System.Collections.Generic.List[object]]::new()
            $list.Add([pscustomobject]@{ Arch = 'arm64'; Emulated = $false; Rank = 0 })
            if ($Platform.HasRosetta) {
                $list.Add([pscustomobject]@{ Arch = 'x64'; Emulated = $true; Rank = 1 })
            }
            return $list.ToArray()
        }
        return @(
            [pscustomobject]@{ Arch = $arch; Emulated = $false; Rank = 0 }
        )
    } else {
        return @(
            [pscustomobject]@{ Arch = $arch; Emulated = $false; Rank = 0 }
        )
    }
}

function ConvertTo-TIVersion {
    param([string]$VersionText)
    if ([string]::IsNullOrWhiteSpace($VersionText)) { return $null }
    $clean = $VersionText.Trim()
    if ($clean -match '^(\d+(?:\.\d+){0,3})') {
        $vStr = $Matches[1]
        if ($vStr -notmatch '\.') { $vStr = "$vStr.0" }
        try {
            return [version]::Parse($vStr)
        } catch {
            Write-TIFallback "'$VersionText' is not a version number" 'no version' $_
            return $null
        }
    }
    return $null
}

function Test-TIMinOS {
    param(
        [string]$MinOS,
        [psobject]$Platform = (Get-TIPlatformInfo)
    )
    if ([string]::IsNullOrWhiteSpace($MinOS)) { return $true }

    $minVer = ConvertTo-TIVersion -VersionText $MinOS
    $curVer = ConvertTo-TIVersion -VersionText $Platform.OSVersion
    if ($null -eq $minVer -or $null -eq $curVer) {
        return $true
    }

    $cMaj = [Math]::Max(0, $curVer.Major); $mMaj = [Math]::Max(0, $minVer.Major)
    if ($cMaj -ne $mMaj) { return $cMaj -gt $mMaj }
    $cMin = [Math]::Max(0, $curVer.Minor); $mMin = [Math]::Max(0, $minVer.Minor)
    if ($cMin -ne $mMin) { return $cMin -gt $mMin }
    $cBld = [Math]::Max(0, $curVer.Build); $mBld = [Math]::Max(0, $minVer.Build)
    if ($cBld -ne $mBld) { return $cBld -gt $mBld }
    $cRev = [Math]::Max(0, $curVer.Revision); $mRev = [Math]::Max(0, $minVer.Revision)
    return $cRev -ge $mRev
}

function Test-TIWindowsType {
    # Whether a recipe is for this kind of Windows. No windowsType in the recipe, or an unknown kind, means yes.
    param([Parameter(Mandatory)][psobject]$Recipe, [psobject]$Platform = (Get-TIPlatformInfo))
    $wanted = @(if ($Recipe.PSObject.Properties['windowsType']) { $Recipe.windowsType | Where-Object { $_ } })
    if ($wanted.Count -eq 0 -or $Platform.OS -ne 'windows') { return $true }
    $kind = if ($Platform.PSObject.Properties['WindowsType']) { $Platform.WindowsType } else { $null }
    return (-not $kind -or $kind -in $wanted)
}

function Format-TIWindowsVersion {
    # '10.0.19045.0' -> 'Windows 10 version 22H2 (build 19045)'. The build stays in the text because Windows
    # Server has its own names for the same builds.
    param([Parameter(Mandatory)][string]$Version)
    $v = ConvertTo-TIVersion -VersionText $Version
    if ($null -eq $v) { return "Windows $Version" }
    if ($v.Major -lt 10) {
        $old = @{ '6.1' = 'Windows 7'; '6.2' = 'Windows 8'; '6.3' = 'Windows 8.1' }["$($v.Major).$($v.Minor)"]
        return $(if ($old) { $old } else { "Windows $Version" })
    }
    if ($v.Build -le 0) { return 'Windows 10' }
    $name = @{
        10240 = '10 version 1507'; 10586 = '10 version 1511'; 14393 = '10 version 1607'; 15063 = '10 version 1703'
        16299 = '10 version 1709'; 17134 = '10 version 1803'; 17763 = '10 version 1809'; 18362 = '10 version 1903'
        18363 = '10 version 1909'; 19041 = '10 version 2004'; 19042 = '10 version 20H2'; 19043 = '10 version 21H1'
        19044 = '10 version 21H2'; 19045 = '10 version 22H2'; 22000 = '11 version 21H2'; 22621 = '11 version 22H2'
        22631 = '11 version 23H2'; 26100 = '11 version 24H2'; 26200 = '11 version 25H2'
    }[$v.Build]
    if ($name) { return "Windows $name (build $($v.Build))" }
    return "Windows build $($v.Build)"
}

function Resolve-TILauncherTarget {
    param(
        [Parameter(Mandatory)][string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{
            OriginalPath = $Path
            TargetPath   = $Path
            IsLauncher   = $false
            IsScript     = $false
            Runtime      = $null
        }
    }

    $current = (Resolve-Path -LiteralPath $Path).Path
    $isLauncher = $false
    $isScript = $false
    $runtime = $null

    for ($hop = 0; $hop -lt 8; $hop++) {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if ($null -eq $item) { break }
        $target = Get-TILinkTarget -Item $item
        if ($target) {
            $isLauncher = $true
            if (-not [System.IO.Path]::IsPathRooted($target)) {
                $target = Join-Path (Split-Path -Parent $current) $target
            }
            if (Test-Path -LiteralPath $target) {
                $current = (Resolve-Path -LiteralPath $target).Path
                continue
            }
        }
        break
    }

    $ext = [System.IO.Path]::GetExtension($current).ToLowerInvariant()
    $dir = Split-Path -Parent $current
    $base = [System.IO.Path]::GetFileNameWithoutExtension($current)

    # Scoop shim: <name>.shim alongside <name>.exe
    if ($ext -eq '.exe') {
        $shimFile = Join-Path $dir "$base.shim"
        if (Test-Path -LiteralPath $shimFile) {
            $shimContent = Get-Content -LiteralPath $shimFile -Encoding utf8 -ErrorAction SilentlyContinue
            foreach ($line in $shimContent) {
                if ($line -match '^\s*path\s*=\s*"?([^"]+)"?\s*$') {
                    $shimTarget = $Matches[1].Trim()
                    if (Test-Path -LiteralPath $shimTarget) {
                        $isLauncher = $true
                        $current = (Resolve-Path -LiteralPath $shimTarget).Path
                        $ext = [System.IO.Path]::GetExtension($current).ToLowerInvariant()
                        break
                    }
                }
            }
        }
    }

    # Windows .cmd / .bat wrapper (e.g., npm global shims)
    if ($ext -in @('.cmd', '.bat')) {
        $isLauncher = $true
        $text = Get-Content -LiteralPath $current -Raw -ErrorAction SilentlyContinue
        if ($text) {
            if ($text -match '(?i)node\.exe|%_prog%|node_modules\\') {
                $isScript = $true
                $runtime = 'node'
            } elseif ($text -match '(?i)python(\d*)\.exe') {
                $isScript = $true
                $runtime = 'python'
            } elseif ($text -match '(?i)pwsh\.exe|powershell\.exe') {
                $isScript = $true
                $runtime = 'powershell'
            } elseif ($text -match '(?i)"([^"]+\.exe)"') {
                $candidate = $Matches[1] -replace '%~dp0', ($dir + '\')
                if (Test-Path -LiteralPath $candidate) {
                    $current = (Resolve-Path -LiteralPath $candidate).Path
                    $ext = [System.IO.Path]::GetExtension($current).ToLowerInvariant()
                } else {
                    $isScript = $true
                    $runtime = 'cmd'
                }
            } else {
                $isScript = $true
                $runtime = 'cmd'
            }
        }
    } elseif ($ext -in @('.ps1', '.py', '.js', '.mjs', '.cjs', '.sh', '.rb', '.pl')) {
        $isScript = $true
        $runtime = switch ($ext) {
            '.ps1' { 'powershell' }
            '.py'  { 'python' }
            '.js'  { 'node' }
            '.mjs' { 'node' }
            '.cjs' { 'node' }
            '.sh'  { 'sh' }
            '.rb'  { 'ruby' }
            '.pl'  { 'perl' }
        }
    }

    return [pscustomobject]@{
        OriginalPath = $Path
        TargetPath   = $current
        IsLauncher   = $isLauncher
        IsScript     = $isScript
        Runtime      = $runtime
    }
}

function Get-TIBinaryArchitecture {
    param(
        [Parameter(Mandatory)][string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{
            Path          = $Path
            TargetPath    = $Path
            Format        = 'missing'
            Architecture  = $null
            Architectures = @()
            Runtime       = $null
        }
    }

    $resolved = Resolve-TILauncherTarget -Path $Path
    if ($resolved.IsScript) {
        return [pscustomobject]@{
            Path          = $Path
            TargetPath    = $resolved.TargetPath
            Format        = 'script'
            Architecture  = 'script'
            Architectures = @('script')
            Runtime       = $resolved.Runtime
        }
    }

    $target = $resolved.TargetPath
    $bytes = $null
    try {
        $fs = [System.IO.File]::OpenRead($target)
        try {
            $readLen = [int][Math]::Min($fs.Length, 4096)
            $bytes = [byte[]]::new($readLen)
            $null = $fs.Read($bytes, 0, $readLen)
        } finally {
            $fs.Dispose()
        }
    } catch {
        Write-TIFallback "Could not read '$target'" 'the processor type of this PC for a Store app alias, or unknown for another file' $_
        if ($IsWindows -and $target -match '\\WindowsApps\\') {
            $plat = Get-TIPlatformInfo
            return [pscustomobject]@{
                Path          = $Path
                TargetPath    = $target
                Format        = 'appx-alias'
                Architecture  = $plat.NativeArch
                Architectures = @($plat.NativeArch)
                Runtime       = $null
            }
        }
        return [pscustomobject]@{
            Path          = $Path
            TargetPath    = $target
            Format        = 'unreadable'
            Architecture  = $null
            Architectures = @()
            Runtime       = $null
        }
    }

    if ($null -eq $bytes -or $bytes.Length -lt 4) {
        if ($IsWindows -and $target -match '\\WindowsApps\\') {
            $plat = Get-TIPlatformInfo
            return [pscustomobject]@{
                Path          = $Path
                TargetPath    = $target
                Format        = 'appx-alias'
                Architecture  = $plat.NativeArch
                Architectures = @($plat.NativeArch)
                Runtime       = $null
            }
        }
        return [pscustomobject]@{
            Path          = $Path
            TargetPath    = $target
            Format        = 'unknown'
            Architecture  = $null
            Architectures = @()
            Runtime       = $null
        }
    }

    # Check Unix shebang (#!)
    if ($bytes[0] -eq 0x23 -and $bytes[1] -eq 0x21) {
        $firstLine = ([System.Text.Encoding]::ASCII.GetString($bytes, 0, [Math]::Min($bytes.Length, 256)) -split "`r?`n")[0]
        $rt = 'script'
        if ($firstLine -match '(?i)python') { $rt = 'python' }
        elseif ($firstLine -match '(?i)node') { $rt = 'node' }
        elseif ($firstLine -match '(?i)pwsh') { $rt = 'powershell' }
        elseif ($firstLine -match '(?i)bash|sh|zsh') { $rt = 'sh' }
        elseif ($firstLine -match '(?i)ruby') { $rt = 'ruby' }
        elseif ($firstLine -match '(?i)perl') { $rt = 'perl' }
        return [pscustomobject]@{
            Path          = $Path
            TargetPath    = $target
            Format        = 'script'
            Architecture  = 'script'
            Architectures = @('script')
            Runtime       = $rt
        }
    }

    # 1. PE Header: 'M' 'Z'
    if ($bytes[0] -eq 0x4D -and $bytes[1] -eq 0x5A -and $bytes.Length -ge 0x40) {
        $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
        if ($peOffset -gt 0 -and ($peOffset + 6) -le $bytes.Length) {
            if ($bytes[$peOffset] -eq 0x50 -and $bytes[$peOffset + 1] -eq 0x45 -and
                $bytes[$peOffset + 2] -eq 0x00 -and $bytes[$peOffset + 3] -eq 0x00) {
                $machine = [BitConverter]::ToUInt16($bytes, $peOffset + 4)
                $arch = ConvertFrom-TIWindowsMachineType -Machine $machine
                return [pscustomobject]@{
                    Path          = $Path
                    TargetPath    = $target
                    Format        = 'pe'
                    Architecture  = $arch
                    Architectures = @($arch)
                    Runtime       = $null
                }
            }
        }
    }

    # 2. ELF Header: 0x7F 'E' 'L' 'F'
    if ($bytes[0] -eq 0x7F -and $bytes[1] -eq 0x45 -and $bytes[2] -eq 0x4C -and $bytes[3] -eq 0x46 -and $bytes.Length -ge 20) {
        $isLittleEndian = ($bytes[5] -eq 1)
        $eMachine = if ($isLittleEndian) {
            [uint16]($bytes[18] -bor ($bytes[19] -shl 8))
        } else {
            [uint16](($bytes[18] -shl 8) -bor $bytes[19])
        }
        $arch = switch ($eMachine) {
            183 { 'arm64' }
            62  { 'x64' }
            3   { 'x86' }
            40  { 'arm' }
            default { "elf-$eMachine" }
        }
        return [pscustomobject]@{
            Path          = $Path
            TargetPath    = $target
            Format        = 'elf'
            Architecture  = $arch
            Architectures = @($arch)
            Runtime       = $null
        }
    }

    # 3. Mach-O Header (single & Universal Fat binary)
    $magicBE = ([uint32]$bytes[0] -shl 24) -bor ([uint32]$bytes[1] -shl 16) -bor ([uint32]$bytes[2] -shl 8) -bor [uint32]$bytes[3]
    $mapMachOCpu = {
        param([uint32]$cpu)
        switch ($cpu) {
            0x0100000C { 'arm64' }
            0x01000007 { 'x64' }
            0x00000007 { 'x86' }
            0x0000000C { 'arm' }
            default    { "macho-$cpu" }
        }
    }

    if ($magicBE -in @(0xCFFAEDFE, 0xCEFAEDFE) -and $bytes.Length -ge 8) {
        $cpu = [BitConverter]::ToUInt32($bytes, 4)
        $arch = & $mapMachOCpu $cpu
        return [pscustomobject]@{
            Path          = $Path
            TargetPath    = $target
            Format        = 'macho'
            Architecture  = $arch
            Architectures = @($arch)
            Runtime       = $null
        }
    }
    if ($magicBE -in @(0xFEEDFACF, 0xFEEDFACE) -and $bytes.Length -ge 8) {
        $cpu = ([uint32]$bytes[4] -shl 24) -bor ([uint32]$bytes[5] -shl 16) -bor ([uint32]$bytes[6] -shl 8) -bor [uint32]$bytes[7]
        $arch = & $mapMachOCpu $cpu
        return [pscustomobject]@{
            Path          = $Path
            TargetPath    = $target
            Format        = 'macho'
            Architecture  = $arch
            Architectures = @($arch)
            Runtime       = $null
        }
    }
    if ($magicBE -eq 0xCAFEBABE -and $bytes.Length -ge 28) {
        $nfat = ([uint32]$bytes[4] -shl 24) -bor ([uint32]$bytes[5] -shl 16) -bor ([uint32]$bytes[6] -shl 8) -bor [uint32]$bytes[7]
        if ($nfat -ge 1 -and $nfat -le 16) {
            $archs = [System.Collections.Generic.List[string]]::new()
            for ($i = 0; $i -lt $nfat; $i++) {
                $off = 8 + ($i * 20)
                if (($off + 4) -le $bytes.Length) {
                    $cpu = ([uint32]$bytes[$off] -shl 24) -bor ([uint32]$bytes[$off + 1] -shl 16) -bor ([uint32]$bytes[$off + 2] -shl 8) -bor [uint32]$bytes[$off + 3]
                    $a = & $mapMachOCpu $cpu
                    if (-not $archs.Contains($a)) { $archs.Add($a) }
                }
            }
            if ($archs.Count -gt 0) {
                return [pscustomobject]@{
                    Path          = $Path
                    TargetPath    = $target
                    Format        = 'macho-universal'
                    Architecture  = ($archs -join '+')
                    Architectures = $archs.ToArray()
                    Runtime       = $null
                }
            }
        }
    }

    return [pscustomobject]@{
        Path          = $Path
        TargetPath    = $target
        Format        = 'unknown'
        Architecture  = $null
        Architectures = @()
        Runtime       = $null
    }
}

function Test-TIBinaryArchMatch {
    param(
        [psobject]$BinaryArchInfo,
        [string]$PlannedArch,
        [psobject]$Platform = (Get-TIPlatformInfo)
    )

    if ($null -eq $BinaryArchInfo -or [string]::IsNullOrWhiteSpace($BinaryArchInfo.Architecture)) {
        return $false
    }

    $actualList = @($BinaryArchInfo.Architectures)
    if ($actualList.Count -eq 0) { $actualList = @($BinaryArchInfo.Architecture) }

    # Script tools satisfy 'any', 'neutral', 'script'
    if ($BinaryArchInfo.Architecture -eq 'script') {
        return ($PlannedArch -in @('any', 'neutral', 'script'))
    }

    # Recipes declaring 'any' or 'neutral' accept any runnable arch on this platform
    if ($PlannedArch -in @('any', 'neutral')) {
        $prefs = (Get-TIArchPreference -Platform $Platform).Arch
        foreach ($a in $actualList) {
            if ($a -in $prefs -or $a -eq 'script') { return $true }
        }
        return $false
    }

    # Exact match with planned arch (including universal Mach-O binaries containing PlannedArch)
    return ($PlannedArch -in $actualList)
}
