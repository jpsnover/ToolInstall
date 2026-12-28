# Recipe fitting, ranking, ambiguity detection, and recursive dependency planning.

function Test-TICommandInstalled {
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
                    $exp = Expand-TIPath -Path $h
                    $found = Test-TIExecutableFile -Directory $exp -CommandName $CommandName
                    if ($found) { return $found }
                }
            }
        }
    }

    return $null
}

function Test-TIToolInstalled {
    param([Parameter(Mandatory)][psobject]$Tool)

    foreach ($c in @($Tool.commands)) {
        $found = Test-TICommandInstalled -CommandName $c -Tool $Tool
        if ($found) {
            return [pscustomobject]@{ Installed = $true; Command = $c; Path = $found }
        }
    }
    return [pscustomobject]@{ Installed = $false; Command = $null; Path = $null }
}

function Get-TIStandIn {
    # The catalog tool that takes the place of a command ToolInstall cannot install itself (the catalog's
    # standsInFor: Notepad++ for notepad), or $null. Says nothing about whether the command is here already.
    param([Parameter(Mandatory)][string]$CommandName)
    Initialize-TICatalogIndex -OS (Get-TIPlatformInfo).OS
    if (-not $script:CommandIndex.ContainsKey($CommandName)) { return $null }
    return ($script:CommandIndex[$CommandName] | Where-Object { $_.standsInFor -and $CommandName -in @($_.standsInFor) } | Select-Object -First 1)
}

function Test-TIStartFailureObservation {
    # Versions up to 0.2.0 recorded "the package manager could not be started" as a failure of the recipe.
    # It says nothing about the recipe, so such records are ignored.
    param([psobject]$Observation)
    return ([string]$Observation.error -match 'failed with exit code -1\. .*"Start"')
}

function Test-TIOutdatedFailure {
    # A failure seen with another version of the catalog: the recipe may have been fixed since, so try again.
    param([psobject]$Observation)
    return ($Observation.catalogVersion -and [string]$Observation.catalogVersion -ne [string]$script:ShippedCatalogData.version)
}

function Get-TIRecipeObservationStatus {
    param(
        [Parameter(Mandatory)][psobject]$Tool,
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][string]$Scope,
        [psobject]$Platform = (Get-TIPlatformInfo)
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
            elseif ($obs.result -eq 'failed' -and -not (Test-TIStartFailureObservation -Observation $obs) -and -not (Test-TIOutdatedFailure -Observation $obs)) { $hasFailed = $true }
        }
    }

    return [pscustomobject]@{
        VerifiedOk   = $hasOk
        FailedBefore = $hasFailed
        Untested     = (-not $hasOk)
    }
}

function Select-TIFittingRecipes {
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [Parameter(Mandatory)][object[]]$Candidates,
        [Parameter(Mandatory)][string]$RequestedScope,
        [switch]$RetryFailed,   # offer recipes that failed here before
        [switch]$IgnoreMinOS,
        [psobject]$Platform = (Get-TIPlatformInfo),
        [psobject]$Config = (Get-TIEffectiveConfig)
    )

    $archPrefs = Get-TIArchPreference -Platform $Platform
    $allowedMechs = @($Config.Mechanisms) + @('preinstalled', 'url')
    $allowedSources = $Config.PolicyAllowedSources
    $learnedPrefId = Get-TILearnedPreference -Command $CommandName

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
                if (-not $IgnoreMinOS -and -not (Test-TIMinOS -MinOS $minOS -Platform $Platform)) { continue }

                if (-not (Test-TIWindowsType -Recipe $recipe -Platform $Platform)) { continue }

                # Failed observation check on this platform/scope
                $obsStatus = Get-TIRecipeObservationStatus -Tool $tool -Recipe $recipe -Scope $TargetScope -Platform $Platform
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

function Get-TIOldWindowsMessage {
    # When a newer Windows is all that a tool lacks, says which one. Returns $null when that is not the reason.
    param(
        [Parameter(Mandatory)][string]$CommandName,
        [Parameter(Mandatory)][object[]]$Candidates,
        [Parameter(Mandatory)][string]$RequestedScope,
        [Parameter(Mandatory)][psobject]$Platform,
        [Parameter(Mandatory)][psobject]$Config
    )
    if ($Platform.OS -ne 'windows') { return $null }
    $fit = Select-TIFittingRecipes -CommandName $CommandName -Candidates $Candidates -RequestedScope $RequestedScope -RetryFailed -IgnoreMinOS -Platform $Platform -Config $Config
    $best = @(@($fit.Matches) + @($fit.AlternateMatches) | Where-Object { $_ -and $_.Recipe.minOS } | Sort-Object { ConvertTo-TIVersion -VersionText $_.Recipe.minOS }) | Select-Object -First 1
    if ($null -eq $best -or (Test-TIMinOS -MinOS $best.Recipe.minOS -Platform $Platform)) { return $null }
    $build = { param($v) $x = ConvertTo-TIVersion -VersionText $v; if ($x.Build -gt 0) { $x.Build } else { "$($x.Major).$($x.Minor)" } }
    return "$($best.Tool.name) needs $(Format-TIWindowsVersion -Version $best.Recipe.minOS) or later. This PC has Windows build $(& $build $Platform.OSVersion)."
}

function Get-TIWindowsTypeMessage {
    # One sentence for each tool that is not for this kind of Windows, desktop or Server. Nothing when all are.
    param([Parameter(Mandatory)][object[]]$Candidates, [Parameter(Mandatory)][psobject]$Platform)
    foreach ($tool in @($Candidates | ForEach-Object { $_.Tool })) {
        $recipes = @($tool.recipes | Where-Object { $_ })
        if ($recipes.Count -eq 0 -or @($recipes | Where-Object { Test-TIWindowsType -Recipe $_ -Platform $Platform }).Count -gt 0) { continue }
        $text = if ($Platform.WindowsType -eq 'server') { "$($tool.name) does not support Windows Server." } else { "$($tool.name) works only on Windows Server." }
        $hint = $recipes | Where-Object { $_.PSObject.Properties['windowsTypeHint'] -and $_.windowsTypeHint } | Select-Object -First 1
        if ($hint) { $text += " $($hint.windowsTypeHint)" }
        $text
    }
}

function Get-TIMissingRootMessage {
    # A tool whose only recipes are 'preinstalled' comes with the OS: ToolInstall cannot install it. Returns why
    # a plan that needs it must stop, or $null when the tool has a real recipe.
    param([Parameter(Mandatory)][psobject]$Tool, [string]$NeededBy)
    if (@($Tool.recipes | Where-Object { $_.mechanism -ne 'preinstalled' }).Count -gt 0) { return $null }
    $cmd = @($Tool.commands)[0]
    $text = if ($NeededBy) { "Installing '$NeededBy' needs $cmd ($($Tool.name)), which is not on this machine." }
            else { "$cmd ($($Tool.name)) normally comes with the operating system, and ToolInstall cannot install it." }
    if ($Tool.PSObject.Properties['missingHint'] -and $Tool.missingHint) { $text += "`n$($Tool.missingHint)" }
    return $text
}

function Get-TIMissingRootSteps {
    param([Parameter(Mandatory)][psobject]$Tool, [Parameter(Mandatory)][string]$CommandName)
    if ($Tool.id -eq 'winget') {
        "Open PowerShell as administrator and run: Install-Tool '$CommandName'. ToolInstall then adds winget by itself"
        'Or run the commands above, under Problem, in PowerShell as administrator'
    } else { "Add $($Tool.name) to Windows: see Settings > System > Optional features"; "Then run: Install-Tool '$CommandName'" }
}

function New-TIBootstrapMatch {
    # In an administrator session ToolInstall adds a missing winget itself, as a step of the plan. Returns $null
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

function New-TIPlanStep {
    param(
        [int]$Order,
        [Parameter(Mandatory)][psobject]$FitMatch,
        [Parameter(Mandatory)][string]$CommandName,
        [psobject]$Platform = (Get-TIPlatformInfo),
        [bool]$IsDependency = $false
    )

    $tool = $FitMatch.Tool
    $recipe = $FitMatch.Recipe
    $cmdSpec = Get-TIInstallCommandSpec -Recipe $recipe -Scope $FitMatch.Scope -Arch $FitMatch.Arch -Platform $Platform

    $resume = $true
    if ($null -ne $recipe.PSObject.Properties['resume'] -and $null -ne $recipe.resume) {
        $resume = [bool]$recipe.resume
    }

    $envObj = if ($null -ne $recipe.PSObject.Properties['env']) { $recipe.env } else { $null }
    $sessInit = if ($null -ne $recipe.PSObject.Properties['sessionInit']) { [string]$recipe.sessionInit } else { $null }

    return [pscustomobject]@{
        PSTypeName          = 'ToolInstall.PlanStep'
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
        Setup               = @(New-TISetupPlanItems -Tool $tool)
        Tool                = $tool
        Recipe              = $recipe
    }
}

function New-TIPlan {
    param(
        [Parameter(Mandatory)][string[]]$Commands,
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope,
        [hashtable]$PreferredToolByCommand = @{},
        [string]$ToolId,   # plan this catalog tool only, whatever else provides the command
        [psobject]$Platform = (Get-TIPlatformInfo),
        [psobject]$Config = (Get-TIEffectiveConfig),
        [switch]$SkipNetwork,
        [scriptblock]$ConfirmNetworkSearch = $null
    )

    Initialize-TICatalogIndex -OS $Platform.OS
    $Platform = Confirm-TINativeArch -Platform $Platform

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
    $planSteps = @()
    $maxDepth = [Math]::Max(1, [int]$Config.MaxDepth)

    # Recursive DFS resolver for a toolId (declared in `requires`)
    $resolveDependency = {
        param([string]$DepId, [int]$Depth, [string]$DepScope)

        if ($Depth -gt $maxDepth) {
            throw (New-TIError -Goal "Working out what '$cmdName' needs" -Problem "The tools that it needs go more than $maxDepth levels deep, at '$DepId'." -NextSteps "Install that tool first: Install-Tool '$DepId'", "Allow more levels: Set-TIConfig -MaxDepth $($maxDepth + 5)" -ErrorId TooDeep)
        }
        if ($visiting.Contains($DepId)) {
            throw (New-TIError -Goal "Working out what '$cmdName' needs" -Problem "The recipes need each other, in a cycle: $(@($visiting) + $DepId -join ' -> ')." -NextSteps "Look at what the recipe needs: (Get-TIRecipe -Command '$cmdName').recipes.requires", "If you did not add it yourself, get the newest catalog: Update-TICatalog", "Install '$DepId' from its own website first" -ErrorId DependencyCycle)
        }
        if ($addedToolIds.Contains($DepId)) {
            return
        }

        $depTool = $null
        if ($script:ToolIdIndex.ContainsKey($DepId)) {
            $depTool = $script:ToolIdIndex[$DepId]
        } else {
            # Fallback: resolve by command name through resolver chain
            $depCands = @(Resolve-TICommandCandidates -CommandName $DepId -Platform $Platform -Config $Config -SkipNetwork:$SkipNetwork)
            if ($depCands.Count -gt 0) {
                $depTool = $depCands[0].Tool
            }
        }

        if ($null -eq $depTool) {
            throw (New-TIError -Goal "Working out what '$cmdName' needs" -Problem "It needs '$DepId', and there is no recipe for that." -NextSteps 'Get the newest catalog, which may have it: Update-TICatalog', "Search for it: Find-TIRecipe -Query '$DepId' -IncludeIndex" -ErrorId MissingDependency -Category ObjectNotFound -TargetObject $DepId)
        }

        # Skip dependency if already installed on this machine
        $instCheck = Test-TIToolInstalled -Tool $depTool
        if ($instCheck.Installed) {
            return
        }
        $missingRoot = Get-TIMissingRootMessage -Tool $depTool -NeededBy $cmdName
        if ($missingRoot) {
            $boot = New-TIBootstrapMatch -Tool $depTool -Platform $Platform -Config $Config
            if ($null -eq $boot) { throw (New-TIError -Goal "Working out what '$cmdName' needs" -Problem $missingRoot -NextSteps (Get-TIMissingRootSteps -Tool $depTool -CommandName $cmdName) -ErrorId MissingDependency -Category ObjectNotFound -TargetObject $depTool.id) }
            $null = $addedToolIds.Add($depTool.id)
            $orderedSteps.Add((New-TIPlanStep -Order ($orderedSteps.Count + 1) -FitMatch $boot -CommandName @($depTool.commands)[0] -Platform $Platform -IsDependency $true))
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
            $fit = Select-TIFittingRecipes -CommandName $DepId -Candidates @($depCand) -RequestedScope $DepScope -RetryFailed:([bool]$ToolId) -Platform $Platform -Config $Config
            $chosen = if ($fit.Matches.Count -gt 0) {
                $fit.Matches[0]
            } elseif ($fit.ScopeFallbackAvailable -and $fit.AlternateMatches.Count -gt 0) {
                $warnings.Add("Dependency '$($depTool.name)' is only available in $($fit.AlternateScope) scope.")
                $fit.AlternateMatches[0]
            } else {
                $old = Get-TIOldWindowsMessage -CommandName $DepId -Candidates @($depCand) -RequestedScope $DepScope -Platform $Platform -Config $Config
                if (-not $old) { $old = Get-TIWindowsTypeMessage -Candidates @($depCand) -Platform $Platform }
                if (-not $old) { $old = "None of its recipes fits $($Platform.OS) $($Platform.OSVersion) ($($Platform.NativeArch)) and your settings." }
                throw (New-TIError -Goal "Working out what '$cmdName' needs" -Problem "Installing '$cmdName' needs $($depTool.name). $old" -NextSteps "See what its recipes need: (Get-TIRecipe -Id '$($depTool.id)').recipes", 'Check which package managers are allowed: Get-TIConfig -IncludePolicy', "Install $($depTool.name) from its own website" -ErrorId NoFittingRecipe -TargetObject $depTool.id)
            }

            foreach ($req in @($chosen.Recipe.requires)) {
                if (-not [string]::IsNullOrWhiteSpace($req)) {
                    & $resolveDependency $req ($Depth + 1) $DepScope
                }
            }

            if ($chosen.Recipe.mechanism -ne 'preinstalled' -and $addedToolIds.Add($depTool.id)) {
                $step = New-TIPlanStep -Order ($orderedSteps.Count + 1) -FitMatch $chosen -CommandName (@($depTool.commands)[0]) -Platform $Platform -IsDependency $true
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
            $standIn = Get-TIStandIn -CommandName $c
            if ($null -eq $standIn) { $c; continue }
            if (Test-TICommandInstalled -CommandName $c) {
                $planError = $failureNote = "$c is already on this machine."
                $planSteps = @("Run $c in a new PowerShell window", "See which file it is: Get-Command $c")
                continue
            }
            $standInNotes.Add("$c is not on this machine, and ToolInstall cannot install it. $($standIn.name) will be installed in its place.")
            @($standIn.commands)[0]
        })
    }
    foreach ($cmdName in $normalizedCmds) {
        if ($planError) { break }
        # Typo check first (before any network/index/LLM lookup)
        $typo = Find-TITypoMatch -Name $cmdName
        if ($null -ne $typo) {
            $typoSuggestion = $typo
            $planError = "'$cmdName' looks like a typo for existing command '$($typo.Suggestion)'."
            $planSteps = @("If you meant '$($typo.Suggestion)', run that", "If '$cmdName' is right, search for it: Find-TIRecipe -Query '$cmdName' -IncludeIndex")
            break
        }

        $candidates = @(if ($ToolId) {
            if ($script:ToolIdIndex.ContainsKey($ToolId)) {
                $only = $script:ToolIdIndex[$ToolId]
                [pscustomobject]@{ Tool = $only; ResolverSource = [string]$only.CatalogLayer; Trust = 'Catalog'; Publisher = $null; Reason = $null }
            }
        } else {
            Resolve-TICommandCandidates -CommandName $cmdName -Platform $Platform -Config $Config -SkipNetwork:$SkipNetwork -ConfirmNetworkSearch $ConfirmNetworkSearch
        })
        if ($candidates.Count -eq 0) {
            $planError = "No recipe found for command '$cmdName'."
            $planSteps = @("Check the spelling of '$cmdName'", "Search the package indexes: Find-TIRecipe -Query '$cmdName' -IncludeIndex", 'Get the newest catalog, which may have it: Update-TICatalog')
            break
        }

        # Something that only comes with the OS cannot be installed in any scope, so say so before asking about scope.
        if ($candidates.Count -eq 1 -and -not (Test-TIToolInstalled -Tool $candidates[0].Tool).Installed) {
            $missingRoot = Get-TIMissingRootMessage -Tool $candidates[0].Tool
            if ($missingRoot) {
                $boot = New-TIBootstrapMatch -Tool $candidates[0].Tool -Platform $Platform -Config $Config
                if ($null -ne $boot) {
                    if ($addedToolIds.Add($boot.Tool.id)) {
                        $orderedSteps.Add((New-TIPlanStep -Order ($orderedSteps.Count + 1) -FitMatch $boot -CommandName $cmdName -Platform $Platform))
                    }
                    continue
                }
                $planError = $missingRoot
                $failureNote = $missingRoot
                $planSteps = @(Get-TIMissingRootSteps -Tool $candidates[0].Tool -CommandName $cmdName)
                break
            }
        }

        $fit = Select-TIFittingRecipes -CommandName $cmdName -Candidates $candidates -RequestedScope $requestedScope -RetryFailed:([bool]$ToolId) -Platform $Platform -Config $Config

        $wrongType = @(Get-TIWindowsTypeMessage -Candidates $candidates -Platform $Platform)
        if ($fit.Matches.Count -gt 0) { foreach ($w in $wrongType) { $warnings.Add($w) } }   # another tool fits; say why this one is not offered

        if ($fit.Matches.Count -eq 0) {
            if ($fit.ScopeFallbackAvailable) {
                $scopeFallbackInfo = [pscustomobject]@{
                    Command          = $cmdName
                    RequestedScope   = $requestedScope
                    AlternateScope   = $fit.AlternateScope
                    AlternateMatches = $fit.AlternateMatches
                }
                $planError = "No recipe for '$cmdName' supports scope '$requestedScope'. Available in '$($fit.AlternateScope)' scope."
                $planSteps = @("Install it in that scope: Install-Tool '$(@($fit.AlternateMatches)[0].Tool.id)' -Scope $($fit.AlternateScope)")
            } else {
                $planError = "No recipe for '$cmdName' fits $($Platform.OS) $($Platform.OSVersion) ($($Platform.NativeArch)) under current policy."
                $planSteps = @("See what the recipes need: (Get-TIRecipe -Command '$cmdName').recipes", 'Check which package managers and sources are allowed: Get-TIConfig -IncludePolicy')
                # A recipe held back by an earlier failure must say so; otherwise it looks like ToolInstall knows nothing.
                $prior = @($candidates | ForEach-Object { $_.Tool.observations } | Where-Object {
                        $_.result -eq 'failed' -and $_.arch -eq $Platform.NativeArch -and $_.osVersion -eq $Platform.OSVersion
                    }) | Select-Object -Last 1
                $old = Get-TIOldWindowsMessage -CommandName $cmdName -Candidates $candidates -RequestedScope $requestedScope -Platform $Platform -Config $Config
                if ($old -or $wrongType.Count -gt 0) {
                    $planError = $failureNote = (@($wrongType) + @($old) | Where-Object { $_ }) -join "`n"
                    $planSteps = @("Look for another tool that does the same: Find-TIRecipe -Query '$cmdName'", $(if ($old) { 'Or update Windows: Settings > Windows Update' }))
                } elseif ($prior) {
                    $failureNote = "'$cmdName' is not offered because installing it failed here on $($prior.date): $(([string]$prior.error -split "`n")[0])"
                    $planSteps = @("Install it anyway: Install-Tool '$($candidates[0].Tool.id)'", "Or forget the failure: remove its entry from '$(Get-TILearnedCatalogPath)'", 'See the saved details: Get-TIFailure')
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
            Get-TILearnedPreference -Command $cmdName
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
            $planError = Get-TIErrorProblem $_
            $planSteps = @(Get-TIErrorSteps $_ -Default "See what the recipe needs: (Get-TIRecipe -Command '$cmdName').recipes")
            $failureNote = $planError   # the command is known; say why it is not offered
            break
        }

        if ($addedToolIds.Add($selectedMatch.Tool.id)) {
            $step = New-TIPlanStep -Order ($orderedSteps.Count + 1) -FitMatch $selectedMatch -CommandName $cmdName -Platform $Platform -IsDependency $false
            if ($step.ElevationWarning) { $warnings.Add("$($step.ToolName): $($step.ElevationWarning)") }
            if ($step.Emulated) { $warnings.Add("$($step.ToolName): installing $($step.Arch) build under emulation on $($Platform.NativeArch).") }
            if (-not $step.Resume) { $warnings.Add("$($step.ToolName): cannot auto-resume immediately after install (restart or new session may be required).") }
            $orderedSteps.Add($step)
        }
    }

    # A standard user cannot answer a UAC prompt with a click: say up front which steps need an administrator.
    $elevationType = if ($Platform.PSObject.Properties['ElevationType'] -and $Platform.ElevationType) { $Platform.ElevationType } else { Get-TIElevationType }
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
        PSTypeName             = 'ToolInstall.Plan'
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
        NextSteps              = [string[]]@($planSteps | Where-Object { $_ })
        StandInNotes           = $standInNotes.ToArray()
    }
}
