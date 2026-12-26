# Failure reports: what went wrong, on what machine, with which versions; kept locally and filed as a GitHub
# issue only after the user has seen the text and agreed. ToolFault holds no GitHub credentials: the issue is
# filed by the user, through a signed-in gh or a pre-filled page in the browser.

$script:IssueRepository = 'jpsnover/Toolfault'

function Get-ToolFaultFailureDir { return (Join-Path (Get-ToolFaultDataDir) 'failures') }

function Protect-ToolFaultReportText {
    # Removes what identifies the user or grants access. Reports are public.
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $out = [regex]::Replace($Text, '\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07', '')
    $out = [regex]::Replace($out, '[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]', '')

    # Secrets first, before other replacements can split them.
    $out = [regex]::Replace($out, '\b(gh[pousr]_|github_pat_|npm_|sk-|xox[abprs]-|glpat-|AKIA)[A-Za-z0-9_\-]{8,}', '<secret>')
    $out = [regex]::Replace($out, '\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]*', '<secret>')
    $out = [regex]::Replace($out, '(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=\-]{8,}', '$1 <secret>')
    $out = [regex]::Replace($out, '(?i)([A-Za-z0-9_\-]*(?:password|passwd|secret|token|api[_-]?key)["'']?\s*[=:]\s*)("[^"]*"|''[^'']*''|[^\s&,;]+)', '$1<secret>')
    $out = [regex]::Replace($out, '(?i)([a-z][a-z0-9+.\-]*://)[^/\s@]+@', '$1<secret>@')
    # Query strings carry signatures and session keys, and are not needed to find a file.
    $out = [regex]::Replace($out, '(?i)(https?://[^\s?"''<>]+)\?[^\s"''<>]+', '$1?<query>')
    $out = [regex]::Replace($out, '[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}', '<email>')
    $out = [regex]::Replace($out, 'S-1-(5-21|12-1)(-\d+)+', '<sid>')

    $folders = @(
        @{ Value = $env:TEMP;         Token = '%TEMP%' }
        @{ Value = $env:LOCALAPPDATA; Token = '%LOCALAPPDATA%' }
        @{ Value = $env:APPDATA;      Token = '%APPDATA%' }
        @{ Value = $env:USERPROFILE;  Token = '%USERPROFILE%' }
        @{ Value = $env:OneDrive;     Token = '%OneDrive%' }
        @{ Value = $HOME;             Token = '~' }
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Value) } | Sort-Object { $_.Value.Length } -Descending
    foreach ($f in $folders) {
        $pattern = [regex]::Escape($f.Value.TrimEnd('\', '/')).Replace('\\', '[\\/]+') + '(?![A-Za-z0-9])'
        $out = [regex]::Replace($out, "(?i)$pattern", $f.Token)
    }
    # Any other profile folder, including 8.3 names and other accounts.
    $out = [regex]::Replace($out, '(?i)([\\/]+(?:Users|home)[\\/]+)(?!Public\b|Default\b|<user>)[^\\/\s"''<>|:]+', '$1<user>')
    foreach ($n in @(
        @{ Value = [Environment]::UserName;       Token = '<user>' }
        @{ Value = [Environment]::MachineName;    Token = '<computer>' }
        @{ Value = $env:USERDNSDOMAIN;            Token = '<domain>' }
        @{ Value = [Environment]::UserDomainName; Token = '<domain>' })) {
        if ([string]::IsNullOrWhiteSpace($n.Value) -or $n.Value.Length -lt 2) { continue }
        $out = [regex]::Replace($out, "(?i)(?<![A-Za-z0-9])$([regex]::Escape($n.Value))(?![A-Za-z0-9])", $n.Token)
    }
    return $out
}

function Select-ToolFaultReportLines {
    # The last lines of some output, cleaned, without blank lines, spinner frames or repeats.
    param([AllowNull()][AllowEmptyString()][string]$Text, [int]$Last = 40)
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($l in ((Protect-ToolFaultReportText -Text $Text) -split '[\r\n]+')) {
        $t = $l.TrimEnd()
        if ($t.Trim() -match '^[\-\\|/\s]*$') { continue }
        if ($t.Length -gt 400) { $t = $t.Substring(0, 397) + '...' }
        if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq $t) { continue }
        $lines.Add($t)
    }
    return (@($lines | Select-Object -Last $Last) -join "`n")
}

function Get-ToolFaultWingetLogDir {
    if (-not $IsWindows -or [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) { return $null }
    return (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalState\DiagOutputDir')
}

function Get-ToolFaultInstallerLogs {
    # winget keeps its own log and the installer's (MSI and others) here. When winget owns the terminal
    # ToolFault sees none of its output, so these files hold the only record of the real error.
    param([Parameter(Mandatory)][DateTime]$SinceUtc, [string]$Directory = (Get-ToolFaultWingetLogDir))
    if ([string]::IsNullOrWhiteSpace($Directory) -or -not (Test-Path -LiteralPath $Directory)) { return '' }
    $parts = foreach ($f in @(Get-ChildItem -LiteralPath $Directory -Filter '*.log' -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTimeUtc -ge $SinceUtc -and $_.Length -lt 5MB } | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 3)) {
        try { $all = (Read-ToolFaultProfileFile -Path $f.FullName).Lines -join "`n" } catch { continue }
        "--- $($f.Name)"
        # Error lines can sit far above the end of a long MSI log.
        $errors = @($all -split "`n" | Where-Object { $_ -match '\[FAIL\]|\berror\b|Return value 3|0x8[0-9A-Fa-f]{7}' } | Select-Object -Last 15) -join "`n"
        if ($errors) { Select-ToolFaultReportLines -Text $errors -Last 15; '...' }
        Select-ToolFaultReportLines -Text $all -Last 30
    }
    return (Protect-ToolFaultReportText -Text (@($parts) -join "`n"))
}

function Get-ToolFaultCatalogInfo {
    # Which data files are in use. They update separately from the module, so reports name both. The hash
    # identifies the exact file even if someone forgot to raise its version.
    $path = Get-ToolFaultShippedCatalogPath
    $bundled = Join-Path (Join-Path $script:ModuleRoot 'Catalog') ([System.IO.Path]::GetFileName($path) -replace '^catalog-', '')
    $hash = try { (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash.Substring(0, 12).ToLowerInvariant() } catch { 'unknown' }
    return [pscustomobject]@{
        Version      = if ($script:ShippedCatalogData.version) { [string]$script:ShippedCatalogData.version } else { 'unversioned' }
        Source       = if ($path -eq $bundled) { 'bundled' } else { 'updated' }
        Hash         = $hash
        SetupVersion = if ($script:ShippedSetupVersion) { $script:ShippedSetupVersion } else { 'unversioned' }
    }
}

function Get-ToolFaultReportEnvironment {
    $plat = Confirm-ToolFaultNativeArch
    $os = "$($plat.OS) $($plat.OSVersion)"
    if ($IsWindows) {
        $cv = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
        if ($cv) { $os = "Windows $($cv.DisplayVersion) $($cv.EditionID), build $($cv.CurrentBuild).$($cv.UBR)" }
        if ([Environment]::UserName -eq 'WDAGUtilityAccount') { $os += ' (Windows Sandbox)' }
    } elseif ($plat.LinuxDistro) { $os += " ($($plat.LinuxDistro), $($plat.LibcFamily) $($plat.LibcVersion))" }
    $module = $ExecutionContext.SessionState.Module
    $cat = Get-ToolFaultCatalogInfo
    return [ordered]@{
        'ToolFault'    = if ($module -and $module.Version) { [string]$module.Version } else { 'unknown' }
        'Catalog'      = "$($cat.Version) ($($cat.Source), sha256 $($cat.Hash))"
        'Setup data'   = $cat.SetupVersion
        'OS'           = $os
        'Architecture' = "$($plat.NativeArch) (process $($plat.ProcessArch))"
        'PowerShell'   = "$($PSVersionTable.PSVersion) $($PSVersionTable.PSEdition)"
        'Elevation'    = Get-ToolFaultElevationType
        'Culture'      = [System.Globalization.CultureInfo]::CurrentUICulture.Name
    }
}

function Test-ToolFaultTransientExit {
    # Exit codes that describe this moment or this machine, not the recipe: nothing for the project to fix.
    param([string]$Mechanism, $ExitCode)
    if ($null -eq $ExitCode) { return $false }
    if ($ExitCode -in @(1223, 1602, 1618, 3010, 1641)) { return $true }   # cancelled, another install running, reboot
    if ($Mechanism -ne 'winget') { return $false }
    return ($ExitCode -in @(
        -1978335224   # 0x8a150008 download failed
        -1978335215   # 0x8a150011 checksum mismatch: the publisher replaced the file
        -1978335107   # 0x8a15007d per-user install from an administrator terminal
        -1978334975, -1978334974, -1978334973   # 0x8a150101-103 in use, install in progress, file in use
        -1978334971, -1978334970, -1978334969   # 0x8a150105-107 disk full, out of memory, no network
        -1978334967, -1978334966, -1978334965   # 0x8a150109-10b reboot
        -1978334964   # 0x8a15010c cancelled by the user
        -1978334961   # 0x8a15010f blocked by policy
    ))
}

function Format-ToolFaultReportBlock {
    param([string]$Text)
    return "``````text`n$($Text.Replace('```', "'''"))`n``````"
}

function New-ToolFaultFailure {
    # Builds the report for one failure and saves it locally. Never throws: reporting must not hide the failure.
    param(
        [Parameter(Mandatory)][ValidateSet('install', 'start', 'verify', 'internal')][string]$Kind,
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$Message,
        [psobject]$Step,
        [psobject]$Plan,
        [psobject]$InstallResult,
        [object[]]$CommandsRun = @(),
        [string]$BinaryPath,
        [System.Management.Automation.ErrorRecord]$ErrorRecord,
        [Nullable[DateTime]]$SinceUtc
    )
    try {
        # Logs first: asking winget for its version writes another log.
        $logs = if ($Step -and $Step.Mechanism -eq 'winget' -and $SinceUtc) { Get-ToolFaultInstallerLogs -SinceUtc $SinceUtc } else { '' }
        $facts = Get-ToolFaultReportEnvironment
        $exit = if ($Kind -eq 'install' -and $InstallResult) { $InstallResult.ExitCode } else { $null }
        $exitText = if ($null -ne $exit) { '{0} (0x{1:X8})' -f $exit, [int]$exit } else { '' }

        if ($Step) {
            $facts['Tool'] = "$($Step.ToolId) (command $($Step.Command))"
            $facts['Package'] = "$($Step.Mechanism) $($Step.Package)"
            $facts['Recipe from'] = "$($Step.ResolverSource)"
            $facts['Scope'] = "$($Step.Scope) ($($Step.ScopeBehavior))"
            $facts['Planned architecture'] = [string]$Step.Arch
            $exe = @{ 'winget' = 'winget'; 'npm' = 'npm'; 'uv' = 'uv'; 'cargo' = 'cargo'; 'dotnet-tool' = 'dotnet'; 'brew' = 'brew' }[[string]$Step.Mechanism]
            if ($exe -and $Kind -ne 'start' -and $null -eq $script:ProcessRunnerOverride) {
                $facts['Package manager'] = "$exe $(@("$(Invoke-ToolFaultExternalProbe -FilePath $exe -Arguments @('--version'))" -split '[\r\n]+')[0])"
            }
        } else { $facts['Command'] = $Command }
        if ($exitText) { $facts['Exit code'] = $exitText }

        $what = if ($Step) { "$($Step.ToolId) ($($Step.Mechanism) $($Step.Package))" } else { $Command }
        $title = switch ($Kind) {
            'install'  { "Install failed: $what, exit $exitText" }
            'start'    { "Package manager did not start: $what" }
            'verify'   { "Installed but not working: $what" }
            'internal' { "ToolFault error: $what, $($ErrorRecord.Exception.GetType().Name)" }
        }
        $title = "$title on $($facts['Architecture'].Split(' ')[0])"

        # Same tool, same way of failing, same architecture: the same issue, whoever hits it.
        $where = if ($ErrorRecord) { "$($ErrorRecord.Exception.GetType().FullName)|$($ErrorRecord.InvocationInfo.MyCommand)|$($ErrorRecord.FullyQualifiedErrorId)" } else { '' }
        $verifyKind = if ($Kind -eq 'verify') { if (-not $BinaryPath) { 'not-found' } elseif ($Message -match 'architecture mismatch') { 'arch' } else { 'check' } } else { '' }
        $key = @($Kind, $(if ($Step) { $Step.ToolId } else { $Command }), $(if ($Step) { "$($Step.Mechanism)|$($Step.Package)" }), $exit, $verifyKind, $where, (Get-ToolFaultPlatformInfo).OS, $facts['Architecture'].Split(' ')[0]) -join '|'
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $digest = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($key.ToLowerInvariant())) } finally { $sha.Dispose() }
        $fingerprint = 'tf' + ((@($digest[0..5]) | ForEach-Object { $_.ToString('x2') }) -join '')

        $sb = [System.Collections.Generic.List[string]]::new()
        $sb.Add((Format-ToolFaultReportBlock (Select-ToolFaultReportLines -Text $Message -Last 20)))
        $sb.Add('')
        $sb.Add('| | |'); $sb.Add('| --- | --- |')
        foreach ($k in $facts.Keys) {
            $v = ((Protect-ToolFaultReportText -Text ([string]$facts[$k])) -replace '[\r\n|`]+', ' ').Trim()
            $sb.Add("| $k | ``$v`` |")
        }
        if (@($CommandsRun).Count -gt 0) {
            $cmds = foreach ($c in $CommandsRun) {
                if (@($c.args) -contains '-EncodedCommand') { "(built-in script that adds winget)  -> exit $($c.exitCode)"; continue }
                "$($c.command) $(ConvertTo-ToolFaultCommandLine -Arguments @($c.args))  -> exit $($c.exitCode)$(if ($c.elevated) { ', elevated' })"
            }
            $sb.Add(''); $sb.Add('**Commands run**'); $sb.Add('')
            $sb.Add((Format-ToolFaultReportBlock (Select-ToolFaultReportLines -Text (@($cmds) -join "`n"))))
        }
        if ($Kind -eq 'verify') {
            $found = if ($BinaryPath) { $BinaryPath } else { 'not found' }
            $sb.Add(''); $sb.Add("**Binary:** ``$((Protect-ToolFaultReportText -Text $found).Replace('`', ''))``")
        }
        if ($Step) {
            $recipe = $Step.Recipe | Select-Object -Property * -ExcludeProperty CatalogLayer | ConvertTo-Json -Depth 8 -Compress
            $sb.Add(''); $sb.Add('**Recipe**'); $sb.Add(''); $sb.Add((Format-ToolFaultReportBlock (Protect-ToolFaultReportText -Text $recipe)))
            if ($Plan -and @($Plan.Steps).Count -gt 1) {
                $sb.Add(''); $sb.Add("**Plan:** ``$(@($Plan.Steps | ForEach-Object { "$($_.Mechanism):$($_.Package)" }) -join ', ')``")
            }
        }
        if ($ErrorRecord) {
            $sb.Add(''); $sb.Add('**Stack**'); $sb.Add(''); $sb.Add((Format-ToolFaultReportBlock (Select-ToolFaultReportLines -Text $ErrorRecord.ScriptStackTrace)))
        }
        $sb.Add(''); $sb.Add("Reported by ToolFault. Fingerprint: $fingerprint")

        $detail = [System.Collections.Generic.List[string]]::new()
        if ($InstallResult) {
            foreach ($s in @(@{ N = 'Error output'; T = $InstallResult.StdErr }, @{ N = 'Output'; T = $InstallResult.StdOut })) {
                $t = Select-ToolFaultReportLines -Text ([string]$s.T)
                if ($t) { $detail.Add("**$($s.N)**`n`n$(Format-ToolFaultReportBlock $t)") }
            }
        }
        if ($logs) { $detail.Add("**Installer logs**`n`n$(Format-ToolFaultReportBlock $logs)") }

        $record = [ordered]@{
            id          = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss-fff')
            date        = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm') + 'Z'
            fingerprint = $fingerprint
            kind        = $Kind
            command     = $Command
            title       = (Protect-ToolFaultReportText -Text $title)
            status      = 'new'
            reportable  = -not (Test-ToolFaultTransientExit -Mechanism ([string]$Step.Mechanism) -ExitCode $exit)
            url         = $null
            body        = ($sb.ToArray() -join "`n")
            detail      = ($detail.ToArray() -join "`n`n")
        }
        $dir = Get-ToolFaultFailureDir
        Write-ToolFaultJsonFile -Path (Join-Path $dir "$($record.id).json") -Data $record
        @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File | Sort-Object Name -Descending | Select-Object -Skip 25) | Remove-Item -Force -ErrorAction SilentlyContinue
        $script:LastFailure = [pscustomobject]$record
        return $script:LastFailure
    } catch {
        Add-ToolFaultTrace "Could not build a failure report: $($_.Exception.Message)"
        return $null
    }
}

function Read-ToolFaultFailures {
    # Saved failures, newest first.
    $dir = Get-ToolFaultFailureDir
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $items = foreach ($f in (Get-ChildItem -LiteralPath $dir -Filter '*.json' -File | Sort-Object Name -Descending)) {
        try { Get-Content -LiteralPath $f.FullName -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
        catch { Add-ToolFaultTrace "Skipping unreadable failure report '$($f.Name)'." }
    }
    return @($items)
}

function Set-ToolFaultFailureStatus {
    param([Parameter(Mandatory)][psobject]$Failure, [Parameter(Mandatory)][string]$Status, [string]$Url)
    $Failure.status = $Status
    if ($Url) { $Failure.url = $Url }
    try { Write-ToolFaultJsonFile -Path (Join-Path (Get-ToolFaultFailureDir) "$($Failure.id).json") -Data $Failure }
    catch { Add-ToolFaultTrace "Could not update failure report: $($_.Exception.Message)" }
}

function Get-ToolFaultIssueText {
    param([Parameter(Mandatory)][psobject]$Failure)
    if ($Failure.detail) { return "$($Failure.body)`n`n$($Failure.detail)" }
    return [string]$Failure.body
}

function Find-ToolFaultExistingIssue {
    # The open issue with this fingerprint, or $null. Sends GitHub only the fingerprint.
    param([Parameter(Mandatory)][string]$Fingerprint)
    if ($null -ne $script:IssueSearchOverride) { return (& $script:IssueSearchOverride $Fingerprint) }
    try {
        Enable-ToolFaultTls12
        $q = [Uri]::EscapeDataString("repo:$($script:IssueRepository) is:issue is:open $Fingerprint")
        $r = Invoke-RestMethod -Uri "https://api.github.com/search/issues?q=$q" -TimeoutSec 10 -UseBasicParsing -ErrorAction Stop
        $hit = @($r.items | Where-Object { $_ }) | Select-Object -First 1
        if ($hit) { return [string]$hit.html_url }
    } catch { Add-ToolFaultTrace "Issue search failed: $($_.Exception.Message)" }
    return $null
}

function Test-ToolFaultGhSignedIn {
    if ($null -ne $script:GhSignedInOverride) { return [bool]$script:GhSignedInOverride }
    $r = Invoke-ToolFaultCaptureCommand -Command 'gh' -Arguments @('auth', 'status', '--hostname', 'github.com')
    return ($r.Found -and $r.ExitCode -eq 0)
}

function Get-ToolFaultIssueUrl {
    # A pre-filled new-issue page. GitHub refuses very long addresses, so the output and logs are left out
    # when they do not fit. Returns @{ Url; Complete }.
    param([Parameter(Mandatory)][psobject]$Failure, [int]$MaxLength = 7500)
    $base = "https://github.com/$($script:IssueRepository)/issues/new?title=$([Uri]::EscapeDataString($Failure.title))&body="
    $full = $base + [Uri]::EscapeDataString((Get-ToolFaultIssueText -Failure $Failure))
    if ($full.Length -le $MaxLength) { return [pscustomobject]@{ Url = $full; Complete = $true } }
    $body = [string]$Failure.body
    $note = "`n`n<!-- Paste the output and logs here: ToolFault put them on your clipboard. -->`n"
    $url = $base + [Uri]::EscapeDataString($body + $note)
    while ($url.Length -gt $MaxLength -and $body.Length -gt 200) {
        # Shorten from the middle, so the message at the top and the fingerprint at the end both survive.
        $keep = [int]($body.Length * 0.45)
        $body = $body.Substring(0, $keep).TrimEnd([char[]](0xD800..0xDBFF)) + "`n...`n" + $body.Substring($body.Length - $keep).TrimStart([char[]](0xDC00..0xDFFF))
        $url = $base + [Uri]::EscapeDataString($body + $note)
    }
    return [pscustomobject]@{ Url = $url; Complete = $false }
}

function Publish-ToolFaultIssue {
    # Files the issue. The caller has shown the text and has the user's agreement. Returns @{ Status; Url }.
    param([Parameter(Mandatory)][psobject]$Failure, [Parameter(Mandatory)][bool]$UseGh)
    $adapter = Get-ToolFaultConsoleAdapter
    if ($UseGh) {
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) "toolfault-issue-$([Guid]::NewGuid().ToString('N')).md"
        try {
            Write-ToolFaultUtf8File -Path $tmp -Text (Get-ToolFaultIssueText -Failure $Failure)
            $r = Invoke-ToolFaultProcess -FilePath (Resolve-ToolFaultMechanismExecutable 'gh') -Arguments @('issue', 'create', '--repo', $script:IssueRepository, '--title', $Failure.title, '--body-file', $tmp)
        } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        if ($r.ExitCode -eq 0 -and "$($r.StdOut)" -match 'https://github\.com/\S+/issues/\d+') {
            & $adapter.WriteLine "ToolFault: filed $($Matches[0])"
            return [pscustomobject]@{ Status = 'reported'; Url = $Matches[0] }
        }
        & $adapter.WriteLine "ToolFault: gh could not file the issue ($("$($r.StdErr)".Trim())). Opening the browser instead."
    }
    $link = Get-ToolFaultIssueUrl -Failure $Failure
    if ($null -ne $script:OpenUrlOverride) { $null = & $script:OpenUrlOverride $link.Url }
    else {
        if (-not $link.Complete) { try { Set-Clipboard -Value ([string]$Failure.detail) -ErrorAction Stop } catch { Add-ToolFaultTrace "Clipboard: $($_.Exception.Message)" } }
        try { Start-Process $link.Url -ErrorAction Stop } catch { & $adapter.WriteLine "ToolFault: could not open a browser. Open this address yourself:`n$($link.Url)" }
    }
    if (-not $link.Complete) { & $adapter.WriteLine 'ToolFault: the output and logs did not fit in the link. They are on your clipboard: paste them at the end of the issue.' }
    & $adapter.WriteLine 'ToolFault: press Submit on the GitHub page to file the issue.'
    return [pscustomobject]@{ Status = 'opened'; Url = $null }
}

function Invoke-ToolFaultIssueFlow {
    # Shows the exact text, asks, checks for the same open issue, then files.
    param([Parameter(Mandatory)][psobject]$Failure, [switch]$Force, [switch]$AllowDuplicate)
    $adapter = Get-ToolFaultConsoleAdapter
    $useGh = Test-ToolFaultGhSignedIn
    & $adapter.WriteLine "Title: $($Failure.title)`n`n$(Get-ToolFaultIssueText -Failure $Failure)`n"
    if (-not $Force) {
        $how = if ($useGh) { 'Post this as a public issue from your GitHub account (gh)?' } else { 'Open GitHub in your browser with this filled in? The issue will be public.' }
        & $adapter.FlushInput
        $answer = [string](& $adapter.ReadLine "$how  [Y] Yes  [N] No")
        if ($answer.Trim() -notmatch '^(?i)y(es)?$') { return [pscustomobject]@{ Status = 'declined'; Url = $null } }
    }
    if (-not $AllowDuplicate) {
        $existing = Find-ToolFaultExistingIssue -Fingerprint $Failure.fingerprint
        if ($existing) {
            & $adapter.WriteLine "ToolFault: this failure is already reported: $existing"
            return [pscustomobject]@{ Status = 'duplicate'; Url = $existing }
        }
    }
    return (Publish-ToolFaultIssue -Failure $Failure -UseGh $useGh)
}

function Request-ToolFaultIssueReport {
    # After a failure at the prompt: offer to report it, once per kind of failure. Never throws.
    param([psobject]$Failure)
    try {
        if ($null -eq $Failure -or -not $Failure.reportable) { return }
        if ((Get-ToolFaultEffectiveConfig).IssueReports -ne 'Prompt' -or -not (Test-ToolFaultInteractive)) { return }
        if (@(Read-ToolFaultFailures | Where-Object { $_.fingerprint -eq $Failure.fingerprint -and $_.status -ne 'new' }).Count -gt 0) { return }
        $adapter = Get-ToolFaultConsoleAdapter
        & $adapter.FlushInput
        $answer = [string](& $adapter.ReadLine 'Report this failure to the ToolFault project? You will see the report first.  [Y] Yes  [N] No  [X] Never ask')
        switch -Regex ($answer.Trim()) {
            '^(?i)y(es)?$' {
                $r = Invoke-ToolFaultIssueFlow -Failure $Failure
                Set-ToolFaultFailureStatus -Failure $Failure -Status $r.Status -Url $r.Url
            }
            '^(?i)n(o)?$' { Set-ToolFaultFailureStatus -Failure $Failure -Status 'declined' }
            '^(?i)x$' {
                $null = Set-ToolFaultConfig -IssueReports Off -Confirm:$false
                & $adapter.WriteLine 'ToolFault: it will not ask again. Submit-ToolFaultIssue still works; Set-ToolFaultConfig -IssueReports Prompt turns this back on.'
            }
        }
    } catch { Add-ToolFaultTrace "Issue report failed: $($_.Exception.Message)" }
}
