# Recipe fitting, ranking, ambiguity detection, and recursive dependency planning.

function Test-ToolFaultCommandInstalled {
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [psobject]$Tool = $null
    )

    if ($null -ne $script:InstalledCommandOverride) {
        return (& $script:InstalledCommandOverride $CommandName $Tool)
    }

    $prevBypass = $script:BypassHandler
    $script:BypassHandler = $true
    try {
        $cmd = Get-Command -Name $CommandName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd -and (Test-Path -LiteralPath $cmd.Source -PathType Leaf)) {
            return $cmd.Source
        }
    } finally {
        $script:BypassHandler = $prevBypass
    }

    if ($null -ne $Tool -and $null -ne $Tool.recipes) {
        foreach ($r in @($Tool.recipes)) {
            if ($null -ne $r.path -and $null -ne $r.path.hints) {
                foreach ($h in @($r.path.hints)) {
                    $exp = Expand-ToolFaultPath -Path $h
                    $found = Test-ToolFaultExecutableFile -Directory $exp -CommandName $CommandName
                    if ($found) { return $found }
                }
            }
        }
    }

    return $null
}

function Test-ToolFaultToolInstalled {
    param([Parameter(Mandatory)][psobject]$Tool)

    foreach ($c in @($Tool.commands)) {
        $found = Test-ToolFaultCommandInstalled -CommandName $c -Tool $Tool
        if ($found) {
            return [pscustomobject]@{ Installed = $true; Command = $c; Path = $found }
        }
    }
    return [pscustomobject]@{ Installed = $false; Command = $null; Path = $null }
}

function Get-ToolFaultStandIn {
    # The catalog tool that takes the place of a command ToolFault cannot install itself (the catalog's
    # standsInFor: Notepad++ for notepad), or $null. Says nothing about whether the command is here already.
    param([Parameter(Mandatory)][string]$CommandName)
    Initialize-ToolFaultCatalogIndex -OS (Get-ToolFaultPlatformInfo).OS
    if (-not $script:CommandIndex.ContainsKey($CommandName)) { return $null }
    return ($script:CommandIndex[$CommandName] | Where-Object { $_.standsInFor -and $CommandName -in @($_.standsInFor) } | Select-Object -First 1)
}

function Test-ToolFaultStartFailureObservation {
    # Versions up to 0.2.0 recorded "the package manager could not be started" as a failure of the recipe.
    # It says nothing about the recipe, so such records are ignored.
    param([psobject]$Observation)
    return ([string]$Observation.error -match 'failed with exit code -1\. .*"Start"')
}

function Test-ToolFaultOutdatedFailure {
    # A failure seen with another version of the catalog: the recipe may have been fixed since, so try again.
    param([psobject]$Observation)
    return ($Observation.catalogVersion -and [string]$Observation.catalogVersion -ne [string]$script:ShippedCatalogData.version)
}

function Get-ToolFaultRecipeObservationStatus {
    param(
        [Parameter(Mandatory)][psobject]$Tool,
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][string]$Scope,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo)
    )

    $hasOk = $false
    $hasFailed = $false

    foreach ($obs in @($Tool.observations)) {
        if ($obs.mechanism -ne $Recipe.mechanism -or $obs.package -ne $Recipe.package) { continue }
        $archMatch = ($obs.arch -eq $Platform.NativeArch)
        $osMatch = ($obs.osVersion -eq $Platform.OSVersion)
        $scopeMatch = ([string]::IsNullOrWhiteSpace($obs.scope) -or $obs.scope -eq $Scope)

        if ($archMatch -and $osMatch -and $scopeMatch) {
            if ($obs.result -eq 'ok') { $hasOk = $true }
            elseif ($obs.result -eq 'failed' -and -not (Test-ToolFaultStartFailureObservation -Observation $obs) -and -not (Test-ToolFaultOutdatedFailure -Observation $obs)) { $hasFailed = $true }
        }
    }

    return [pscustomobject]@{
        VerifiedOk   = $hasOk
        FailedBefore = $hasFailed
        Untested     = (-not $hasOk)
    }
}

function Select-ToolFaultFittingRecipes {
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [Parameter(Mandatory)][object[]]$Candidates,
        [Parameter(Mandatory)][string]$RequestedScope,
        [switch]$RetryFailed,   # offer recipes that failed here before
        [psobject]$Platform = (Get-ToolFaultPlatformInfo),
        [psobject]$Config = (Get-ToolFaultEffectiveConfig)
    )

    $archPrefs = Get-ToolFaultArchPreference -Platform $Platform
    $allowedMechs = @($Config.Mechanisms) + @('preinstalled', 'url')
    $allowedSources = $Config.PolicyAllowedSources
    $learnedPrefId = Get-ToolFaultLearnedPreference -Command $CommandName

    $fitForScope = {
        param([string]$TargetScope)
        $fitMatches = [System.Collections.Generic.List[psobject]]::new()

        foreach ($cand in @($Candidates)) {
            $tool = $cand.Tool
            if ($null -eq $tool -or $null -eq $tool.recipes) { continue }

            foreach ($recipe in @($tool.recipes)) {
                $mech = [string]$recipe.mechanism
                if ($mech -notin $allowedMechs) { continue }

                # Security rule: url recipes only permitted from Shipped catalog with pinned sha256
                if ($mech -eq 'url') {
                    $hasHash = ($null -ne $recipe.PSObject.Properties['sha256']) -and (-not [string]::IsNullOrWhiteSpace($recipe.sha256))
                    if ($cand.ResolverSource -ne 'Shipped' -or -not $hasHash) { continue }
                }

                # Policy source restriction
                if ($null -ne $allowedSources -and $allowedSources.Count -gt 0 -and $mech -ne 'preinstalled') {
                    $rSrc = if ($recipe.PSObject.Properties['source']) { [string]$recipe.source } else { '' }
                    if ($rSrc -notin $allowedSources) { continue }
                }

                # OS version minOS check
                $minOS = if ($recipe.PSObject.Properties['minOS']) { [string]$recipe.minOS } else { $null }
                if (-not (Test-ToolFaultMinOS -MinOS $minOS -Platform $Platform)) { continue }

                # Failed observation check on this platform/scope
                $obsStatus = Get-ToolFaultRecipeObservationStatus -Tool $tool -Recipe $recipe -Scope $TargetScope -Platform $Platform
                if ($obsStatus.FailedBefore -and -not $obsStatus.VerifiedOk -and -not $RetryFailed) { continue }

                # Scope check
                $declaredScopes = @($recipe.scopes)
                $scopeBehavior = 'Declared'
                if ($declaredScopes.Count -eq 0) {
                    $scopeBehavior = 'InstallerDecides'
                } elseif ($TargetScope -notin $declaredScopes) {
                    continue
                }

                # Architecture check
                $recipeArchs = @($recipe.arch)
                $chosenArch = $null
                $emulated = $false
                $archRank = 99

                if ($recipeArchs -contains 'any') {
                    $chosenArch = 'any'
                    $emulated = $false
                    $archRank = 0
                } elseif ($recipeArchs -contains 'neutral') {
                    $chosenArch = 'neutral'
                    $emulated = $false
                    $archRank = 0
                } else {
                    foreach ($pref in $archPrefs) {
                        if ($recipeArchs -contains $pref.Arch) {
                            $chosenArch = $pref.Arch
                            $emulated = $pref.Emulated
                            $archRank = $pref.Rank
                            break
                        }
                    }
                }
                if ($null -eq $chosenArch) { continue }

                $trustRank = switch ($cand.Trust) {
                    'Catalog' { 0 }
                    'Index'   { 1 }
                    'Llm'     { 2 }
                    default   { 3 }
                }
                $mechRank = [Array]::IndexOf([string[]]@($Config.Mechanisms), $mech)
                if ($mechRank -lt 0) { $mechRank = if ($mech -eq 'preinstalled') { -1 } else { 50 } }
                $prefRank = if ($learnedPrefId -and $tool.id -eq $learnedPrefId) { 0 } else { 1 }
                $verifiedRank = if ($obsStatus.VerifiedOk) { 0 } else { 1 }
                $scopeRank = if ($scopeBehavior -eq 'Declared') { 0 } else { 1 }

                $fitMatches.Add([pscustomobject]@{
                    Tool           = $tool
                    Recipe         = $recipe
                    ResolverSource = $cand.ResolverSource
                    Trust          = $cand.Trust
                    Publisher      = if ($cand.Publisher) { $cand.Publisher } elseif ($recipe.provenance -and $recipe.provenance.PSObject.Properties['publisher']) { $recipe.provenance.publisher } else { $null }
                    Reason         = $cand.Reason
                    Scope          = $TargetScope
                    ScopeBehavior  = $scopeBehavior
                    Arch           = $chosenArch
                    Emulated       = $emulated
                    Untested       = $obsStatus.Untested
                    VerifiedOk     = $obsStatus.VerifiedOk
                    SortKey        = ("{0:D2}|{1:D2}|{2:D2}|{3:D2}|{4:D2}|{5:D2}" -f @($prefRank, $verifiedRank, $archRank, $trustRank, $mechRank, $scopeRank))
                })
            }
        }

        return @($fitMatches | Sort-Object SortKey)
    }

    $primary = @(& $fitForScope $RequestedScope)
    if ($primary.Count -gt 0) {
        return [pscustomobject]@{
            Matches                = $primary
            EffectiveScope         = $RequestedScope
            ScopeFallbackAvailable = $false
            AlternateScope         = $null
            AlternateMatches       = @()
        }
    }

    $altScope = if ($RequestedScope -eq 'CurrentUser') { 'AllUsers' } else { 'CurrentUser' }
    $alt = @(& $fitForScope $altScope)
    return [pscustomobject]@{
        Matches                = @()
        EffectiveScope         = $RequestedScope
        ScopeFallbackAvailable = ($alt.Count -gt 0)
        AlternateScope         = if ($alt.Count -gt 0) { $altScope } else { $null }
        AlternateMatches       = $alt
    }
}

function Get-ToolFaultMissingRootMessage {
    # A tool whose only recipes are 'preinstalled' comes with the OS: ToolFault cannot install it. Returns why
    # a plan that needs it must stop, or $null when the tool has a real recipe.
    param([Parameter(Mandatory)][psobject]$Tool, [string]$NeededBy)
    if (@($Tool.recipes | Where-Object { $_.mechanism -ne 'preinstalled' }).Count -gt 0) { return $null }
    $cmd = @($Tool.commands)[0]
    $text = if ($NeededBy) { "Installing '$NeededBy' needs $cmd ($($Tool.name)), which is not on this machine." }
            else { "$cmd ($($Tool.name)) normally comes with the operating system, and ToolFault cannot install it." }
    if ($Tool.PSObject.Properties['missingHint'] -and $Tool.missingHint) { $text += "`n$($Tool.missingHint)" }
    return $text
}

function New-ToolFaultBootstrapMatch {
    # In an administrator session ToolFault adds a missing winget itself, as a step of the plan. Returns $null
    # when it cannot: not elevated, not winget, or policy limits sources to ones that leave out the PowerShell Gallery.
    param([Parameter(Mandatory)][psobject]$Tool, [Parameter(Mandatory)][psobject]$Platform, [Parameter(Mandatory)][psobject]$Config)
    if ($Tool.id -ne 'winget' -or $Platform.OS -ne 'windows' -or -not $Platform.IsElevated) { return $null }
    if ('winget' -notin @($Config.Mechanisms)) { return $null }
    if ($null -ne $Config.PolicyAllowedSources -and @($Config.PolicyAllowedSources).Count -gt 0 -and 'PSGallery' -notin @($Config.PolicyAllowedSources)) { return $null }
    return [pscustomobject]@{
        Tool           = $Tool
        Recipe         = [pscustomobject]@{
            mechanism = 'winget-bootstrap'; package = 'Microsoft.WinGet.Client'; source = 'PSGallery'; requires = @()
            arch = @('x64', 'arm64'); scopes = @('AllUsers'); minOS = $null
            path = [pscustomobject]@{ hints = @('%LOCALAPPDATA%\Microsoft\WindowsApps'); persist = 'installer' }
        }
        ResolverSource = 'Shipped'
        Trust          = 'Catalog'
        Publisher      = 'Microsoft'
        Reason         = $null
        Scope          = 'AllUsers'
        ScopeBehavior  = 'Declared'
        Arch           = $Platform.NativeArch
        Emulated       = $false
        Untested       = $false
        VerifiedOk     = $false
    }
}

function New-ToolFaultPlanStep {
    param(
        [int]$Order,
        [Parameter(Mandatory)][psobject]$FitMatch,
        [Parameter(Mandatory)][string]$CommandName,
        [psobject]$Platform = (Get-ToolFaultPlatformInfo),
        [bool]$IsDependency = $false
    )

    $tool = $FitMatch.Tool
    $recipe = $FitMatch.Recipe
    $cmdSpec = Get-ToolFaultInstallCommandSpec -Recipe $recipe -Scope $FitMatch.Scope -Arch $FitMatch.Arch -Platform $Platform

    $resume = $true
    if ($null -ne $recipe.PSObject.Properties['resume'] -and $null -ne $recipe.resume) {
        $resume = [bool]$recipe.resume
    }

    $envObj = if ($null -ne $recipe.PSObject.Properties['env']) { $recipe.env } else { $null }
    $sessInit = if ($null -ne $recipe.PSObject.Properties['sessionInit']) { [string]$recipe.sessionInit } else { $null }

    return [pscustomobject]@{
        PSTypeName          = 'ToolFault.PlanStep'
        Order               = $Order
        ToolId              = $tool.id
        ToolName            = $tool.name
        Command             = $CommandName
        Commands            = @($tool.commands)
        IsDependency        = $IsDependency
        Mechanism           = [string]$recipe.mechanism
        Package             = [string]$recipe.package
        Source              = if ($recipe.PSObject.Properties['source']) { [string]$recipe.source } else { $null }
        Scope               = $FitMatch.Scope
        ScopeBehavior       = $FitMatch.ScopeBehavior
        Arch                = $FitMatch.Arch
        Emulated            = $FitMatch.Emulated
        ElevationMethod     = $cmdSpec.ElevationMethod
        ElevationRequired   = $cmdSpec.NeedsElevatedCaller
        ElevatesSelf        = $cmdSpec.ElevatesSelf
        ElevationWarning    = $cmdSpec.ElevationWarning
        InstallFilePath     = $cmdSpec.FilePath
        InstallArgs         = @($cmdSpec.Arguments)
        DisplayCommand      = $cmdSpec.DisplayCommand
        ResolverSource      = $FitMatch.ResolverSource
        Trust               = $FitMatch.Trust
        Publisher           = $FitMatch.Publisher
        Reason              = $FitMatch.Reason
        Untested            = $FitMatch.Untested
        Resume              = $resume
        Env                 = $envObj
        SessionInit         = $sessInit
        Setup               = @(New-ToolFaultSetupPlanItems -Tool $tool)
        Tool                = $tool
        Recipe              = $recipe
    }
}

function New-ToolFaultPlan {
    param(
        [Parameter(Mandatory)][string[]]$Commands,
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope,
        [hashtable]$PreferredToolByCommand = @{},
        [string]$ToolId,   # plan this catalog tool only, whatever else provides the command
        [psobject]$Platform = (Get-ToolFaultPlatformInfo),
        [psobject]$Config = (Get-ToolFaultEffectiveConfig),
        [switch]$SkipNetwork,
        [scriptblock]$ConfirmNetworkSearch = $null
    )

    Initialize-ToolFaultCatalogIndex -OS $Platform.OS
    $Platform = Confirm-ToolFaultNativeArch -Platform $Platform

    $requestedScope = if (-not [string]::IsNullOrWhiteSpace($Scope)) { $Scope } else { $Config.Scope }
    $normalizedCmds = @(@(
        foreach ($c in $Commands) {
            if ([string]::IsNullOrWhiteSpace($c)) { continue }
            $n = $c.Trim()
            if ($n -match '\.exe$') { $n = $n.Substring(0, $n.Length - 4) }
            $n
        }
    ) | Select-Object -Unique)

    $orderedSteps = [System.Collections.Generic.List[psobject]]::new()
    $addedToolIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $visiting = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $warnings = [System.Collections.Generic.List[string]]::new()
    $ambiguousMap = [ordered]@{}
    $scopeFallbackInfo = $null
    $typoSuggestion = $null
    $planError = $null
    $maxDepth = [Math]::Max(1, [int]$Config.MaxDepth)

    # Recursive DFS resolver for a toolId (declared in `requires`)
    $resolveDependency = {
        param([string]$DepId, [int]$Depth, [string]$DepScope)

        if ($Depth -gt $maxDepth) {
            throw "Dependency resolution exceeded MaxDepth ($maxDepth) at '$DepId'."
        }
        if ($visiting.Contains($DepId)) {
            throw "Dependency cycle detected involving '$DepId'."
        }
        if ($addedToolIds.Contains($DepId)) {
            return
        }

        $depTool = $null
        if ($script:ToolIdIndex.ContainsKey($DepId)) {
            $depTool = $script:ToolIdIndex[$DepId]
        } else {
            # Fallback: resolve by command name through resolver chain
            $depCands = @(Resolve-ToolFaultCommandCandidates -CommandName $DepId -Platform $Platform -Config $Config -SkipNetwork:$SkipNetwork)
            if ($depCands.Count -gt 0) {
                $depTool = $depCands[0].Tool
            }
        }

        if ($null -eq $depTool) {
            throw "Required dependency '$DepId' could not be resolved in catalog."
        }

        # Skip dependency if already installed on this machine
        $instCheck = Test-ToolFaultToolInstalled -Tool $depTool
        if ($instCheck.Installed) {
            return
        }
        $missingRoot = Get-ToolFaultMissingRootMessage -Tool $depTool -NeededBy $cmdName
        if ($missingRoot) {
            $boot = New-ToolFaultBootstrapMatch -Tool $depTool -Platform $Platform -Config $Config
            if ($null -eq $boot) { throw $missingRoot }
            $null = $addedToolIds.Add($depTool.id)
            $orderedSteps.Add((New-ToolFaultPlanStep -Order ($orderedSteps.Count + 1) -FitMatch $boot -CommandName @($depTool.commands)[0] -Platform $Platform -IsDependency $true))
            return
        }

        $null = $visiting.Add($DepId)
        try {
            $depCand = [pscustomobject]@{
                Tool           = $depTool
                ResolverSource = if ($depTool.CatalogLayer) { $depTool.CatalogLayer } else { 'Shipped' }
                Trust          = 'Catalog'
                Publisher      = $null
                Reason         = $null
            }
            $fit = Select-ToolFaultFittingRecipes -CommandName $DepId -Candidates @($depCand) -RequestedScope $DepScope -RetryFailed:([bool]$ToolId) -Platform $Platform -Config $Config
            $chosen = if ($fit.Matches.Count -gt 0) {
                $fit.Matches[0]
            } elseif ($fit.ScopeFallbackAvailable -and $fit.AlternateMatches.Count -gt 0) {
                $warnings.Add("Dependency '$($depTool.name)' is only available in $($fit.AlternateScope) scope.")
                $fit.AlternateMatches[0]
            } else {
                throw "No fitting recipe found for required dependency '$DepId' on $($Platform.OS)/$($Platform.NativeArch)."
            }

            foreach ($req in @($chosen.Recipe.requires)) {
                if (-not [string]::IsNullOrWhiteSpace($req)) {
                    & $resolveDependency $req ($Depth + 1) $DepScope
                }
            }

            if ($chosen.Recipe.mechanism -ne 'preinstalled' -and $addedToolIds.Add($depTool.id)) {
                $step = New-ToolFaultPlanStep -Order ($orderedSteps.Count + 1) -FitMatch $chosen -CommandName (@($depTool.commands)[0]) -Platform $Platform -IsDependency $true
                if ($step.ElevationWarning) { $warnings.Add("$($step.ToolName): $($step.ElevationWarning)") }
                $orderedSteps.Add($step)
            }
        } finally {
            $null = $visiting.Remove($DepId)
        }
    }

    $failureNote = $null
    $standInNotes = [System.Collections.Generic.List[string]]::new()
    if (-not $ToolId) {
        $normalizedCmds = @(foreach ($c in $normalizedCmds) {
            $standIn = Get-ToolFaultStandIn -CommandName $c
            if ($null -eq $standIn) { $c; continue }
            if (Test-ToolFaultCommandInstalled -CommandName $c) {
                $planError = $failureNote = "$c is already on this machine."
                continue
            }
            $standInNotes.Add("$c is not on this machine, and ToolFault cannot install it. $($standIn.name) will be installed in its place.")
            @($standIn.commands)[0]
        })
    }
    foreach ($cmdName in $normalizedCmds) {
        if ($planError) { break }
        # Typo check first (before any network/index/LLM lookup)
        $typo = Find-ToolFaultTypoMatch -Name $cmdName
        if ($null -ne $typo) {
            $typoSuggestion = $typo
            $planError = "'$cmdName' looks like a typo for existing command '$($typo.Suggestion)'."
            break
        }

        $candidates = @(if ($ToolId) {
            if ($script:ToolIdIndex.ContainsKey($ToolId)) {
                $only = $script:ToolIdIndex[$ToolId]
                [pscustomobject]@{ Tool = $only; ResolverSource = [string]$only.CatalogLayer; Trust = 'Catalog'; Publisher = $null; Reason = $null }
            }
        } else {
            Resolve-ToolFaultCommandCandidates -CommandName $cmdName -Platform $Platform -Config $Config -SkipNetwork:$SkipNetwork -ConfirmNetworkSearch $ConfirmNetworkSearch
        })
        if ($candidates.Count -eq 0) {
            $planError = "No recipe found for command '$cmdName'."
            break
        }

        # Something that only comes with the OS cannot be installed in any scope, so say so before asking about scope.
        if ($candidates.Count -eq 1 -and -not (Test-ToolFaultToolInstalled -Tool $candidates[0].Tool).Installed) {
            $missingRoot = Get-ToolFaultMissingRootMessage -Tool $candidates[0].Tool
            if ($missingRoot) {
                $boot = New-ToolFaultBootstrapMatch -Tool $candidates[0].Tool -Platform $Platform -Config $Config
                if ($null -ne $boot) {
                    if ($addedToolIds.Add($boot.Tool.id)) {
                        $orderedSteps.Add((New-ToolFaultPlanStep -Order ($orderedSteps.Count + 1) -FitMatch $boot -CommandName $cmdName -Platform $Platform))
                    }
                    continue
                }
                $planError = $missingRoot
                $failureNote = $missingRoot
                break
            }
        }

        $fit = Select-ToolFaultFittingRecipes -CommandName $cmdName -Candidates $candidates -RequestedScope $requestedScope -RetryFailed:([bool]$ToolId) -Platform $Platform -Config $Config

        if ($fit.Matches.Count -eq 0) {
            if ($fit.ScopeFallbackAvailable) {
                $scopeFallbackInfo = [pscustomobject]@{
                    Command          = $cmdName
                    RequestedScope   = $requestedScope
                    AlternateScope   = $fit.AlternateScope
                    AlternateMatches = $fit.AlternateMatches
                }
                $planError = "No recipe for '$cmdName' supports scope '$requestedScope'. Available in '$($fit.AlternateScope)' scope."
            } else {
                $planError = "No recipe for '$cmdName' fits $($Platform.OS) $($Platform.OSVersion) ($($Platform.NativeArch)) under current policy."
                # A recipe held back by an earlier failure must say so; otherwise it looks like ToolFault knows nothing.
                $prior = @($candidates | ForEach-Object { $_.Tool.observations } | Where-Object {
                        $_.result -eq 'failed' -and $_.arch -eq $Platform.NativeArch -and $_.osVersion -eq $Platform.OSVersion
                    }) | Select-Object -Last 1
                if ($prior) {
                    $failureNote = "'$cmdName' is not offered because installing it failed here on $($prior.date): $($prior.error) To try again, remove that observation from $(Get-ToolFaultLearnedCatalogPath)."
                    $planError = $failureNote
                }
            }
            break
        }

        # Check for multiple distinct tool providers (ambiguity)
        $distinctTools = [System.Collections.Generic.List[psobject]]::new()
        $seenTools = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($m in $fit.Matches) {
            if ($seenTools.Add($m.Tool.id)) {
                $distinctTools.Add($m)
            }
        }

        $selectedMatch = $null
        $prefId = if ($PreferredToolByCommand.ContainsKey($cmdName)) {
            $PreferredToolByCommand[$cmdName]
        } else {
            Get-ToolFaultLearnedPreference -Command $cmdName
        }

        if ($distinctTools.Count -gt 1) {
            if (-not [string]::IsNullOrWhiteSpace($prefId)) {
                $selectedMatch = $distinctTools | Where-Object { $_.Tool.id -eq $prefId } | Select-Object -First 1
            }
            if ($null -eq $selectedMatch) {
                $ambiguousMap[$cmdName] = $distinctTools.ToArray()
                $selectedMatch = $distinctTools[0]
            }
        } else {
            $selectedMatch = $distinctTools[0]
        }

        # Resolve declared `requires` recursively before adding the tool itself
        try {
            $null = $visiting.Add($selectedMatch.Tool.id)
            try {
                foreach ($req in @($selectedMatch.Recipe.requires)) {
                    if (-not [string]::IsNullOrWhiteSpace($req)) {
                        & $resolveDependency $req 1 $requestedScope
                    }
                }
            } finally {
                $null = $visiting.Remove($selectedMatch.Tool.id)
            }
        } catch {
            $planError = $_.Exception.Message
            $failureNote = $planError   # the command is known; say why it is not offered
            break
        }

        if ($addedToolIds.Add($selectedMatch.Tool.id)) {
            $step = New-ToolFaultPlanStep -Order ($orderedSteps.Count + 1) -FitMatch $selectedMatch -CommandName $cmdName -Platform $Platform -IsDependency $false
            if ($step.ElevationWarning) { $warnings.Add("$($step.ToolName): $($step.ElevationWarning)") }
            if ($step.Emulated) { $warnings.Add("$($step.ToolName): installing $($step.Arch) build under emulation on $($Platform.NativeArch).") }
            if (-not $step.Resume) { $warnings.Add("$($step.ToolName): cannot auto-resume immediately after install (restart or new session may be required).") }
            $orderedSteps.Add($step)
        }
    }

    # A standard user cannot answer a UAC prompt with a click: say up front which steps need an administrator.
    $elevationType = if ($Platform.PSObject.Properties['ElevationType'] -and $Platform.ElevationType) { $Platform.ElevationType } else { Get-ToolFaultElevationType }
    $isStandardUser = ($elevationType -eq 'Standard')
    foreach ($st in $orderedSteps) {
        $needsAdmin = [bool]$st.ElevationRequired -or ([bool]$st.ElevatesSelf -and $st.Scope -eq 'AllUsers') -or
            (@($st.Setup | Where-Object { $_ -and $_.Machine -and $_.When -ne 'onFailure' }).Count -gt 0)
        $st | Add-Member -NotePropertyName 'NeedsAdministrator' -NotePropertyValue ($isStandardUser -and $needsAdmin) -Force
        if ($st.NeedsAdministrator) {
            $warnings.Add("$($st.ToolName) needs an administrator. You are signed in as a standard user, so Windows will ask for an administrator's name and password. If no administrator is available, choose [S] Change scope, or ask one to install it.")
        }
    }

    $canProceed = ($null -eq $planError -and $orderedSteps.Count -gt 0)

    return [pscustomobject]@{
        PSTypeName             = 'ToolFault.Plan'
        RequestedCommands      = [string[]]$normalizedCmds
        TargetOS               = $Platform.OS
        OSVersion              = $Platform.OSVersion
        NativeArch             = $Platform.NativeArch
        RequestedScope         = $requestedScope
        EffectiveScope         = $requestedScope
        ScopeFallback          = $scopeFallbackInfo
        Steps                  = $orderedSteps.ToArray()
        IsAmbiguous            = ($ambiguousMap.Count -gt 0)
        AmbiguousChoices       = $ambiguousMap
        TypoSuggestion         = $typoSuggestion
        Warnings               = $warnings.ToArray()
        CanProceed             = $canProceed
        Reason                 = $planError
        FailureNote            = $failureNote
        StandInNotes           = $standInNotes.ToArray()
    }
}
