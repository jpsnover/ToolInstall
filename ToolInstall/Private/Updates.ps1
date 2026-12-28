# Finding and installing updates for tools. The package managers know what is newer; ToolInstall asks them.

$script:UpdateMechanisms = @('winget', 'npm', 'uv', 'dotnet-tool')   # in the order that updates run: npm needs Node.js, and so on

function Get-TIRecordedInstalls {
    # What ToolInstall installed on this PC: a tool, the recipe that worked and its scope.
    foreach ($entry in @((Get-TILearnedCatalogObject).tools)) {
        $ok = @($entry.observations | Where-Object { $_ -and $_.result -eq 'ok' -and $_.mechanism -and $_.package })
        foreach ($group in @($ok | Group-Object mechanism, package)) {
            $last = $group.Group[-1]
            $recipe = $entry.recipes | Where-Object { $_.mechanism -eq $last.mechanism -and $_.package -eq $last.package } | Select-Object -First 1
            if ($recipe) { [pscustomobject]@{ Tool = $entry; Recipe = $recipe; Scope = [string]$last.scope; Recorded = $true } }
        }
    }
}

function Get-TIUpdateTargets {
    # The packages to look for: those ToolInstall installed, or (Ids, All) whatever the catalog knows as well.
    param([string[]]$Ids, [switch]$All, [Parameter(Mandatory)][psobject]$Config)
    $targets = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($t in @(Get-TIRecordedInstalls)) {
        if ($Ids -and $t.Tool.id -notin $Ids) { continue }
        if ($seen.Add("$($t.Recipe.mechanism)|$($t.Recipe.package)")) { $targets.Add($t) }
    }
    if ($All -or $Ids) {
        foreach ($tool in $script:ToolIdIndex.Values) {
            if ($Ids -and $tool.id -notin $Ids) { continue }
            foreach ($r in @($tool.recipes | Where-Object { $_ })) {
                if ($seen.Add("$($r.mechanism)|$($r.package)")) { $targets.Add([pscustomobject]@{ Tool = $tool; Recipe = $r; Scope = $null; Recorded = $false }) }
            }
        }
    }
    $sources = @($Config.PolicyAllowedSources | Where-Object { $_ })
    foreach ($t in $targets) {
        $mech = [string]$t.Recipe.mechanism
        if ($mech -notin $script:UpdateMechanisms -or $mech -notin @($Config.Mechanisms)) { continue }
        if ($sources.Count -gt 0) {
            $src = if ($t.Recipe.PSObject.Properties['source']) { [string]$t.Recipe.source } else { '' }
            if ($src -notin $sources) { continue }   # the same rule as for installs
        }
        if (@($Config.PolicyDenyCommands | Where-Object { $_ -and $_.Trim() -in (@($t.Tool.id) + @($t.Tool.commands)) }).Count -gt 0) { continue }
        $t
    }
}

function ConvertTo-TIPackageKey {
    # The name under which a package manager lists a recipe's package.
    param([Parameter(Mandatory)][string]$Mechanism, [Parameter(Mandatory)][string]$Package)
    switch ($Mechanism) {
        'uv'  { return (($Package -replace '[\[=<>~!@ ].*$', '') -replace '[-_.]+', '-').ToLowerInvariant() }   # no extras or version
        'npm' { return ($Package -replace '(?<=.)@.*$', '') }
        default { return $Package.ToLowerInvariant() }
    }
}

function ConvertFrom-TIWingetUpgradeText {
    # Reads the table of "winget upgrade". Column titles are translated, so this looks for the package ids themselves.
    param([string]$Text, [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$Known)
    $found = @{}
    foreach ($line in ($Text -split "[`r`n]+")) {
        $tokens = @($line.Trim() -split '\s+')
        for ($i = $tokens.Count - 3; $i -ge 0; $i--) {
            if (-not $Known.Contains($tokens[$i])) { continue }
            $rest = @($tokens[($i + 1)..($tokens.Count - 1)])
            if ($rest[-1] -in 'winget', 'msstore') { $rest = @($rest | Select-Object -SkipLast 1) }
            if ($rest.Count -ge 2 -and $rest[-1] -match '\d') {
                $found[$tokens[$i].ToLowerInvariant()] = [pscustomobject]@{ Current = (@($rest | Select-Object -SkipLast 1) -join ' '); Available = $rest[-1] }
            }
            break
        }
    }
    return $found
}

function Get-TINuGetVersions {
    param([Parameter(Mandatory)][string]$Package)
    Enable-TITls12
    $r = Invoke-TIWithRetry "Asking NuGet about '$Package'" { Invoke-RestMethod -Uri "https://api.nuget.org/v3-flatcontainer/$($Package.ToLowerInvariant())/index.json" -TimeoutSec 15 -ErrorAction Stop }
    return @($r.versions)
}

function Get-TIManagerUpdates {
    # Asks one package manager which of these packages have updates. Returns a table: package key -> Current, Available.
    # Throws when the package manager cannot say. A package manager that is not here has no packages.
    param([Parameter(Mandatory)][string]$Mechanism, [Parameter(Mandatory)][string[]]$Packages)
    $command = if ($Mechanism -eq 'dotnet-tool') { 'dotnet' } else { $Mechanism }
    $exe = Resolve-TIMechanismExecutable $command
    if ($exe -eq $command -and $null -eq $script:ProcessRunnerOverride) { return @{} }
    $known = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $Packages) { $null = $known.Add((ConvertTo-TIPackageKey -Mechanism $Mechanism -Package $p)) }
    $arguments = switch ($Mechanism) {
        'winget'      { 'upgrade', '--accept-source-agreements' }
        'npm'         { 'outdated', '-g', '--json' }
        'uv'          { 'tool', 'list', '--outdated' }
        'dotnet-tool' { 'tool', 'list', '--global' }
    }
    $run = Invoke-TIProcess -FilePath $exe -Arguments $arguments
    $goal = "Checking for updates with $Mechanism"
    $steps = "Run this yourself and read its output: $command $($arguments -join ' ')", "Check that $command works: $command --version"
    if ($run.PSObject.Properties['NotStarted'] -and $run.NotStarted) { throw (New-TIError -Goal $goal -Problem "'$exe' could not be started. $($run.StdErr)" -NextSteps $steps) }
    $found = @{}
    $why = { $t = (@("$($run.StdErr)", "$($run.StdOut)") | Where-Object { $_.Trim() } | Select-Object -First 1); if ($t) { ($t.Trim() -split "`r?`n")[0] } else { "it ended with exit code $($run.ExitCode)" } }
    switch ($Mechanism) {
        'winget' {
            # The other two mean that nothing is installed, or that nothing has an update.
            if ($run.ExitCode -notin 0, -1978335212, -1978335189) { throw (New-TIError -Goal $goal -Problem "Exit code $($run.ExitCode): $(& $why)" -NextSteps $steps) }
            $found = ConvertFrom-TIWingetUpgradeText -Text $run.StdOut -Known $known
        }
        'npm' {
            # The exit code is 1 when there are updates. With no global folder yet, npm reports ENOENT.
            if ("$($run.StdOut)$($run.StdErr)" -match 'ENOENT') { return @{} }
            $text = "$($run.StdOut)".Trim()
            if (-not $text) { if ($run.ExitCode -eq 0) { return @{} } else { throw (New-TIError -Goal $goal -Problem "Exit code $($run.ExitCode): $(& $why)" -NextSteps $steps) } }
            $json = try { $text | ConvertFrom-Json -ErrorAction Stop } catch { throw (New-TIError -Goal $goal -Problem "npm did not answer with JSON: $(& $why)" -NextSteps $steps -ErrorRecord $_) }
            if ($json.PSObject.Properties['error'] -and $json.error.PSObject.Properties['summary']) { throw (New-TIError -Goal $goal -Problem "npm reports $($json.error.code): $($json.error.summary)" -NextSteps $steps) }
            foreach ($p in $json.PSObject.Properties) {
                $item = @($p.Value)[0]
                if ($known.Contains($p.Name) -and $item.current -and "$($item.latest)" -match '^\d' -and $item.current -ne $item.latest) {
                    $found[$p.Name] = [pscustomobject]@{ Current = [string]$item.current; Available = [string]$item.latest }
                }
            }
        }
        'uv' {
            if ($run.ExitCode -ne 0) { throw (New-TIError -Goal $goal -Problem "Exit code $($run.ExitCode): $(& $why)" -NextSteps $steps) }
            foreach ($m in [regex]::Matches("$($run.StdOut)", '(?m)^(\S+) v(\S+) \[latest: ([^\]\s]+)\]')) {
                $key = ConvertTo-TIPackageKey -Mechanism uv -Package $m.Groups[1].Value
                if ($known.Contains($key)) { $found[$key] = [pscustomobject]@{ Current = $m.Groups[2].Value; Available = $m.Groups[3].Value } }
            }
        }
        'dotnet-tool' {
            # dotnet lists what is installed, but not what is newer.
            if ($run.ExitCode -ne 0) { throw (New-TIError -Goal $goal -Problem "Exit code $($run.ExitCode): $(& $why)" -NextSteps $steps) }
            foreach ($line in ("$($run.StdOut)" -split "[`r`n]+")) {
                $cells = @($line.Trim() -split '\s+')
                if ($cells.Count -lt 2 -or -not $known.Contains($cells[0]) -or $cells[1] -notmatch '^\d') { continue }
                $versions = @(Get-TINuGetVersions -Package $cells[0])   # oldest first
                if ($cells[1] -notmatch '-') { $versions = @($versions | Where-Object { $_ -notmatch '-' }) }
                if ($versions.Count -gt 0 -and [array]::IndexOf($versions, $cells[1]) -lt $versions.Count - 1 -and $versions -contains $cells[1]) {
                    $found[$cells[0].ToLowerInvariant()] = [pscustomobject]@{ Current = $cells[1]; Available = $versions[-1] }
                }
            }
        }
    }
    return $found
}

function Find-TIToolUpdate {
    # The updates for these targets, one object for each tool and package. Failed collects package managers that could not say.
    param([object[]]$Targets = @(), [Parameter(Mandatory)][psobject]$Config, [System.Collections.IDictionary]$Failed = @{})
    foreach ($mech in $script:UpdateMechanisms) {
        $mine = @($Targets | Where-Object { $_ -and $_.Recipe.mechanism -eq $mech })
        if ($mine.Count -eq 0) { continue }
        try { $found = Get-TIManagerUpdates -Mechanism $mech -Packages @($mine | ForEach-Object { [string]$_.Recipe.package }) }
        catch { $Failed[$mech] = $_; Write-TIFallback "Could not check for updates with $mech" 'the other package managers' $_; continue }
        foreach ($t in $mine) {
            $u = $found[(ConvertTo-TIPackageKey -Mechanism $mech -Package ([string]$t.Recipe.package))]
            if (-not $u) { continue }
            $held = $t.Tool.id -in @($Config.HeldTools)
            $a = [regex]::Match($u.Current, '\d+').Value; $b = [regex]::Match($u.Available, '\d+').Value
            $major = [bool]($a -and $b -and $a -ne $b)
            $note = @(
                if ($held) { 'on hold' }
                if ($major) { 'major version' }
                if (-not $t.Recorded) { 'not installed by ToolInstall' }
            )
            $item = [pscustomobject]@{
                PSTypeName = 'ToolInstall.Update'
                Id = $t.Tool.id; Name = $t.Tool.name; Current = $u.Current; Available = $u.Available; Note = ($note -join ', ')
                Mechanism = $mech; Package = [string]$t.Recipe.package; Major = $major; Held = $held; InstalledByToolInstall = $t.Recorded
            }
            Add-Member -InputObject $item -MemberType NoteProperty -Name Target -Value $t
            Set-TIDefaultView -InputObject $item -Properties 'Id', 'Current', 'Available', 'Note'
        }
    }
}

function Set-TIDefaultView {
    # The properties that a table shows. Four at most, or PowerShell shows a list.
    param([Parameter(Mandatory)][psobject]$InputObject, [Parameter(Mandatory)][string[]]$Properties)
    $set = [System.Management.Automation.PSPropertySet]::new('DefaultDisplayPropertySet', $Properties)
    $InputObject | Add-Member -MemberType MemberSet -Name PSStandardMembers -Value ([System.Management.Automation.PSMemberInfo[]]@($set)) -PassThru
}

function Resolve-TIUpdateId {
    # A tool id, or a command that only one tool provides. Writes an error and returns nothing for anything else.
    param([Parameter(Mandatory)][string]$Name)
    $Name = $Name.Trim()
    if ($script:ToolIdIndex.ContainsKey($Name)) { return $script:ToolIdIndex[$Name].id }
    $providers = @(if ($script:CommandIndex.ContainsKey($Name)) { $script:CommandIndex[$Name] | ForEach-Object { $_.id } })
    if ($providers.Count -eq 1) { return $providers[0] }
    $hint = if ($providers.Count -gt 1) { " Several tools provide the command '$Name'; use one of these ids: $($providers -join ', ')." } else { '' }
    Write-Error -ErrorRecord (New-TIError -Goal "Looking up the tool '$Name'" -Problem "There is no catalog tool with the id '$Name'.$hint" -NextSteps "Search for the right id: Find-TIRecipe -Query '$Name'", 'Get the newest catalog, which may have it: Update-TICatalog' -Category ObjectNotFound -TargetObject $Name -ErrorId ToolIdNotFound)
}

function Get-TIUpdateCommandSpec {
    param([Parameter(Mandatory)][psobject]$Target, [psobject]$Platform = (Get-TIPlatformInfo))
    $r = $Target.Recipe
    $pkg = [string]$r.package
    $scopes = @($r.scopes | Where-Object { $_ })
    $scope = if ($Target.Scope) { $Target.Scope } elseif ($scopes.Count -gt 0 -and $scopes -notcontains 'CurrentUser') { 'AllUsers' } else { 'CurrentUser' }
    $spec = Get-TIInstallCommandSpec -Recipe $r -Scope $scope -Platform $Platform   # the same program and elevation as an install
    $spec.Arguments = [string[]]@(switch ([string]$r.mechanism) {
        'winget' {
            'upgrade', '--id', $pkg, '--exact'
            if ($r.PSObject.Properties['source'] -and $r.source -in 'winget', 'msstore') { '--source', [string]$r.source }
            '--accept-package-agreements', '--accept-source-agreements'
        }
        'npm'         { 'install', '-g', "$(ConvertTo-TIPackageKey -Mechanism npm -Package $pkg)@latest" }
        'uv'          { 'tool', 'upgrade', (ConvertTo-TIPackageKey -Mechanism uv -Package $pkg) }
        'dotnet-tool' { 'tool', 'update', '--global', $pkg }
    })
    return $spec
}

function Get-TIUpdateBlocker {
    # Why a tool cannot be updated from this window, or $null: the update would close the program that runs it.
    param([Parameter(Mandatory)][psobject]$Update)
    if ($Update.Package -eq 'Microsoft.PowerShell' -and $PSVersionTable.PSVersion.Major -ge 6) {
        return [pscustomobject]@{ Problem = "This window runs PowerShell $($PSVersionTable.PSVersion), and the update would close it."; NextSteps = @('Close all PowerShell 7 windows', 'In Windows PowerShell or Command Prompt, run: winget upgrade --id Microsoft.PowerShell --exact') }
    }
    if ($Update.Package -eq 'Microsoft.WindowsTerminal' -and $env:WT_SESSION) {
        return [pscustomobject]@{ Problem = 'This window runs in Windows Terminal, and the update would close it.'; NextSteps = @('Close Windows Terminal', 'Press Windows+R, enter conhost powershell, and run there: winget upgrade --id Microsoft.WindowsTerminal --exact') }
    }
    return $null
}

function Invoke-TIToolUpdate {
    # Runs one update and checks that the tool still works. Whether the version changed is checked later, for all at once.
    param([Parameter(Mandatory)][psobject]$Update, [Parameter(Mandatory)][string]$Label)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $plat = Get-TIPlatformInfo
    $t = $Update.Target
    $result = [pscustomobject]@{
        PSTypeName = 'ToolInstall.UpdateResult'
        Id = $Update.Id; Name = $Update.Name; Status = 'Updated'; From = $Update.Current; To = $Update.Available; Message = $null; Mechanism = $Update.Mechanism; Package = $Update.Package; NextSteps = @()
    }
    $ran = @()
    $auditResult = 'Ok'
    $blocker = Get-TIUpdateBlocker -Update $Update
    if ($blocker) {
        $result.Status = 'Skipped'; $result.Message = $blocker.Problem; $result.NextSteps = $blocker.NextSteps; $auditResult = 'Blocked'
    } else {
        $spec = Get-TIUpdateCommandSpec -Target $t -Platform $plat
        $passthrough = $Update.Mechanism -eq 'winget' -and -not $spec.NeedsElevatedCaller -and (Test-TIInstallPassthrough)
        if ($passthrough) { & (Get-TIConsoleAdapter).WriteLine "ToolInstall: $Label" }
        $download = {
            Invoke-TIProcess -FilePath $spec.FilePath -Arguments $spec.Arguments -Elevate:($spec.NeedsElevatedCaller) -ElevationMethod $spec.ElevationMethod -Progress @{ Activity = 'ToolInstall: updating'; Status = $Label; Percent = 0 } -Passthrough:$passthrough
        }
        $run = & $download
        if ($Update.Mechanism -eq 'winget' -and $run.ExitCode -eq -1978335224) {   # 0x8a150008
            Write-TIFallback "The download of '$($Update.Name)' failed (0x8a150008)" 'a second try'
            $run = & $download
        }
        $ran = @([ordered]@{ command = $spec.FilePath; args = @($spec.Arguments); exitCode = $run.ExitCode; elevated = $run.Elevated })
        $failure = $null
        if ($run.PSObject.Properties['Cancelled'] -and $run.Cancelled) {
            $failure = 'Windows asked for administrator permission, and it was declined.'; $auditResult = 'Cancelled'
            $result.NextSteps = @("Run Update-Tool $($Update.Id) and answer Yes when Windows asks", 'Or ask an administrator of this PC to run it')
        } elseif ($run.PSObject.Properties['Refused'] -and $run.Refused) {
            $failure = $run.StdErr; $auditResult = 'Blocked'
            $result.NextSteps = @("Open PowerShell as administrator and run: Update-Tool $($Update.Id)")
        } elseif ($Update.Mechanism -eq 'winget' -and $run.ExitCode -eq -1978334967) {   # 0x8a150109
            $result.Message = 'The update is installed, but Windows must restart to finish it (0x8a150109).'
            $result.NextSteps = @('Save your work and restart Windows')
        } elseif ($run.ExitCode -notin 0, -1978335189) {   # 0x8a15002b: nothing newer after all, which the check at the end reports
            $auditResult = 'Failed'
            $text = "$($run.StdErr)`n$($run.StdOut)"
            $failure = if (($Update.Mechanism -eq 'winget' -and $run.ExitCode -in -1978334975, -1978334973, -1978334959) -or $text -match 'EBUSY|EPERM|being used by another process|os error 32') {
                "$($Update.Name) is in use, so its files could not be replaced (exit code $($run.ExitCode))."
                $result.NextSteps = @("Close $($Update.Name) and every window that runs it", "Find what still runs: Get-Process $(@($t.Tool.commands)[0])", "Run Update-Tool $($Update.Id)")
            } elseif ($Update.Mechanism -eq 'winget' -and $run.ExitCode -eq -1978335107) {   # 0x8a15007d
                'winget will not update this tool from an administrator window, because it is installed for one user (0x8a15007d).'
                $result.NextSteps = @("Open a normal PowerShell window and run: Update-Tool $($Update.Id)")
            } else {
                $lines = @($text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '\w' } | Select-Object -Last 3)
                "$($Update.Mechanism) ended with exit code $($run.ExitCode). $($lines -join ' ')".Trim()
                $result.NextSteps = @("Run it yourself and read all of its output: $([System.IO.Path]::GetFileNameWithoutExtension($spec.FilePath)) $($spec.Arguments -join ' ')")
            }
        }
        if ($failure) {
            $result.Status = 'Failed'; $result.Message = $failure
        } else {
            $here = Test-TIToolInstalled -Tool $t.Tool
            $path = if ($here.Installed) { $here.Path } else {
                $b = Find-TIBinary -CommandName (@($t.Tool.commands)[0]) -Recipe $t.Recipe -Scope $(if ($t.Scope) { $t.Scope } else { 'CurrentUser' })
                if ($b) { $b.Path } else { $null }
            }
            $check = if ($path) { Invoke-TIVerifyCommand -Tool $t.Tool -BinaryPath $path -PlannedArch 'any' -Platform $plat } else { [pscustomobject]@{ Passed = $false; Error = 'Its command was not found.' } }
            if (-not $check.Passed) {
                $result.Status = 'Failed'; $auditResult = 'Failed'
                $result.Message = "The update ran, but the tool did not pass its check afterwards. $($check.Error)".Trim()
                $result.NextSteps = @("Open a new window and run it: $(@($t.Tool.commands)[0])", "If it does not work, repair it: Install-Tool $($Update.Id)")
            }
        }
    }
    Write-TIAuditEntry -Command $Update.Id -ConsentMode 'Explicit' -Decision 'Update' -CommandsRun $ran -Result $auditResult -ErrorMessage $result.Message -DurationMs ([int]$sw.ElapsedMilliseconds)
    return $result
}

# ---- The weekly notice ----

function Get-TIUpdateStatePath { return (Join-Path (Get-TIDataDir) "updates-$((Get-TIPlatformInfo).OS).json") }
function Get-TIUnixTime { return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

function Get-TIUpdateState {
    $s = Read-TIJsonHashtable -Path (Get-TIUpdateStatePath)
    return @{ next = [long]$s['next']; ids = @($s['ids'] | Where-Object { $_ }); shown = [bool]$s['shown'] }
}

function Save-TIUpdateCheck {
    # Runs in the background process. A failed check leaves the earlier "next", a day after it started.
    $cfg = Get-TIEffectiveConfig -Refresh
    if ($cfg.UpdateNotices -eq 'Off') { return }
    $failed = @{}
    $updates = @(Find-TIToolUpdate -Targets @(Get-TIUpdateTargets -Config $cfg) -Config $cfg -Failed $failed | Where-Object { -not $_.Held })
    if ($updates.Count -eq 0 -and $failed.Count -gt 0) { return }   # each failure is in the log
    Write-TIJsonFile -Path (Get-TIUpdateStatePath) -Data @{ next = (Get-TIUnixTime) + 7 * 86400; ids = @($updates | ForEach-Object { $_.Id } | Select-Object -Unique); shown = $false }
}

function Start-TIUpdateCheck {
    if ($script:UpdateCheckOverride) { & $script:UpdateCheckOverride; return }
    $manifest = (Join-Path $script:ModuleRoot 'ToolInstall.psd1').Replace("'", "''")
    $code = "Import-Module '$manifest'; & (Get-Module ToolInstall) { Save-TIUpdateCheck }"
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = Get-TIHostPath
    Set-TIProcessArguments -StartInfo $psi -Arguments @('-NoProfile', '-NonInteractive', '-NoLogo', '-Command', $code)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    try { $p.PriorityClass = 'BelowNormal' } catch { Write-TIFallback 'Could not lower the priority of the background check' 'normal priority' $_ }
    $p.Dispose()
}

function Test-TICommandLineSession {
    # Whether PowerShell was started to run one command or script, and not for someone to type in.
    param([string[]]$Arguments = [Environment]::GetCommandLineArgs())
    $rest = @($Arguments | Select-Object -Skip 1)
    if (@($rest | Where-Object { $_ -match '^[-/]noe' }).Count -gt 0) { return $false }
    return (@($rest | Where-Object { $_ -match '^[-/](c|command|f|file|e|ec|enc\w*)$' -or $_ -match '\.ps1$' }).Count -gt 0)
}

function Show-TIUpdateNotice {
    # Called as a session starts. Shows what the last check found, once, or starts a check when a week has passed.
    try {
        $cfg = Get-TIEffectiveConfig
        if ($cfg.UpdateNotices -eq 'Off' -or -not (Test-TIInteractive) -or (Test-TICommandLineSession)) { return }
        $state = Get-TIUpdateState
        $now = Get-TIUnixTime
        if ($now -ge $state.next -or $state.next -gt $now + 8 * 86400) {
            # Never from an administrator window: the check would run the package managers as administrator.
            if ((Get-TIPlatformInfo).IsElevated -or @(Get-TIRecordedInstalls).Count -eq 0) { return }
            Write-TIJsonFile -Path (Get-TIUpdateStatePath) -Data @{ next = $now + 86400; ids = @(); shown = $false }
            Start-TIUpdateCheck
            return
        }
        $ids = @($state.ids | Where-Object { $_ -notin @($cfg.HeldTools) })
        if ($state.shown -or $ids.Count -eq 0) { return }
        $names = if ($ids.Count -gt 5) { "$(@($ids | Select-Object -First 5) -join ', ') and $($ids.Count - 5) more" } else { $ids -join ', ' }
        $what = if ($ids.Count -eq 1) { '1 tool has an update' } else { "$($ids.Count) tools have updates" }
        & (Get-TIConsoleAdapter).WriteLine "ToolInstall: ${what}: $names. Run Get-TIUpdate to see, or Update-Tool to update."
        Write-TIJsonFile -Path (Get-TIUpdateStatePath) -Data @{ next = $state.next; ids = $state.ids; shown = $true }
    } catch { Write-TIFallback 'Update notice failed' 'no notice' $_ }
}

function Remove-TIUpdateNotice {
    # Updated tools need no notice.
    param([string[]]$Ids = @())
    $state = Get-TIUpdateState
    if ($Ids.Count -eq 0 -or $state.next -eq 0) { return }
    try { Write-TIJsonFile -Path (Get-TIUpdateStatePath) -Data @{ next = $state.next; ids = @($state.ids | Where-Object { $_ -notin $Ids }); shown = $state.shown } }
    catch { Write-TIFallback 'Could not save the update state' 'the old state' $_ }
}
