# Differences between Windows PowerShell 5.1 (.NET Framework) and PowerShell 7, kept in one place.

function ConvertTo-TIHashtable {
    # Turns ConvertFrom-Json output into hashtables and plain arrays, at every level.
    param($InputObject)
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $table = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $table[$p.Name] = ConvertTo-TIHashtable $p.Value }
        return $table
    }
    if ($InputObject -is [array]) {
        $items = [object[]]::new($InputObject.Count)
        for ($i = 0; $i -lt $items.Length; $i++) { $items[$i] = ConvertTo-TIHashtable $InputObject[$i] }
        return , $items
    }
    return $InputObject
}

function ConvertFrom-TIJsonHashtable {
    # ConvertFrom-Json -AsHashtable, which Windows PowerShell does not have.
    param([Parameter(Mandatory)][string]$Json)
    if ($PSVersionTable.PSVersion.Major -ge 6) { return ($Json | ConvertFrom-Json -AsHashtable -ErrorAction Stop) }
    $parsed = $Json | ConvertFrom-Json -ErrorAction Stop
    return (ConvertTo-TIHashtable $parsed)
}

function ConvertTo-TICommandLine {
    # Joins arguments into one Windows command line that CommandLineToArgvW splits back into the same
    # arguments. This is the quoting .NET applies to ProcessStartInfo.ArgumentList.
    param([string[]]$Arguments = @())
    $parts = foreach ($a in @($Arguments)) {
        if ($null -eq $a) { continue }
        if ($a.Length -gt 0 -and $a -notmatch '[\s"]') { $a; continue }
        $escaped = [regex]::Replace($a, '(\\*)"', '$1$1\"')
        $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
        '"' + $escaped + '"'
    }
    return (@($parts) -join ' ')
}

function Set-TIProcessArguments {
    param(
        [Parameter(Mandatory)][System.Diagnostics.ProcessStartInfo]$StartInfo,
        [object[]]$Arguments = @()
    )
    $list = @($Arguments | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    if ($null -ne $StartInfo.PSObject.Properties['ArgumentList']) {
        foreach ($a in $list) { $StartInfo.ArgumentList.Add($a) }
    } else {
        $StartInfo.Arguments = ConvertTo-TICommandLine -Arguments $list
    }
}

function Get-TIHostPath {
    # The PowerShell executable to start for a child. In Windows PowerShell the current process can be the
    # ISE, which cannot run commands, so use powershell.exe itself.
    if ($PSVersionTable.PSVersion.Major -lt 6) { return (Join-Path $PSHOME 'powershell.exe') }
    return [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName   # [Environment]::ProcessPath needs PowerShell 7.2
}

function New-TIPipeServer {
    # An inbound pipe that only the current user can open.
    param([Parameter(Mandatory)][string]$Name)
    $in = [System.IO.Pipes.PipeDirection]::In
    $mode = [System.IO.Pipes.PipeTransmissionMode]::Byte
    $async = [System.IO.Pipes.PipeOptions]::Asynchronous
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        return [System.IO.Pipes.NamedPipeServerStream]::new($Name, $in, 1, $mode, ($async -bor [System.IO.Pipes.PipeOptions]::CurrentUserOnly))
    }
    # .NET Framework has no CurrentUserOnly; an access list with one entry does the same.
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $security = [System.IO.Pipes.PipeSecurity]::new()
    $security.AddAccessRule([System.IO.Pipes.PipeAccessRule]::new($user, [System.IO.Pipes.PipeAccessRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow))
    return [System.IO.Pipes.NamedPipeServerStream]::new($Name, $in, 1, $mode, $async, 0, 0, $security)
}

function Get-TILinkTarget {
    # The target of a symbolic link or junction, or $null.
    param([Parameter(Mandatory)][System.IO.FileSystemInfo]$Item)
    if ($null -ne $Item.PSObject.Properties['LinkTarget']) { return $Item.LinkTarget }
    # Windows PowerShell also fills Target for hard links, with the file's other names.
    if ($Item.LinkType -in @('SymbolicLink', 'Junction')) { return [string](@($Item.Target)[0]) }
    return $null
}

function Enable-TITls12 {
    # Older .NET Framework defaults leave TLS 1.2 off. SystemDefault (0) already includes it.
    if ($PSVersionTable.PSVersion.Major -ge 6) { return }
    $current = [System.Net.ServicePointManager]::SecurityProtocol
    if ([int]$current -ne 0) {
        [System.Net.ServicePointManager]::SecurityProtocol = $current -bor [System.Net.SecurityProtocolType]::Tls12
    }
}

function Save-TIWebFile {
    param([Parameter(Mandatory)][string]$Uri, [Parameter(Mandatory)][string]$OutFile, [int]$TimeoutSec = 60, [int]$Tries = 3)
    Enable-TITls12
    $ProgressPreference = 'SilentlyContinue'   # the progress bar slows Windows PowerShell downloads badly
    Invoke-TIWithRetry "Downloading '$Uri'" { Invoke-WebRequest -Uri $Uri -OutFile $OutFile -TimeoutSec $TimeoutSec -UseBasicParsing -ErrorAction Stop } -Tries $Tries
}

function Write-TIUtf8File {
    # UTF-8 without a byte order mark; Set-Content -Encoding utf8 adds one in Windows PowerShell.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    [System.IO.File]::WriteAllText($full, $Text + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

function Read-TIProfileFile {
    # Reads a profile script as lines plus the encoding needed to write it back unchanged. Profiles are the
    # user's own files and, with Windows PowerShell, may be UTF-16, UTF-8 or the ANSI code page.
    param([Parameter(Mandatory)][string]$Path)
    $encoding = [System.Text.UTF8Encoding]::new($false)
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{ Lines = @(); Encoding = $encoding } }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $skip = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $encoding = [System.Text.UTF8Encoding]::new($true); $skip = 3
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        $encoding = [System.Text.UnicodeEncoding]::new($false, $true); $skip = 2
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        $encoding = [System.Text.UnicodeEncoding]::new($true, $true); $skip = 2
    } else {
        # Not valid UTF-8 means some ANSI code page. Latin-1 maps every byte to itself, so it round-trips any of them.
        try { $null = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes) }
        catch { Write-TIFallback "'$Path' is not valid UTF-8" 'Latin-1, which keeps every byte' $_; $encoding = [System.Text.Encoding]::GetEncoding(28591) }
    }
    $text = $encoding.GetString($bytes, $skip, $bytes.Length - $skip)
    $lines = @(if ($text.Length -gt 0) { ($text -replace '\r?\n\z', '') -split '\r?\n' })
    return [pscustomobject]@{ Lines = $lines; Encoding = $encoding }
}

function Write-TIProfileFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines = @(),
        [Parameter(Mandatory)][System.Text.Encoding]$Encoding
    )
    $text = if (@($Lines).Count -gt 0) { (@($Lines) -join [Environment]::NewLine) + [Environment]::NewLine } else { '' }
    [System.IO.File]::WriteAllText($Path, $text, $Encoding)
}
