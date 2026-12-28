# Typo detection via Damerau-Levenshtein edit distance against existing installed commands.

function Get-TIEditDistance {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Target
    )

    $s = $Source.ToLowerInvariant()
    $t = $Target.ToLowerInvariant()
    $m = $s.Length
    $n = $t.Length

    if ($m -eq 0) { return $n }
    if ($n -eq 0) { return $m }
    if ($s -eq $t) { return 0 }
    if ([Math]::Abs($m - $n) -gt 2) { return [Math]::Abs($m - $n) }

    $d = New-Object 'int[,]' ($m + 1), ($n + 1)
    for ($i = 0; $i -le $m; $i++) { $d[$i, 0] = $i }
    for ($j = 0; $j -le $n; $j++) { $d[0, $j] = $j }

    for ($i = 1; $i -le $m; $i++) {
        for ($j = 1; $j -le $n; $j++) {
            $cost = if ($s[$i - 1] -eq $t[$j - 1]) { 0 } else { 1 }
            $del = $d[($i - 1), $j] + 1
            $ins = $d[$i, ($j - 1)] + 1
            $sub = $d[($i - 1), ($j - 1)] + $cost
            $val = [Math]::Min([Math]::Min($del, $ins), $sub)

            if ($i -gt 1 -and $j -gt 1 -and $s[$i - 1] -eq $t[$j - 2] -and $s[$i - 2] -eq $t[$j - 1]) {
                $trans = $d[($i - 2), ($j - 2)] + 1
                if ($trans -lt $val) { $val = $trans }
            }
            $d[$i, $j] = $val
        }
    }

    return $d[$m, $n]
}

function Get-TIExistingCommandNames {
    param([switch]$Refresh)

    $now = [DateTime]::UtcNow
    if (-not $Refresh -and $null -ne $script:ExistingCmdCache -and $null -ne $script:ExistingCmdCacheTime) {
        if (($now - $script:ExistingCmdCacheTime).TotalSeconds -lt 30) {
            return $script:ExistingCmdCache
        }
    }

    $names = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    # Scan PATH directories directly (avoids triggering CommandNotFoundAction)
    $pathEnv = $env:PATH
    if (-not [string]::IsNullOrWhiteSpace($pathEnv)) {
        $sep = [System.IO.Path]::PathSeparator
        $pathExts = if ($IsWindows) {
            @('.exe', '.cmd', '.bat', '.com')
        } else {
            @('')
        }

        foreach ($dir in ($pathEnv -split [regex]::Escape($sep))) {
            if ([string]::IsNullOrWhiteSpace($dir)) { continue }
            if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
            try {
                foreach ($file in [System.IO.Directory]::EnumerateFiles($dir)) {
                    $ext = [System.IO.Path]::GetExtension($file).ToLowerInvariant()
                    if ($IsWindows) {
                        if ($ext -in $pathExts) {
                            $base = [System.IO.Path]::GetFileNameWithoutExtension($file)
                            if (-not [string]::IsNullOrWhiteSpace($base)) {
                                $null = $names.Add($base)
                            }
                        }
                    } else {
                        $base = [System.IO.Path]::GetFileName($file)
                        if (-not [string]::IsNullOrWhiteSpace($base)) {
                            $null = $names.Add($base)
                        }
                    }
                }
            } catch { Write-TIFallback "Could not list '$dir'" 'the commands in other folders' $_ }
        }
    }

    # Include PowerShell aliases (short common commands like ls, dir, cat, cd, rm)
    try {
        foreach ($alias in (Get-Alias -ErrorAction SilentlyContinue)) {
            $null = $names.Add($alias.Name)
        }
    } catch { Write-TIFallback 'Could not list the aliases' 'the commands without aliases' $_ }

    $arr = [string[]]::new($names.Count)
    $names.CopyTo($arr)
    $script:ExistingCmdCache = $arr
    $script:ExistingCmdCacheTime = $now
    return $arr
}

function Find-TITypoMatch {
    param(
        [Parameter(Mandatory)][string]$Name,
        [string[]]$ExistingCommands
    )

    $normalized = $Name.Trim()
    if ($normalized -match '\.exe$') {
        $normalized = $normalized.Substring(0, $normalized.Length - 4)
    }

    # Never treat an exact known catalog command as a typo
    Initialize-TICatalogIndex
    if ($script:CommandIndex.ContainsKey($normalized.ToLowerInvariant())) {
        return $null
    }

    # Very short 1-2 char commands cannot safely be typo-checked against other 2-char commands
    if ($normalized.Length -le 2) {
        return $null
    }

    $maxDist = if ($normalized.Length -eq 3) { 1 } else { 2 }

    if ($null -eq $ExistingCommands) {
        $ExistingCommands = Get-TIExistingCommandNames
    }

    $bestMatch = $null
    $bestDist = [int]::MaxValue

    foreach ($existing in $ExistingCommands) {
        if ([string]::IsNullOrWhiteSpace($existing)) { continue }
        if ([Math]::Abs($existing.Length - $normalized.Length) -gt $maxDist) { continue }

        $dist = Get-TIEditDistance -Source $normalized -Target $existing
        if ($dist -eq 0) {
            # Already exists!
            return $null
        }
        if ($dist -le $maxDist -and $dist -lt $bestDist) {
            $bestDist = $dist
            $bestMatch = $existing
            if ($bestDist -eq 1) { break }
        }
    }

    if ($null -ne $bestMatch) {
        return [pscustomobject]@{
            Input      = $normalized
            Suggestion = $bestMatch
            Distance   = $bestDist
        }
    }

    return $null
}
