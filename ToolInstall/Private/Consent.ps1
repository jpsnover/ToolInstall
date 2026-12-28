# Interactive consent prompt, provider ambiguity chooser, scope fallback, and auto-consent veto window.

function Get-TIConsoleAdapter {
    if ($null -ne $script:ConsoleAdapter) {
        return $script:ConsoleAdapter
    }

    return [pscustomobject]@{
        IsInteractive = {
            if (-not [Environment]::UserInteractive) { return $false }
            try {
                if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { return $false }
            } catch {
                Write-TIFallback 'Could not tell whether the console is redirected' 'a session where nobody can answer' $_
                return $false
            }
            $cmdArgs = [Environment]::GetCommandLineArgs()
            foreach ($a in $cmdArgs) {
                if ($a -match '^(?i)-noni(nteractive)?$') { return $false }
            }
            return ($null -ne $Host -and $null -ne $Host.UI -and $null -ne $Host.UI.RawUI)
        }
        CanPollKey = {
            try {
                if ([Console]::IsInputRedirected) { return $false }
                $null = [Console]::KeyAvailable
                return $true
            } catch {
                Write-TIFallback 'This console cannot report key presses' 'a prompt without a countdown' $_
                return $false
            }
        }
        FlushInput = {
            try {
                while ([Console]::KeyAvailable) {
                    $null = [Console]::ReadKey($true)
                }
            } catch { Write-TIFallback 'Could not clear the waiting key presses' 'the keys as they are' $_ }
        }
        KeyAvailable = {
            try { return [Console]::KeyAvailable } catch { Write-TIFallback 'Could not look for a key press' 'no key' $_; return $false }
        }
        ReadKey = {
            return [Console]::ReadKey($true)
        }
        ReadLine = {
            param([string]$Prompt)
            return (Read-Host -Prompt $Prompt)
        }
        WriteLine = {
            param([string]$Text)
            Write-Host $Text
        }
        SleepMs = {
            param([int]$Ms)
            Start-Sleep -Milliseconds $Ms
        }
    }
}

function Test-TIInteractive {
    $adapter = Get-TIConsoleAdapter
    try {
        return [bool](& $adapter.IsInteractive)
    } catch {
        Write-TIFallback 'Could not tell whether someone can answer' 'a session where nobody can answer' $_
        return $false
    }
}

function Format-TIPlanSummary {
    param(
        [Parameter(Mandatory)][psobject]$Plan,
        [switch]$IncludeDetails
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $cmdList = $Plan.RequestedCommands -join ', '
    $lines.Add("ToolInstall: $cmdList is not installed. Plan ($($Plan.EffectiveScope), $($Plan.NativeArch)):")

    foreach ($note in @($Plan.StandInNotes | Where-Object { $_ })) { $lines.Add("  $note") }

    foreach ($step in @($Plan.Steps)) {
        $tags = [System.Collections.Generic.List[string]]::new()
        if ($step.ScopeBehavior -eq 'InstallerDecides') { $tags.Add('installer decides scope') }
        if ($step.Emulated) { $tags.Add("$($step.Arch) emulated") }
        if ($step.PSObject.Properties['NeedsAdministrator'] -and $step.NeedsAdministrator) { $tags.Add('needs an administrator') }
        if ($step.ElevationRequired) { $tags.Add("elevation: $($step.ElevationMethod)") }
        elseif ($step.ElevatesSelf) { $tags.Add('elevates self') }
        if ($step.ResolverSource -eq 'Llm') {
            $pubStr = if ($step.Publisher) { "LLM-proposed, publisher: $($step.Publisher)" } else { 'LLM-proposed' }
            $tags.Add($pubStr)
        } else {
            $srcStr = if ($step.Publisher) { "$($step.ResolverSource), publisher: $($step.Publisher)" } else { $step.ResolverSource }
            $tags.Add($srcStr)
        }
        if ($step.Untested) { $tags.Add('untested') }
        if (-not $step.Resume) { $tags.Add('no auto-resume') }

        $provides = ($step.Commands -join ', ')
        $tagSuffix = if ($tags.Count -gt 0) { " [$($tags -join '; ')]" } else { '' }
        $lines.Add("  $($step.Order). $($step.ToolName)   $($step.Mechanism)   $($step.Package)   provides $provides$tagSuffix")

        if ($step.Env) {
            $lines.Add("       env: $($step.Env | ConvertTo-Json -Compress)")
        }
        if ($step.SessionInit) {
            $lines.Add("       sessionInit: $($step.SessionInit)")
        }
        if ($IncludeDetails) {
            $lines.Add("       cmd: $($step.DisplayCommand)")
        }

        foreach ($item in @($step.Setup | Where-Object { $_ })) {
            if ($item.When -eq 'onFailure') {
                $lines.Add("     later: $($item.Description), when a command needs it")
                continue
            }
            $flags = @()
            if ($item.Interactive) { $flags += 'needs you at the terminal' }
            if ($item.Machine) { $flags += 'needs elevation' }
            $flagText = if ($flags) { " [$($flags -join '; ')]" } else { '' }
            $lines.Add("     then: $($item.Description) (if not already done)$flagText")
            foreach ($in in @($item.Inputs)) {
                $shown = if ([string]::IsNullOrWhiteSpace($in.Value)) { '<you will be asked>' } else { $in.Value }
                $note = if ($in.Public) { "$($in.Source); visible to others" } else { $in.Source }
                $lines.Add(("           {0,-22} {1}   ({2})" -f $in.Prompt, $shown, $note))
            }
            if ($IncludeDetails) {
                $vals = @{}
                foreach ($in in @($item.Inputs)) { if ($in.Value) { $vals[$in.Name] = $in.Value } }
                foreach ($r in @($item.Step.run | Where-Object { $_ })) { $lines.Add("           cmd: $(Format-TISetupCommandLine -Spec $r -Values $vals)") }
                if ($item.Kind -eq 'shellInit') { $lines.Add("           adds to $(Get-TIProfilePath): $($item.Step.sessionInit)") }
            }
        }
    }

    foreach ($w in @($Plan.Warnings)) {
        $lines.Add("  Warning: $w")
    }

    return ($lines -join [Environment]::NewLine)
}

function Confirm-TIUnknownSearch {
    param([Parameter(Mandatory)][string]$CommandName)

    if (-not (Test-TIInteractive)) { return $false }
    $adapter = Get-TIConsoleAdapter
    & $adapter.FlushInput
    $answer = & $adapter.ReadLine "ToolInstall: '$CommandName' is not in the catalog. Search for an installer? [Y] Yes  [N] No"
    if ($null -eq $answer) { return $false }
    return ($answer.Trim() -match '^(?i)y(es)?$')
}

function Select-TIAmbiguousProviders {
    param([Parameter(Mandatory)][psobject]$Plan)

    $adapter = Get-TIConsoleAdapter
    $chosenMap = @{}

    foreach ($cmd in $Plan.AmbiguousChoices.Keys) {
        $options = @($Plan.AmbiguousChoices[$cmd])
        & $adapter.WriteLine "ToolInstall: Multiple packages provide '$cmd':"
        for ($i = 0; $i -lt $options.Count; $i++) {
            $opt = $options[$i]
            $cmds = ($opt.Tool.commands -join ', ')
            $emul = if ($opt.Emulated) { " ($($opt.Arch) emulated)" } else { " ($($opt.Arch))" }
            & $adapter.WriteLine "  [$($i + 1)] $($opt.Tool.name) ($($opt.Recipe.mechanism) $($opt.Recipe.package))$emul - provides $cmds"
        }
        & $adapter.WriteLine "  [0] Cancel"

        & $adapter.FlushInput
        $resp = & $adapter.ReadLine "Choose provider for '$cmd' (1-$($options.Count), or 0 to cancel)"
        if ([string]::IsNullOrWhiteSpace($resp)) { return $null }
        $idx = 0
        if (-not [int]::TryParse($resp.Trim(), [ref]$idx) -or $idx -lt 1 -or $idx -gt $options.Count) {
            return $null
        }
        $picked = $options[$idx - 1]
        $chosenMap[$cmd] = $picked.Tool.id
    }

    return $chosenMap
}

function Confirm-TIScopeFallback {
    param([Parameter(Mandatory)][psobject]$ScopeFallback)

    $adapter = Get-TIConsoleAdapter
    & $adapter.WriteLine "ToolInstall: No recipe for '$($ScopeFallback.Command)' supports $($ScopeFallback.RequestedScope) scope."
    & $adapter.FlushInput
    $resp = & $adapter.ReadLine "Offer $($ScopeFallback.AlternateScope) scope instead? [Y] Yes  [N] No"
    if ($null -eq $resp) { return $false }
    return ($resp.Trim() -match '^(?i)y(es)?$')
}

function Test-TIAutoConsentEligible {
    param(
        [Parameter(Mandatory)][psobject]$Plan,
        [Parameter(Mandatory)][psobject]$Config
    )

    if ($Config.AutoConsent -notin @('CurrentUser', 'AllUsers')) {
        return $false
    }
    if ($Plan.IsAmbiguous -or $null -ne $Plan.ScopeFallback -or -not $Plan.CanProceed) {
        return $false
    }
    if ($Plan.EffectiveScope -ne $Config.AutoConsent) {
        return $false
    }

    $adapter = Get-TIConsoleAdapter
    $canPoll = $false
    try { $canPoll = [bool](& $adapter.CanPollKey) } catch { Write-TIFallback 'Could not tell whether this console reports key presses' 'a prompt without a countdown' $_; $canPoll = $false }
    if (-not $canPoll) {
        return $false
    }

    # Check AutoConsentTrust against every step in the plan
    $allowedTrusts = switch ($Config.AutoConsentTrust) {
        'Catalog' { @('Catalog') }
        'Index'   { @('Catalog', 'Index') }
        'Any'     { @('Catalog', 'Index', 'Llm', 'Custom') }
        default   { @('Catalog') }
    }

    foreach ($step in @($Plan.Steps)) {
        if ($step.Trust -notin $allowedTrusts) {
            return $false
        }
        # A standard user must type an administrator's credentials; a timer cannot lead into that.
        if ($step.PSObject.Properties['NeedsAdministrator'] -and $step.NeedsAdministrator) { return $false }
        # Setup that needs a person, or answers that are only suggestions, needs the standard prompt.
        foreach ($item in @($step.Setup | Where-Object { $_ })) {
            if (-not (Test-TISetupItemTimerSafe -Item $item)) { return $false }
        }
    }

    return $true
}

function Invoke-TIAutoConsentCountdown {
    param(
        [Parameter(Mandatory)][psobject]$Plan,
        [Parameter(Mandatory)][psobject]$Config
    )

    $adapter = Get-TIConsoleAdapter
    $delaySec = [Math]::Max(1, [int]$Config.AutoConsentDelaySeconds)

    # Flush any pre-existing type-ahead before displaying the notice
    & $adapter.FlushInput

    $cmdList = $Plan.RequestedCommands -join ', '
    $first = $Plan.Steps[0]
    $summary = if ($Plan.Steps.Count -eq 1) {
        "$($first.ToolName) ($($first.Mechanism) $($first.Package), $($first.Scope), $($first.Arch))"
    } else {
        "$($Plan.Steps.Count) packages ($($Plan.EffectiveScope), $($Plan.NativeArch))"
    }

    & $adapter.WriteLine "ToolInstall: $cmdList is not installed."
    & $adapter.WriteLine "  Installing $summary in ${delaySec}s."
    foreach ($item in @($Plan.Steps | ForEach-Object { $_.Setup } | Where-Object { $_ -and $_.When -ne 'onFailure' })) {
        & $adapter.WriteLine "  Then: $($item.Description) (if not already done)."
    }
    & $adapter.WriteLine "  Press Enter to install now, any other key to review, Ctrl+C to cancel."

    $totalMs = $delaySec * 1000
    $elapsedMs = 0
    $pollMs = 50
    $interrupted = $false
    $cancelled = $false
    $accepted = $false

    while ($elapsedMs -lt $totalMs) {
        if (& $adapter.KeyAvailable) {
            $key = & $adapter.ReadKey
            # Detect Ctrl+C
            if ($null -ne $key -and (
                ($key.Key -eq [System.ConsoleKey]::C -and ($key.Modifiers -band [System.ConsoleModifiers]::Control)) -or
                ([int]$key.KeyChar -eq 3))) {
                $cancelled = $true
            } elseif ($null -ne $key -and $key.Key -eq [System.ConsoleKey]::Enter) {
                $accepted = $true
            } else {
                $interrupted = $true
            }
            # Discard the key and flush remaining input buffer so type-ahead cannot approve
            & $adapter.FlushInput
            break
        }
        & $adapter.SleepMs $pollMs
        $elapsedMs += $pollMs
    }

    if ($cancelled) {
        return [pscustomobject]@{
            Approved    = $false
            Decision    = 'Cancelled'
            ConsentMode = 'AutoConsentInterrupted'
            Action      = 'Stop'
            NewScope    = $null
        }
    }

    if ($interrupted) {
        return [pscustomobject]@{
            Approved    = $false
            Decision    = 'Interrupted'
            ConsentMode = 'AutoConsentInterrupted'
            Action      = 'Review'
            NewScope    = $null
        }
    }

    # Enter is the user saying yes; the timer running out is auto-consent. The audit log keeps them apart.
    return [pscustomobject]@{
        Approved    = $true
        Decision    = 'Approved'
        ConsentMode = if ($accepted) { 'Explicit' } else { 'AutoConsent' }
        Action      = 'Proceed'
        NewScope    = $null
    }
}

function Invoke-TIStandardConsentPrompt {
    param(
        [Parameter(Mandatory)][psobject]$Plan,
        [string]$InitialConsentMode = 'Explicit'
    )

    $adapter = Get-TIConsoleAdapter
    $primaryCmd = $Plan.RequestedCommands[0]
    $showDetails = $false
    $skipSetup = $false

    while ($true) {
        $text = Format-TIPlanSummary -Plan $Plan -IncludeDetails:$showDetails
        & $adapter.WriteLine $text
        & $adapter.FlushInput

        $setupItems = @($Plan.Steps | ForEach-Object { $_.Setup } | Where-Object { $_ -and $_.When -ne 'onFailure' })
        $editable = @($setupItems | Where-Object { @($_.Inputs).Count -gt 0 })
        $setupOptions = ''
        if ($editable.Count -gt 0) { $setupOptions += '  [E] Edit setup' }
        if ($setupItems.Count -gt 0 -and -not $skipSetup) { $setupOptions += '  [K] Skip setup' }
        $answer = & $adapter.ReadLine "Proceed?  [Y] Yes  [N] No$setupOptions  [V] Never for $primaryCmd  [S] Change scope  [D] Details"
        if ($null -eq $answer) {
            return [pscustomobject]@{
                Approved    = $false
                Decision    = 'Declined'
                ConsentMode = $InitialConsentMode
                Action      = 'Stop'
                NewScope    = $null
            }
        }

        switch -Regex ($answer.Trim()) {
            '^(?i)y(es)?$' {
                return [pscustomobject]@{
                    Approved    = $true
                    Decision    = 'Approved'
                    ConsentMode = $InitialConsentMode
                    Action      = 'Proceed'
                    NewScope    = $null
                    SkipSetup   = $skipSetup
                }
            }
            '^(?i)n(o)?$' {
                return [pscustomobject]@{
                    Approved    = $false
                    Decision    = 'Declined'
                    ConsentMode = $InitialConsentMode
                    Action      = 'Stop'
                    NewScope    = $null
                }
            }
            '^(?i)v|never$' {
                return [pscustomobject]@{
                    Approved    = $false
                    Decision    = 'Never'
                    ConsentMode = $InitialConsentMode
                    Action      = 'Never'
                    NewScope    = $null
                }
            }
            '^(?i)s|scope$' {
                $toggled = if ($Plan.EffectiveScope -eq 'CurrentUser') { 'AllUsers' } else { 'CurrentUser' }
                return [pscustomobject]@{
                    Approved    = $false
                    Decision    = 'ChangeScope'
                    ConsentMode = $InitialConsentMode
                    Action      = 'ChangeScope'
                    NewScope    = $toggled
                }
            }
            '^(?i)d|details?$' {
                $showDetails = $true
                continue
            }
            '^(?i)e|edit$' {
                foreach ($item in $editable) {
                    & $adapter.WriteLine "$($item.Description):"
                    $null = Read-TISetupInputValues -Inputs @($item.Inputs) -AskAll
                }
                continue
            }
            '^(?i)k|skip$' {
                $skipSetup = $true
                foreach ($item in $setupItems) { $item | Add-Member -NotePropertyName 'Skipped' -NotePropertyValue $true -Force }
                & $adapter.WriteLine 'Setup will be skipped; run Invoke-TISetup later to do it.'
                continue
            }
            default {
                & $adapter.WriteLine "Please enter Y (Yes), N (No), V (Never), S (Change scope), or D (Details)."
            }
        }
    }
}

function Approve-TIPlan {
    # Approves a plan without asking. Only setup that needs no answers runs; the rest is left pending.
    param([Parameter(Mandatory)][psobject]$Plan, [Parameter(Mandatory)][string]$ConsentMode)

    $unsafe = @($Plan.Steps | ForEach-Object { $_.Setup } | Where-Object { $_ -and -not (Test-TISetupItemTimerSafe -Item $_) })
    foreach ($item in $unsafe) { $item | Add-Member -NotePropertyName 'Skipped' -NotePropertyValue $true -Force }
    return [pscustomobject]@{
        Approved    = $true
        Decision    = 'Approved'
        ConsentMode = $ConsentMode
        Action      = 'Proceed'
        NewScope    = $null
    }
}

function Request-TIConsent {
    param(
        [Parameter(Mandatory)][psobject]$Plan,
        [Parameter(Mandatory)][psobject]$Config
    )

    # Non-interactive check
    if (-not (Test-TIInteractive)) {
        if ($Config.Unattended) {
            $allow = @($Config.UnattendedAllowList)
            $allAllowed = $true
            foreach ($cmd in @($Plan.RequestedCommands)) {
                if ($cmd -notin $allow) {
                    $allAllowed = $false
                    break
                }
            }
            # With no person present, nobody can supply an administrator's credentials.
            if (@($Plan.Steps | Where-Object { $_.PSObject.Properties['NeedsAdministrator'] -and $_.NeedsAdministrator }).Count -gt 0) {
                $allAllowed = $false
            }
            if ($allAllowed -and $Plan.CanProceed -and -not $Plan.IsAmbiguous) {
                return (Approve-TIPlan -Plan $Plan -ConsentMode 'Unattended')
            }
        }
        return [pscustomobject]@{
            Approved    = $false
            Decision    = 'NonInteractive'
            ConsentMode = 'None'
            Action      = 'Stop'
            NewScope    = $null
        }
    }

    # Auto-consent path (if eligible)
    if (Test-TIAutoConsentEligible -Plan $Plan -Config $Config) {
        $autoRes = Invoke-TIAutoConsentCountdown -Plan $Plan -Config $Config
        if ($autoRes.Action -eq 'Proceed' -or $autoRes.Action -eq 'Stop') {
            return $autoRes
        }
        # User pressed a review key: drop directly into standard consent prompt
        return (Invoke-TIStandardConsentPrompt -Plan $Plan -InitialConsentMode 'AutoConsentInterrupted')
    }

    return (Invoke-TIStandardConsentPrompt -Plan $Plan -InitialConsentMode 'Explicit')
}
