# Error messages, warnings and the log. The rules are in CLAUDE.md; Scripts/Test-ErrorMessages.ps1 checks them.
# This file needs nothing else from the module, so that the scripts in Scripts/ can use it too.

$script:ErrorHelperNames = @('Get-TIErrorLocation', 'New-TIError', 'New-TINotFoundError', 'Write-TIProblem', 'Write-TIFallback', 'Write-TILog', 'Invoke-TIWithRetry')
$script:FallbacksLogged = [System.Collections.Generic.HashSet[string]]::new()
$script:LastFaultSteps = @()
$script:LastProblemShown = $false

function Hide-TISecret {
    # Passwords, keys and tokens must not reach a message, a log or a report.
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    # Query strings carry signatures and session keys, and are not needed to find a file.
    $out = [regex]::Replace($Text, '(?i)(https?://[^\s?"''<>]+)\?[^\s"''<>]+', '$1?<query>')
    $out = [regex]::Replace($out, '\b(gh[pousr]_|github_pat_|npm_|sk-|xox[abprs]-|glpat-|AKIA)[A-Za-z0-9_\-]{8,}', '<secret>')
    $out = [regex]::Replace($out, '\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]*', '<secret>')
    $out = [regex]::Replace($out, '(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=\-]{8,}', '$1 <secret>')
    $out = [regex]::Replace($out, '(?i)([A-Za-z0-9_\-]*(?:password|passwd|secret|token|api[_-]?key)["'']?\s*[=:]\s*)("[^"]*"|''[^'']*''|[^\s&,;]+)', '$1<secret>')
    $out = [regex]::Replace($out, '(?i)([a-z][a-z0-9+.\-]*://)[^/\s@]+@', '$1<secret>@')
    return $out
}

function Get-TIErrorLocation {
    # The function and file that report the error, such as "New-TIPlan (Private/Planner.ps1, line 410)".
    $name = $null; $file = $null; $line = 0
    foreach ($frame in (Get-PSCallStack)) {
        if (($frame.FunctionName -replace '<.*$', '') -in $script:ErrorHelperNames) { continue }
        if (-not $file -and $frame.ScriptName) { $file = $frame.ScriptName; $line = $frame.ScriptLineNumber }
        if ($frame.FunctionName -notmatch '^<') { $name = $frame.FunctionName -replace '<.*$', ''; break }
    }
    if (-not $file) { return $(if ($name) { $name } else { 'the command line' }) }
    $shown = $file
    if ([System.IO.Path]::GetFileName($file) -eq 'ToolInstall.psm1') {
        # The published module holds every script in one file. Name the script that the line came from.
        $shown = 'ToolInstall.psm1'
        $all = [System.IO.File]::ReadAllLines($file)
        for ($i = [Math]::Min($line, $all.Count) - 1; $i -ge 0; $i--) {
            if ($all[$i] -match '^#region ((?:Private|Public)[\\/]\S+\.ps1)$') { $shown = $Matches[1]; $line = $line - $i - 1; break }
        }
    } elseif ($file -match '[\\/]((?:Private|Public|Scripts|Tests)[\\/][^\\/]+)$') { $shown = $Matches[1] }
    $where = "$($shown.Replace('\', '/')), line $line"
    if ($name) { return "$name ($where)" }
    return $where
}

function Format-TIErrorText {
    param([Parameter(Mandatory)][string]$Goal, [Parameter(Mandatory)][string]$Problem, [Parameter(Mandatory)][string]$Location, [string[]]$NextSteps = @())
    $indent = { param($t, $n) ($t.Trim() -split "`r?`n") -join ([Environment]::NewLine + (' ' * $n)) }
    $lines = @('', "  Goal:     $(& $indent $Goal 12)", "  Problem:  $(& $indent $Problem 12)", "  Location: $Location", '  Next steps:')
    $i = 0
    foreach ($s in @($NextSteps | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) { $i++; $lines += "   $i. $(& $indent $s 6)" }
    return (Hide-TISecret -Text ($lines -join [Environment]::NewLine))
}

function New-TIError {
    # An error with the four parts, to throw or to give to Write-Error -ErrorRecord. ErrorRecord is the caught error
    # that led to this one: it is kept, with its stack trace, as the inner exception.
    param(
        [Parameter(Mandatory)][string]$Goal,
        [Parameter(Mandatory)][string]$Problem,
        [Parameter(Mandatory)][string[]]$NextSteps,
        [System.Management.Automation.ErrorRecord]$ErrorRecord,
        [string]$ErrorId = 'ToolInstallError',
        [System.Management.Automation.ErrorCategory]$Category = [System.Management.Automation.ErrorCategory]::NotSpecified,
        $TargetObject,
        [type]$ExceptionType = [System.Management.Automation.RuntimeException]
    )
    $text = Format-TIErrorText -Goal $Goal -Problem $Problem -Location (Get-TIErrorLocation) -NextSteps $NextSteps
    $inner = if ($ErrorRecord) { $ErrorRecord.Exception } else { $null }
    $ex = $ExceptionType::new($text, $inner)
    $ex.Data['ToolInstallProblem'] = Hide-TISecret -Text $Problem
    $ex.Data['ToolInstallNextSteps'] = [string[]]@($NextSteps | ForEach-Object { Hide-TISecret -Text $_ })
    if ($ErrorRecord) { $ex.Data['OriginalStackTrace'] = [string]$ErrorRecord.ScriptStackTrace }
    return [System.Management.Automation.ErrorRecord]::new($ex, $ErrorId, $Category, $TargetObject)
}

function Get-TIErrorProblem {
    # What went wrong, without the other parts, so that an outer error can say it once.
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)
    $p = $ErrorRecord.Exception.Data['ToolInstallProblem']
    return $(if ($p) { [string]$p } else { Hide-TISecret -Text $ErrorRecord.Exception.Message })
}

function Get-TIErrorSteps {
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord, [string[]]$Default = @())
    $s = @($ErrorRecord.Exception.Data['ToolInstallNextSteps'] | Where-Object { $_ })
    return $(if ($s.Count -gt 0) { $s } else { $Default })
}

function New-TINotFoundError {
    # The error for a command that is still missing. Scripts catch its type and PowerShell's own first sentence.
    param([Parameter(Mandatory)][string]$Term, [string]$Reason, [string[]]$NextSteps = @(), [string]$Decision)
    $cmd = $Term.Replace("'", "''")
    if (-not $Reason) {
        $Reason = switch ($Decision) {
            'Declined'       { 'You chose not to install it.' }
            'Never'          { 'You chose not to be asked about it again.' }
            'Cancelled'      { 'The install was cancelled.' }
            'NonInteractive' { 'ToolInstall asks before it installs, and nobody can answer in this session.' }
            default          { 'ToolInstall did not install it.' }
        }
    }
    if (@($NextSteps | Where-Object { $_ }).Count -eq 0) {
        $NextSteps = switch ($Decision) {
            'Declined'       { "To install it after all, run: Invoke-TI '$cmd'" }
            'Cancelled'      { "To start again, run: Invoke-TI '$cmd'" }
            'Never'          { "To be asked again, run: Set-TIConfig -RemoveNeverFault '$cmd'" }
            'NonInteractive' { "To install without questions, run: Install-Tool '$cmd'" }
            'Approved'       { "To see what was run, use: Get-TIHistory -Command '$cmd' -Last 1"; 'To see the saved details, use: Get-TIFailure' }
            default          { "Check the spelling of '$Term'"; "Search for a tool: Find-TIRecipe -Query '$cmd' -IncludeIndex"; "See what ToolInstall did: Get-TIHistory -Command '$cmd' -Last 1" }
        }
    }
    $problem = "The term '$Term' is not recognized as a name of a cmdlet, function, script file, or executable program.`n$Reason"
    return (New-TIError -Goal "Running '$Term'" -Problem $problem -NextSteps $NextSteps -ErrorId 'CommandNotFoundException' -Category ObjectNotFound -TargetObject $Term -ExceptionType ([System.Management.Automation.CommandNotFoundException]))
}

function Write-TILog {
    # Adds an entry to toolinstall.log in the data folder, and to the trace of this session.
    param([Parameter(Mandatory)][string]$Message, [ValidateSet('WARN', 'ERROR')][string]$Level = 'WARN', [string]$StackTrace)
    $text = "$([DateTime]::UtcNow.ToString('o')) $Level $(Hide-TISecret -Text $Message)"
    if ($StackTrace) { $text += [Environment]::NewLine + '    ' + (($StackTrace -split "`r?`n") -join ([Environment]::NewLine + '    ')) }
    if (Get-Command -Name Add-TITrace -CommandType Function -ErrorAction Ignore) { Add-TITrace $text }
    if (-not (Get-Command -Name Get-TIDataDir -CommandType Function -ErrorAction Ignore)) { return }
    try {
        $path = Join-Path (Get-TIDataDir) 'toolinstall.log'
        $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $path))
        $info = [System.IO.FileInfo]::new($path)
        if ($info.Exists -and $info.Length -gt 1MB) { Move-Item -LiteralPath $path -Destination "$path.old" -Force -ErrorAction Stop }
        [System.IO.File]::AppendAllText($path, $text + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    } catch { Add-TITrace "WARN Could not write to the log, so this session's trace holds the entry: $($_.Exception.Message)" }
}

function Write-TIFallback {
    # Logs a WARN: what went wrong, what is used instead, and the error behind it. The same one is logged once per
    # session. Show also warns the user, each time; ShowOnce does so once, for what is read again and again.
    param(
        [Parameter(Mandatory, Position = 0)][string]$Problem,
        [Parameter(Mandatory, Position = 1)][string]$Fallback,
        [Parameter(Position = 2)][System.Management.Automation.ErrorRecord]$ErrorRecord,
        [switch]$Show,
        [switch]$ShowOnce
    )
    $cause = if ($ErrorRecord) { " Cause: $($ErrorRecord.Exception.GetType().Name): $(Get-TIErrorProblem $ErrorRecord)" } else { '' }
    if (-not $script:FallbacksLogged.Add("$Problem|$Fallback|$cause") -and -not $Show) { return }
    Write-TILog -Message "$(Get-TIErrorLocation): $Problem. Using instead: $Fallback.$cause" -StackTrace $(if ($ErrorRecord) { $ErrorRecord.ScriptStackTrace } else { '' })
    if ($Show -or $ShowOnce) { Write-Warning (Hide-TISecret -Text "ToolInstall: $Problem. Using instead: $Fallback.$cause") }
}

function Write-TIProblem {
    # Shows a failure as a warning with the four parts, when the command itself goes on or fails later.
    param(
        [Parameter(Mandatory)][string]$Goal,
        [Parameter(Mandatory)][string]$Problem,
        [Parameter(Mandatory)][string[]]$NextSteps,
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )
    $text = Format-TIErrorText -Goal $Goal -Problem $Problem -Location (Get-TIErrorLocation) -NextSteps $NextSteps
    $script:LastFaultSteps = $NextSteps
    $script:LastProblemShown = $true
    Write-TILog -Level ERROR -Message $text -StackTrace $(if ($ErrorRecord) { $ErrorRecord.ScriptStackTrace } else { '' })
    Write-Warning $text
}

function Test-TITemporaryError {
    # Whether the same request may work a moment later: no answer, a busy server or a file in use.
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)
    for ($ex = $ErrorRecord.Exception; $null -ne $ex; $ex = $ex.InnerException) {
        if ($ex.PSObject.Properties['Response'] -and $null -ne $ex.Response) {
            $code = [int]$ex.Response.StatusCode
            return ($code -in 408, 429 -or $code -ge 500)
        }
        if ($ex -is [System.Net.WebException] -or $ex -is [System.TimeoutException] -or $ex -is [System.OperationCanceledException] -or
            $ex -is [System.Net.Sockets.SocketException] -or $ex.GetType().FullName -eq 'System.Net.Http.HttpRequestException') { return $true }
    }
    return $false
}

function Invoke-TIWithRetry {
    # Runs an action again after a temporary failure. Other errors, and the last one, go to the caller.
    param([Parameter(Mandatory, Position = 0)][string]$What, [Parameter(Mandatory, Position = 1)][scriptblock]$Action, [int]$Tries = 3)
    for ($n = 1; ; $n++) {
        try { return (& $Action) }
        catch {
            if ($n -ge $Tries -or -not (Test-TITemporaryError $_)) { throw }
            Write-TIFallback "$What failed" "try $($n + 1) of $Tries" $_
            Start-Sleep -Milliseconds $(if ($null -ne $script:RetryDelayMs) { $script:RetryDelayMs } else { 1000 * $n })
        }
    }
}

function Remove-TITempItem {
    # Deletes a file or folder of our own that is no longer needed. Failing to do so harms nothing, but is logged.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop }
    catch { Write-TIFallback "Could not delete '$Path'" 'leaving it there' $_ }
}
