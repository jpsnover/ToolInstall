# Post-install setup: steps a tool needs after its binary works (identity, sign-in, shell init, services,
# first-run downloads). Each step has a cheap check, so ToolInstall only asks for what is missing.
# Secrets never pass through this file: sign-in always runs inside the tool's own flow, in the foreground.

#region Storage: setup profile (remembered non-secret answers) and setup state (done, pending, skipped)

function Get-TISetupProfilePath {
    return Join-Path (Get-TIDataDir) 'setup-profile.json'
}

function Get-TISetupStatePath {
    return Join-Path (Get-TIDataDir) 'setup-state.json'
}

function Read-TIJsonHashtable {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    if (-not (Test-TISafeCatalogPath -Path $Path)) { return @{} }
    try {
        $data = ConvertFrom-TIJsonHashtable -Json (Get-Content -LiteralPath $Path -Raw -Encoding utf8 -ErrorAction Stop)
        if ($data -is [System.Collections.IDictionary]) { return $data }
    } catch {
        Write-TIFallback "Ignoring unreadable '$Path'" 'starting with an empty file' $_ -ShowOnce
    }
    return @{}
}

function Write-TIJsonFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Data)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (-not (Test-TISafeCatalogPath -Path $Path)) {
        throw (New-TIError -Goal "Saving '$(Split-Path -Leaf $Path)'" -Problem "'$Path' is on a network share, or other accounts can change it, so writing there is not safe." -NextSteps @(
            "See who can change it: Get-Acl '$dir' | Format-List"
            'Check that TOOLINSTALL_DATA_DIR, if it is set, points to a folder of your own on this PC') -ErrorId UnsafePath -Category SecurityError -TargetObject $Path)
    }
    $tmp = "$Path.tmp.$([Guid]::NewGuid().ToString('N'))"
    [System.IO.File]::WriteAllText($tmp, ($Data | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-TISetupProfileData {
    $data = Read-TIJsonHashtable -Path (Get-TISetupProfilePath)
    $answers = @{}
    foreach ($k in $data.Keys) {
        if ($null -ne $data[$k] -and -not [string]::IsNullOrWhiteSpace([string]$data[$k])) { $answers[$k] = [string]$data[$k] }
    }
    return $answers
}

function Save-TISetupProfileData {
    param([Parameter(Mandatory)][hashtable]$Answers)
    $sorted = [ordered]@{}
    foreach ($k in ($Answers.Keys | Sort-Object)) { $sorted[$k] = $Answers[$k] }
    Write-TIJsonFile -Path (Get-TISetupProfilePath) -Data $sorted
}

function Get-TISetupState {
    return (Read-TIJsonHashtable -Path (Get-TISetupStatePath))
}

function Set-TISetupState {
    param(
        [Parameter(Mandatory)][string]$ToolId,
        [Parameter(Mandatory)][string]$StepId,
        [Parameter(Mandatory)][ValidateSet('done', 'pending', 'skipped', 'failed')][string]$Status
    )
    $state = Get-TISetupState
    if (-not $state.ContainsKey($ToolId) -or $state[$ToolId] -isnot [System.Collections.IDictionary]) { $state[$ToolId] = @{} }
    $state[$ToolId][$StepId] = @{ status = $Status; date = [DateTime]::UtcNow.ToString('yyyy-MM-dd') }
    try { Write-TIJsonFile -Path (Get-TISetupStatePath) -Data $state } catch { Write-TIFallback 'Could not save setup state' 'checking the step again next time' $_ }
}

#endregion

#region Reading step declarations

function Get-TIToolSetupSteps {
    param([psobject]$Tool, [string[]]$When)
    if ($null -eq $Tool -or $null -eq $Tool.PSObject.Properties['setup'] -or $null -eq $Tool.setup) { return @() }
    $steps = @($Tool.setup | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace($_.id) })
    if ($When) { $steps = @($steps | Where-Object { (Get-TISetupWhen -Step $_) -in $When }) }
    # A step with unlessCommand does not apply on a machine that has that command.
    return @($steps | Where-Object { -not $_.unlessCommand -or -not (Test-TICommandInstalled -CommandName $_.unlessCommand) })
}

function Get-TISetupWhen {
    param([Parameter(Mandatory)][psobject]$Step)
    if ($Step.PSObject.Properties['when'] -and $Step.when) { return [string]$Step.when }
    if ($Step.kind -eq 'auth') { return 'onFailure' }
    if ($Step.kind -in @('shellInit', 'service')) { return 'beforeResume' }
    return 'install'
}

function Test-TISetupFlag {
    param([psobject]$Object, [string]$Name, [bool]$Default = $false)
    if ($null -eq $Object -or $null -eq $Object.PSObject.Properties[$Name] -or $null -eq $Object.$Name) { return $Default }
    return [bool]$Object.$Name
}

function Get-TISetupFailurePatterns {
    param([Parameter(Mandatory)][psobject]$Step)
    if ($null -eq $Step.PSObject.Properties['failurePatterns']) { return @() }
    return @($Step.failurePatterns | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

#endregion

#region Running commands

function Resolve-TISetupExecutable {
    param([Parameter(Mandatory)][string]$Command)
    $expanded = Expand-TIPath -Path $Command
    if ([System.IO.Path]::IsPathRooted($expanded)) {
        if (Test-Path -LiteralPath $expanded -PathType Leaf) { return $expanded }
        return $null
    }
    $prevBypass = $script:BypassHandler
    $script:BypassHandler = $true
    try {
        $cmd = Get-Command -Name $expanded -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd) { return $cmd.Source }
    } finally {
        $script:BypassHandler = $prevBypass
    }
    return $null
}

function Expand-TISetupArguments {
    param([object[]]$Arguments, [hashtable]$Values = @{})
    $out = foreach ($a in @($Arguments)) {
        if ($null -eq $a) { continue }
        $text = [string]$a
        foreach ($k in $Values.Keys) { $text = $text.Replace("{$k}", [string]$Values[$k]) }
        $text
    }
    return @($out)
}

function Invoke-TISetupCommand {
    # Runs one setup command. Interactive commands run in the foreground with the terminal attached and
    # nothing captured; others are captured. Machine-scope commands go through the elevation path.
    param(
        [Parameter(Mandatory)][psobject]$Spec,
        [hashtable]$Values = @{},
        [switch]$Interactive,
        [switch]$Elevate
    )

    $cmdArgs = @(Expand-TISetupArguments -Arguments @($Spec.args) -Values $Values)
    $detach = Test-TISetupFlag -Object $Spec -Name 'detach'

    if ($null -ne $script:SetupCommandOverride) {
        return (& $script:SetupCommandOverride ([string]$Spec.command) $cmdArgs ([bool]$Interactive) ([bool]$Elevate) $detach)
    }

    $exe = Resolve-TISetupExecutable -Command ([string]$Spec.command)
    if ($null -eq $exe) {
        return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = "Command '$($Spec.command)' was not found."; NotFound = $true }
    }

    if ($detach) {
        try {
            $startArgs = @{ FilePath = $exe; WindowStyle = 'Hidden'; ErrorAction = 'Stop' }
            if ($cmdArgs.Count -gt 0) { $startArgs['ArgumentList'] = $cmdArgs }   # Windows PowerShell rejects an empty list
            $null = Start-Process @startArgs
            return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        } catch {
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = $_.Exception.Message }
        }
    }

    if ($Interactive -and -not $Elevate) {
        $prevBypass = $script:BypassHandler
        $script:BypassHandler = $true
        try {
            & $exe @cmdArgs
            return [pscustomobject]@{ ExitCode = $LASTEXITCODE; StdOut = ''; StdErr = '' }
        } catch {
            return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = $_.Exception.Message }
        } finally {
            $script:BypassHandler = $prevBypass
        }
    }

    $method = if ($Elevate) { if ((-not $IsWindows) -or (Test-TIWindowsSudoEnabled)) { 'sudo' } else { 'RunAs' } } else { 'none' }
    return (Invoke-TIProcess -FilePath $exe -Arguments $cmdArgs -Elevate:$Elevate -ElevationMethod $method)
}

function Format-TISetupCommandLine {
    param([psobject]$Spec, [hashtable]$Values = @{})
    $parts = @([string]$Spec.command) + @(Expand-TISetupArguments -Arguments @($Spec.args) -Values $Values | ForEach-Object { if ($_ -match '\s') { "'$_'" } else { $_ } })
    return ($parts -join ' ')
}

#endregion

#region Checks

function Test-TISetupCheck {
    # True when the step is already done. A step with no check is treated as not done.
    param([Parameter(Mandatory)][psobject]$Step)

    if ($Step.kind -eq 'shellInit') {
        $line = [string]$Step.sessionInit
        return (-not [string]::IsNullOrWhiteSpace($line) -and (Test-TIProfileBlockLine -Line $line))
    }
    if ($null -eq $Step.PSObject.Properties['check'] -or $null -eq $Step.check) { return $false }

    foreach ($check in @($Step.check)) {
        # A path check passes when the file exists (for tools that keep their sign-in in a file).
        if ($check.PSObject.Properties['path'] -and $check.path) {
            if (-not (Test-Path -LiteralPath (Expand-TIPath -Path ([string]$check.path)) -PathType Leaf)) { return $false }
            continue
        }
        $res = Invoke-TISetupCommand -Spec $check
        if ($null -eq $res -or ($res.PSObject.Properties['NotFound'] -and $res.NotFound)) { return $false }
        $expect = if ($check.PSObject.Properties['expect'] -and $check.expect) { [string]$check.expect } else { 'exit0' }
        $ok = switch ($expect) {
            'nonEmpty' { $res.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$res.StdOut) }
            'match'    { $res.ExitCode -eq 0 -and ([string]$res.StdOut -match [string]$check.pattern) }
            default    { $res.ExitCode -eq 0 }
        }
        if (-not $ok) { return $false }
    }
    return $true
}

#endregion

#region Inputs and suggestions

function Get-TIOSDisplayName {
    if ($null -ne $script:OSDisplayNameOverride) { return [string](& $script:OSDisplayNameOverride) }
    if ($null -ne $script:CachedOSDisplayName) { return $script:CachedOSDisplayName }
    $name = $null
    if ($IsWindows) {
        try { $name = (Get-LocalUser -Name $env:USERNAME -ErrorAction Stop).FullName } catch { Write-TIFallback 'Get-LocalUser did not give your display name' 'the next way to find it' $_ }
        if ([string]::IsNullOrWhiteSpace($name)) {
            try {
                Add-Type -AssemblyName System.DirectoryServices.AccountManagement -ErrorAction Stop
                $name = [System.DirectoryServices.AccountManagement.UserPrincipal]::Current.DisplayName
            } catch { Write-TIFallback 'Windows did not give your display name' 'no suggestion for your name' $_ }
        }
    } else {
        try {
            $entry = (& getent passwd $env:USER 2>$null)
            if ($entry) { $name = ($entry -split ':')[4] -split ',' | Select-Object -First 1 }
        } catch { Write-TIFallback 'getent did not give your display name' 'no suggestion for your name' $_ }
    }
    $script:CachedOSDisplayName = if ([string]::IsNullOrWhiteSpace($name)) { '' } else { $name.Trim() }
    return $script:CachedOSDisplayName
}

function Get-TISetupSuggestion {
    # Returns @{ Value; Source } for one suggestion source, or $null when it has nothing.
    param([Parameter(Mandatory)][string]$Source)

    $value = $null
    $label = $null
    switch -Regex ($Source) {
        '^os:displayName$' {
            $value = Get-TIOSDisplayName
            $label = 'your OS account name'
        }
        '^git:(.+)$' {
            $key = $Matches[1]
            $res = Invoke-TISetupCommand -Spec ([pscustomobject]@{ command = 'git'; args = @('config', '--global', $key) })
            if ($res.ExitCode -eq 0) { $value = ([string]$res.StdOut).Trim() }
            $label = "your current git $key"
        }
        '^tool:gh:noreplyEmail$' {
            $res = Invoke-TISetupCommand -Spec ([pscustomobject]@{ command = 'gh'; args = @('api', 'user', '--jq', '"\(.id)+\(.login)@users.noreply.github.com"') })
            if ($res.ExitCode -eq 0) { $value = ([string]$res.StdOut).Trim().Trim('"') }
            $label = 'GitHub noreply address'
        }
        '^env:(.+)$' {
            $value = [Environment]::GetEnvironmentVariable($Matches[1])
            $label = "`$env:$($Matches[1])"
        }
    }
    if ([string]::IsNullOrWhiteSpace($value)) { return $null }
    return [pscustomobject]@{ Value = $value.Trim(); Source = $label }
}

function Get-TISetupProfileKey {
    param([Parameter(Mandatory)][psobject]$Tool, [Parameter(Mandatory)][psobject]$InputDef)
    if ($InputDef.PSObject.Properties['profileKey'] -and $InputDef.profileKey) { return [string]$InputDef.profileKey }
    return "$($Tool.id).$($InputDef.name)"
}

function Resolve-TISetupInputs {
    # Saved answer first; otherwise the first suggestion source that has a value; otherwise empty.
    param([Parameter(Mandatory)][psobject]$Tool, [Parameter(Mandatory)][psobject]$Step, [hashtable]$ProfileData)

    if ($null -eq $ProfileData) { $ProfileData = Get-TISetupProfileData }
    $resolved = foreach ($in in @($Step.inputs | Where-Object { $_ })) {
        $key = Get-TISetupProfileKey -Tool $Tool -InputDef $in
        $value = $null; $source = 'not set'; $saved = $false
        if ($ProfileData.ContainsKey($key)) {
            $value = $ProfileData[$key]; $source = 'saved answer'; $saved = $true
        } else {
            foreach ($src in @($in.suggest | Where-Object { $_ })) {
                $s = Get-TISetupSuggestion -Source ([string]$src)
                if ($null -ne $s) { $value = $s.Value; $source = $s.Source; break }
            }
        }
        [pscustomobject]@{
            Name       = [string]$in.name
            Prompt     = if ($in.prompt) { [string]$in.prompt } else { [string]$in.name }
            ProfileKey = $key
            Value      = $value
            Source     = $source
            Saved      = $saved
            Public     = (Test-TISetupFlag -Object $in -Name 'public')
        }
    }
    return @($resolved)
}

#endregion

#region Plan items

function New-TISetupPlanItems {
    # Setup steps for one plan step, with inputs resolved for display in the consent prompt.
    param([Parameter(Mandatory)][psobject]$Tool, [psobject]$Config = (Get-TIEffectiveConfig))

    if ($Config.PSObject.Properties['Setup'] -and $Config.Setup -eq 'Skip') { return @() }
    $steps = @(Get-TIToolSetupSteps -Tool $Tool)
    if ($steps.Count -eq 0) { return @() }
    $profileData = Get-TISetupProfileData

    $items = foreach ($s in $steps) {
        $when = Get-TISetupWhen -Step $s
        $inputs = if ($when -ne 'onFailure') { Resolve-TISetupInputs -Tool $Tool -Step $s -ProfileData $profileData } else { @() }
        [pscustomobject]@{
            PSTypeName  = 'ToolInstall.SetupItem'
            ToolId      = $Tool.id
            Id          = [string]$s.id
            Kind        = [string]$s.kind
            When        = $when
            Description = if ($s.description) { [string]$s.description } else { [string]$s.id }
            Interactive = (Test-TISetupFlag -Object $s -Name 'interactive')
            Machine     = ($s.PSObject.Properties['scope'] -and $s.scope -eq 'machine')
            Inputs      = @($inputs)
            Commands    = @(foreach ($r in @($s.run | Where-Object { $_ })) { Format-TISetupCommandLine -Spec $r })
            Step        = $s
        }
    }
    return @($items)
}

function Test-TISetupItemTimerSafe {
    # Whether a plan's setup item may proceed on the auto-consent timer: not interactive, and every
    # input comes from a saved answer.
    param([Parameter(Mandatory)][psobject]$Item)
    if ($Item.When -eq 'onFailure') { return $true }
    if ($Item.Interactive) { return $false }
    foreach ($in in @($Item.Inputs)) { if (-not $in.Saved) { return $false } }
    return $true
}

#endregion

#region Running a step

function Read-TISetupInputValues {
    # Fills missing values by asking. Returns a hashtable of name -> value, or $null when the user left one blank.
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Inputs, [switch]$AskAll)
    $values = @{}
    $adapter = Get-TIConsoleAdapter
    foreach ($in in $Inputs) {
        $value = $in.Value
        if ($AskAll -or [string]::IsNullOrWhiteSpace($value)) {
            if (-not (Test-TIInteractive)) { return $null }
            if ($in.Public) { & $adapter.WriteLine "  Note: $($in.Prompt) will be visible to others." }
            $hint = if ([string]::IsNullOrWhiteSpace($value)) { '' } else { " [$value]" }
            & $adapter.FlushInput
            $answer = & $adapter.ReadLine "$($in.Prompt)$hint"
            if (-not [string]::IsNullOrWhiteSpace($answer)) {
                $value = $answer.Trim()
                $in.Value = $value
                $in.Source = 'your answer'
            }
        }
        if ([string]::IsNullOrWhiteSpace($value)) { return $null }
        $values[$in.Name] = $value
    }
    return $values
}

function Invoke-TISetupStep {
    # Runs one setup step if its check says it is needed. Returns @{ Id; Result; Message } where Result is
    # ok, alreadyDone, skipped, pending or failed.
    param(
        [Parameter(Mandatory)][psobject]$Tool,
        [Parameter(Mandatory)][psobject]$Step,
        [object[]]$Inputs = $null,
        [switch]$Force,
        [psobject]$Config = (Get-TIEffectiveConfig)
    )

    $id = [string]$Step.id
    $result = { param($r, $m) [pscustomobject]@{ Id = $id; Result = $r; Message = $m } }

    if ($Config.PSObject.Properties['Setup'] -and $Config.Setup -eq 'Skip') {
        return (& $result 'skipped' 'Setup is turned off (Setup = Skip).')
    }

    if (-not $Force -and (Test-TISetupCheck -Step $Step)) {
        Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'done'
        return (& $result 'alreadyDone' $null)
    }

    $interactive = Test-TISetupFlag -Object $Step -Name 'interactive'
    $machine = ($Step.PSObject.Properties['scope'] -and $Step.scope -eq 'machine')
    if ($interactive -and -not (Test-TIInteractive)) {
        Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'pending'
        return (& $result 'pending' 'Needs a person at the terminal.')
    }

    if ($machine -and (Get-TIElevationType) -eq 'Standard') {
        if (-not (Test-TIInteractive)) {
            Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'pending'
            return (& $result 'pending' 'Needs an administrator, and no person is present.')
        }
        $adapter = Get-TIConsoleAdapter
        & $adapter.WriteLine "ToolInstall: '$($Step.description)' needs an administrator. You are signed in as a standard user, so Windows will ask for an administrator's name and password."
    }

    if ($null -eq $Inputs) { $Inputs = @(Resolve-TISetupInputs -Tool $Tool -Step $Step) }
    $Inputs = @($Inputs | Where-Object { $null -ne $_ })
    $values = @{}
    if ($Inputs.Count -gt 0) {
        $values = Read-TISetupInputValues -Inputs @($Inputs)
        if ($null -eq $values) {
            Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'pending'
            return (& $result 'pending' 'A required answer was left blank.')
        }
    }

    if ($Step.kind -eq 'shellInit') {
        $line = [string]$Step.sessionInit
        $applied = Invoke-TISessionInitLine -Line $line
        $persisted = Add-TIProfileBlockLine -Line $line
        if ($applied -and $persisted) {
            Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'done'
            if ($Step.PSObject.Properties['unlessCommand'] -and $Step.unlessCommand) {
                & (Get-TIConsoleAdapter).WriteLine "ToolInstall: '$($Step.unlessCommand)' now starts $($Tool.name). The alias is in $(Get-TIProfilePath)."
            }
            return (& $result 'ok' "Added to $(Get-TIProfilePath).")
        }
        Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'failed'
        return (& $result 'failed' 'Shell init could not be applied.')
    }

    foreach ($spec in @($Step.run | Where-Object { $_ })) {
        $res = Invoke-TISetupCommand -Spec $spec -Values $values -Interactive:$interactive -Elevate:$machine
        if ($res.PSObject.Properties['Cancelled'] -and $res.Cancelled) {
            Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'pending'
            return (& $result 'pending' 'Elevation was declined.')
        }
        if ($res.ExitCode -ne 0) {
            Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'failed'
            return (& $result 'failed' "'$(Format-TISetupCommandLine -Spec $spec)' exited with $($res.ExitCode).")
        }
    }

    if ($Step.PSObject.Properties['ready'] -and $null -ne $Step.ready) {
        if (-not (Wait-TISetupReady -Step $Step)) {
            Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'failed'
            return (& $result 'failed' 'Timed out waiting for it to become ready.')
        }
    } elseif ($null -ne $Step.PSObject.Properties['check'] -and $null -ne $Step.check -and -not (Test-TISetupCheck -Step $Step)) {
        Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'failed'
        return (& $result 'failed' 'The step ran, but its check still fails.')
    }

    # Remember the answers so the next machine, or the next tool that shares them, asks nothing.
    if ($Inputs.Count -gt 0) {
        $profileData = Get-TISetupProfileData
        foreach ($in in @($Inputs)) { if (-not [string]::IsNullOrWhiteSpace($in.Value)) { $profileData[$in.ProfileKey] = $in.Value } }
        try { Save-TISetupProfileData -Answers $profileData } catch { Write-TIFallback 'Could not save setup profile' 'asking for your answers again next time' $_ -Show }
    }

    Set-TISetupState -ToolId $Tool.id -StepId $id -Status 'done'
    return (& $result 'ok' $null)
}

function Wait-TISetupReady {
    # Polls the step's ready check until it passes or the timeout runs out.
    param([Parameter(Mandatory)][psobject]$Step)
    $ready = $Step.ready
    $timeout = if ($ready.PSObject.Properties['timeoutSec'] -and $ready.timeoutSec) { [int]$ready.timeoutSec } else { 60 }
    $probe = [pscustomobject]@{ id = "$($Step.id).ready"; kind = 'check'; check = @($ready.check) }
    $adapter = Get-TIConsoleAdapter
    $deadline = [DateTime]::UtcNow.AddSeconds($timeout)
    & $adapter.WriteLine "ToolInstall: waiting up to ${timeout}s for $($Step.description)..."
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-TISetupCheck -Step $probe) { return $true }
        & $adapter.SleepMs 2000
    }
    return $false
}

function Invoke-TIPlanSetup {
    # Runs the install-time and before-resume setup for one installed plan step. Returns the results.
    param([Parameter(Mandatory)][psobject]$PlanStep, [switch]$Skip, [psobject]$Config = (Get-TIEffectiveConfig))

    $results = [System.Collections.Generic.List[psobject]]::new()
    foreach ($item in @($PlanStep.Setup | Where-Object { $_ -and $_.When -in @('install', 'beforeResume') })) {
        if ($Skip -or ($item.PSObject.Properties['Skipped'] -and $item.Skipped)) {
            $state = if ($Skip) { 'skipped' } else { 'pending' }
            Set-TISetupState -ToolId $item.ToolId -StepId $item.Id -Status $state
            $results.Add([pscustomobject]@{ Id = $item.Id; Result = $state; Message = 'Not run during this install.' })
            continue
        }
        $r = Invoke-TISetupStep -Tool $PlanStep.Tool -Step $item.Step -Inputs $item.Inputs -Config $Config
        $results.Add($r)
        if ($r.Result -in @('failed', 'pending')) {
            Write-TIProblem -Goal "Setting up $($PlanStep.ToolName): $($item.Description)" -Problem "The step '$($item.Id)' is $($r.Result). $($r.Message)" -NextSteps "Run Invoke-TISetup $($PlanStep.Command) to do it now", "See every step of this tool: Get-TISetup $($PlanStep.Command)"
        }
    }
    return $results.ToArray()
}

#endregion

#region Shell init and the managed profile block

$script:ProfileBlockStart = '# >>> ToolInstall managed: do not edit inside this block >>>'
$script:ProfileBlockEnd = '# <<< ToolInstall managed <<<'

function Get-TIProfilePath {
    if (-not [string]::IsNullOrWhiteSpace($env:TOOLINSTALL_PROFILE_PATH)) { return $env:TOOLINSTALL_PROFILE_PATH }
    return $PROFILE
}

function Get-TIProfileBlockLines {
    $path = Get-TIProfilePath
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return @() }
    $inside = $false
    $lines = foreach ($l in (Read-TIProfileFile -Path $path).Lines) {
        if ($l -eq $script:ProfileBlockStart) { $inside = $true; continue }
        if ($l -eq $script:ProfileBlockEnd) { $inside = $false; continue }
        if ($inside) { $l }
    }
    return @($lines)
}

function Test-TIProfileBlockLine {
    param([Parameter(Mandatory)][string]$Line)
    return (@(Get-TIProfileBlockLines) -contains $Line)
}

function Set-TIProfileBlock {
    # Rewrites the managed block with the given lines; an empty list removes the block.
    param([string[]]$Lines = @())
    $path = Get-TIProfilePath
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    $file = Read-TIProfileFile -Path $path
    $kept = [System.Collections.Generic.List[string]]::new()
    $inside = $false
    foreach ($l in $file.Lines) {
        if ($l -eq $script:ProfileBlockStart) { $inside = $true; continue }
        if ($l -eq $script:ProfileBlockEnd) { $inside = $false; continue }
        if (-not $inside) { $kept.Add($l) }
    }
    while ($kept.Count -gt 0 -and [string]::IsNullOrWhiteSpace($kept[$kept.Count - 1])) { $kept.RemoveAt($kept.Count - 1) }
    if (@($Lines).Count -gt 0) {
        if ($kept.Count -gt 0) { $kept.Add('') }
        $kept.Add($script:ProfileBlockStart)
        foreach ($l in $Lines) { $kept.Add($l) }
        $kept.Add($script:ProfileBlockEnd)
    }
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Write-TIProfileFile -Path $path -Lines $kept.ToArray() -Encoding $file.Encoding
    return $true
}

function Add-TIProfileBlockLine {
    param([Parameter(Mandatory)][string]$Line)
    $lines = @(Get-TIProfileBlockLines)
    if ($lines -contains $Line) { return $true }
    try { return (Set-TIProfileBlock -Lines (@($lines) + $Line)) } catch {
        Write-TIFallback 'Could not update profile block' 'this window only' $_ -Show
        return $false
    }
}

function Add-TIStandInAlias {
    # For a stand-in that is already installed: puts it on PATH, where the alias looks for it, then adds the alias.
    param([Parameter(Mandatory)][psobject]$Tool, [Parameter(Mandatory)][string]$Path, [psobject]$Config = (Get-TIEffectiveConfig))
    if ($Config.PSObject.Properties['Setup'] -and $Config.Setup -eq 'Skip') { return }
    foreach ($s in @(Get-TIToolSetupSteps -Tool $Tool | Where-Object { $_.unlessCommand })) {
        $dir = Split-Path -Parent $Path
        $null = Add-TISessionPath -Directories @($dir)
        $null = Add-TIPersistentPath -Directories @($dir) -PersistMode 'toolinstall'
        Invoke-TISetupStep -Tool $Tool -Step $s -Config $Config
    }
}

function Invoke-TISessionInitLine {
    # Applies one shell-init line to the current session, in the global scope, as the profile would.
    param([Parameter(Mandatory)][string]$Line)
    if ($null -ne $script:SessionInitOverride) { return [bool](& $script:SessionInitOverride $Line) }
    $prevBypass = $script:BypassHandler
    $script:BypassHandler = $true
    try {
        $null = . ([scriptblock]::Create($Line))
        return $true
    } catch {
        Write-TIFallback "Shell init '$Line' failed" 'the tool without its shell setup' $_ -Show
        return $false
    } finally {
        $script:BypassHandler = $prevBypass
    }
}

#endregion

#region Resume with stderr capture (onFailure detection)

function Get-TICaptureSteps {
    # The onFailure steps whose patterns the resume should watch for, or none when capture is off.
    param([psobject]$Tool, [psobject]$Config = (Get-TIEffectiveConfig))
    if ($null -eq $Tool) { return @() }
    if ($Config.PSObject.Properties['Setup'] -and $Config.Setup -eq 'Skip') { return @() }
    return @(Get-TIToolSetupSteps -Tool $Tool -When @('onFailure') | Where-Object {
        @(Get-TISetupFailurePatterns -Step $_).Count -gt 0 -and (Test-TISetupFlag -Object $_ -Name 'captureStderr' -Default $true)
    })
}

function Test-TIResumeCaptureSafe {
    # Capturing stderr means ToolInstall starts the process itself, so stdout goes straight to the terminal.
    # That is only right when the command is a whole statement whose output is not assigned, piped,
    # redirected or used as a value.
    param([Parameter(Mandatory)][System.Management.Automation.InvocationInfo]$Invocation)

    if ($Invocation.PipelineLength -ne 1) { return $false }
    $origin = if ($null -ne $script:ResumeCaptureOriginOverride) { $script:ResumeCaptureOriginOverride } else { $Invocation.CommandOrigin }
    if ($origin -ne [System.Management.Automation.CommandOrigin]::Runspace) { return $false }
    return (Test-TIStatementCaptureSafe -Line $Invocation.Line -OffsetInLine $Invocation.OffsetInLine)
}

function Test-TIStatementCaptureSafe {
    # True when the command starting at OffsetInLine (1-based) is a whole statement on its own.
    param([string]$Line, [int]$OffsetInLine)

    $line = $Line
    if ([string]::IsNullOrWhiteSpace($line)) { return $false }
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($line, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { return $false }

    $start = $OffsetInLine - 1
    $cmdAst = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.Extent.StartOffset -eq $start }, $true)
    if ($null -eq $cmdAst) { return $false }
    if ($cmdAst.Redirections.Count -gt 0) { return $false }

    $pipeline = $cmdAst.Parent
    if ($pipeline -isnot [System.Management.Automation.Language.PipelineAst] -or $pipeline.PipelineElements.Count -ne 1) { return $false }
    if ($pipeline.Parent -isnot [System.Management.Automation.Language.StatementBlockAst] -and
        $pipeline.Parent -isnot [System.Management.Automation.Language.NamedBlockAst]) { return $false }

    $blocked = @(
        [System.Management.Automation.Language.AssignmentStatementAst],
        [System.Management.Automation.Language.SubExpressionAst],
        [System.Management.Automation.Language.ParenExpressionAst],
        [System.Management.Automation.Language.ArrayExpressionAst],
        [System.Management.Automation.Language.ScriptBlockExpressionAst]
    )
    for ($n = $pipeline.Parent; $null -ne $n; $n = $n.Parent) {
        foreach ($t in $blocked) { if ($n -is $t) { return $false } }
        if ($n -is [System.Management.Automation.Language.PipelineAst] -and $n.PipelineElements.Count -gt 1) { return $false }
    }
    return $true
}

function Invoke-TITeeProcess {
    # Runs a native command with stdin and stdout on the terminal. stderr is copied to the terminal as it
    # arrives and the last MaxChars characters are kept in memory for matching. Nothing is written to disk.
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [object[]]$Arguments = @(),
        [int]$MaxChars = 65536
    )
    $psi = [System.Diagnostics.ProcessStartInfo]::new($FilePath)
    Set-TIProcessArguments -StartInfo $psi -Arguments $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardError = $true
    $psi.StandardErrorEncoding = [Console]::OutputEncoding

    $p = [System.Diagnostics.Process]::Start($psi)
    $tail = [System.Text.StringBuilder]::new()
    $buf = [char[]]::new(4096)
    $stderrOut = [Console]::Error
    while (($n = $p.StandardError.Read($buf, 0, $buf.Length)) -gt 0) {
        $stderrOut.Write($buf, 0, $n)
        $null = $tail.Append($buf, 0, $n)
        if ($tail.Length -gt $MaxChars) { $null = $tail.Remove(0, $tail.Length - $MaxChars) }
    }
    $stderrOut.Flush()
    $p.WaitForExit()
    return [pscustomobject]@{ ExitCode = $p.ExitCode; StdErrTail = $tail.ToString() }
}

function Find-TIFailureStep {
    param([object[]]$Steps, [string]$StdErr)
    if ([string]::IsNullOrEmpty($StdErr)) { return $null }
    foreach ($s in $Steps) {
        foreach ($pat in (Get-TISetupFailurePatterns -Step $s)) {
            try { if ($StdErr -match $pat) { return $s } } catch { Write-TIFallback "The pattern '$pat' is not a valid regular expression" 'matching it as plain text' $_; if ($StdErr.Contains($pat)) { return $s } }
        }
    }
    return $null
}

function Invoke-TICapturedResume {
    # The shim's resume when the tool has onFailure setup: run with stderr teed; if it fails with a known
    # pattern, offer the fix, run it in the foreground, and retry once (asking first unless retrySafe).
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [object[]]$Arguments = @(),
        [Parameter(Mandatory)][psobject]$Tool,
        [Parameter(Mandatory)][object[]]$Steps,
        [string]$CommandLine
    )

    $run = Invoke-TITeeProcess -FilePath $FilePath -Arguments $Arguments
    $global:LASTEXITCODE = $run.ExitCode
    if ($run.ExitCode -eq 0) { return }

    $step = Find-TIFailureStep -Steps $Steps -StdErr $run.StdErrTail
    $run.StdErrTail = $null   # matched and discarded; never stored
    if ($null -eq $step) { return }
    # A matching message is not proof: when the step has a check and it passes (already signed in),
    # the failure is about something else, so offer nothing.
    $hasCheck = ($null -ne $step.PSObject.Properties['check'] -and $null -ne $step.check)
    if ($hasCheck -and (Test-TISetupCheck -Step $step)) { return }

    $desc = if ($step.description) { [string]$step.description } else { [string]$step.id }
    $cmdName = [System.IO.Path]::GetFileNameWithoutExtension($FilePath)
    $adapter = Get-TIConsoleAdapter
    $retrySafe = Test-TISetupFlag -Object $step -Name 'retrySafe'

    if (-not (Test-TIInteractive)) {
        Set-TISetupState -ToolId $Tool.id -StepId $step.id -Status 'pending'
        & $adapter.WriteLine "ToolInstall: $cmdName needs: $desc. Run 'Invoke-TISetup -Name $cmdName'."
        return
    }

    & $adapter.WriteLine "ToolInstall: $cmdName needs: $desc."
    foreach ($r in @($step.run | Where-Object { $_ })) { & $adapter.WriteLine "  Run: $(Format-TISetupCommandLine -Spec $r)" }
    $question = if ($retrySafe) { 'Do it now and retry the command?  [Y] Yes  [N] No  [L] Later' } else { 'Do it now?  [Y] Yes  [N] No  [L] Later' }
    & $adapter.FlushInput
    $answer = [string](& $adapter.ReadLine $question)

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    switch -Regex ($answer.Trim()) {
        '^(?i)y(es)?$' { }
        '^(?i)l(ater)?$' {
            Set-TISetupState -ToolId $Tool.id -StepId $step.id -Status 'pending'
            Write-TIAuditEntry -Command $cmdName -Decision "Setup:$($step.id)" -Result 'Declined' -ErrorMessage 'later' -DurationMs 0
            return
        }
        default {
            Set-TISetupState -ToolId $Tool.id -StepId $step.id -Status 'skipped'
            Write-TIAuditEntry -Command $cmdName -Decision "Setup:$($step.id)" -Result 'Declined' -DurationMs 0
            return
        }
    }

    $res = Invoke-TISetupStep -Tool $Tool -Step $step -Force
    $auditResult = if ($res.Result -in @('ok', 'alreadyDone')) { 'Ok' } else { 'Failed' }
    Write-TIAuditEntry -Command $cmdName -Decision "Setup:$($step.id)" -ConsentMode 'Explicit' -Result $auditResult -ErrorMessage $res.Message -DurationMs ([int]$sw.ElapsedMilliseconds)
    if ($auditResult -ne 'Ok') {
        Write-TIProblem -Goal "Setting up ${cmdName}: $desc" -Problem "The step '$($step.id)' did not finish. $($res.Message)" -NextSteps "Run Invoke-TISetup $cmdName to do it now", "See what was run: Get-TIHistory -Command $cmdName -Last 1"
        return
    }

    if (-not $retrySafe) {
        $shown = if ($CommandLine) { $CommandLine } else { $cmdName }
        & $adapter.FlushInput
        $again = [string](& $adapter.ReadLine "Retry '$shown'? It may have partly run before it failed.  [Y] Yes  [N] No")
        if ($again.Trim() -notmatch '^(?i)y(es)?$') { return }
    }

    $retry = Invoke-TITeeProcess -FilePath $FilePath -Arguments $Arguments
    $retry.StdErrTail = $null
    $global:LASTEXITCODE = $retry.ExitCode
}

#endregion

#region Hints on later runs (the tool is on PATH and the fault shim is no longer involved)

function Update-TIHintIndex {
    # Commands whose tools declare onFailure setup. Only these are wrapped by the hint handler.
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $script:ToolIdIndex) {
        foreach ($tool in $script:ToolIdIndex.Values) {
            if (@(Get-TIToolSetupSteps -Tool $tool -When @('onFailure')).Count -eq 0) { continue }
            foreach ($c in @($tool.commands)) { if (-not [string]::IsNullOrWhiteSpace($c)) { $null = $set.Add($c) } }
        }
    }
    $script:HintCommandSet = $set
    if ($null -eq $script:HintPaths) { $script:HintPaths = @{} }
    if ($null -eq $script:HintShownAt) { $script:HintShownAt = @{} }
}

function New-TIHintShimScriptBlock {
    # Runs the real command exactly as PowerShell would (arguments, pipeline input, terminal, $LASTEXITCODE),
    # then, only when it exited non-zero, checks whether a setup step is missing and prints a hint.
    $mod = $ExecutionContext.SessionState.Module
    $body = {
        begin {
            $hintName = Normalize-TICommandName -Name ([System.IO.Path]::GetFileName($MyInvocation.InvocationName))
            $hintPath = $script:HintPaths[$hintName.ToLowerInvariant()]
            $hintSp = $null
            if ($MyInvocation.ExpectingInput) {
                $hintSp = { & $hintPath @args }.GetSteppablePipeline($MyInvocation.CommandOrigin, $args)
                $hintSp.Begin($true)
            }
        }
        process {
            if ($null -ne $hintSp) { $hintSp.Process($_) }
        }
        end {
            if ($null -ne $hintSp) { $hintSp.End() } else { & $hintPath @args }
            $hintCode = $global:LASTEXITCODE
            if ($hintCode -ne 0) {
                try { Invoke-TISetupHint -CommandName $hintName } catch { Write-TIFallback 'Setup hint failed' 'no hint' $_ }
                $global:LASTEXITCODE = $hintCode
            }
        }
    }
    if ($null -ne $mod) { return $mod.NewBoundScriptBlock($body) }
    return $body
}

function Invoke-TISetupHint {
    # Called after a wrapped command failed. Runs the cheap checks of the tool's onFailure steps and, if one
    # fails, prints one hint. Shown at most once per tool every HintIntervalSeconds.
    param([Parameter(Mandatory)][string]$CommandName, [int]$HintIntervalSeconds = 300)

    $cfg = Get-TIEffectiveConfig
    if (-not $cfg.SetupHints -or $cfg.Setup -eq 'Skip') { return }
    Initialize-TICatalogIndex
    $key = $CommandName.ToLowerInvariant()
    if (-not $script:CommandIndex.ContainsKey($key)) { return }

    foreach ($tool in @($script:CommandIndex[$key])) {
        $steps = @(Get-TIToolSetupSteps -Tool $tool -When @('onFailure'))
        if ($steps.Count -eq 0) { continue }
        if ($script:HintShownAt.ContainsKey($tool.id) -and ([DateTime]::UtcNow - $script:HintShownAt[$tool.id]).TotalSeconds -lt $HintIntervalSeconds) { return }

        $missing = foreach ($s in $steps) {
            $probe = if ($null -ne $s.PSObject.Properties['check'] -and $null -ne $s.check) { $s }
                     elseif ($null -ne $s.PSObject.Properties['ready'] -and $null -ne $s.ready) { [pscustomobject]@{ id = "$($s.id).ready"; kind = 'check'; check = @($s.ready.check) } }
                     else { $null }
            if ($null -ne $probe -and -not (Test-TISetupCheck -Step $probe)) { $s }
        }
        $missing = @($missing)
        if ($missing.Count -eq 0) { continue }

        $what = (@($missing | ForEach-Object { if ($_.description) { $_.description } else { $_.id } }) | Select-Object -Unique) -join ' or '
        foreach ($m in $missing) { Set-TISetupState -ToolId $tool.id -StepId $m.id -Status 'pending' }
        $script:HintShownAt[$tool.id] = [DateTime]::UtcNow
        $adapter = Get-TIConsoleAdapter
        & $adapter.WriteLine "ToolInstall: $CommandName may have failed because this isn't done yet: $what. Run 'Invoke-TISetup $CommandName' to do it, then run your command again."
        return
    }
}

#endregion
