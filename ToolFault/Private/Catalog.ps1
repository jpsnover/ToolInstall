# Two-layer catalog (Shipped + Learned), in-memory command index, observations, and sanitization.

function ConvertTo-ToolFaultPortablePath {
    param(
        [string]$Path,
        [switch]$ScrubUserName
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }

    $result = $Path
    if ($IsWindows) {
        $mappings = @(
            @{ Env = $env:LOCALAPPDATA;           Token = '%LOCALAPPDATA%' }
            @{ Env = $env:APPDATA;                Token = '%APPDATA%' }
            @{ Env = $env:USERPROFILE;            Token = '%USERPROFILE%' }
            @{ Env = ${env:ProgramFiles(x86)};    Token = '%ProgramFiles(x86)%' }
            @{ Env = $env:ProgramFiles;           Token = '%ProgramFiles%' }
            @{ Env = $env:ProgramData;            Token = '%ProgramData%' }
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Env) } |
            Sort-Object { $_.Env.Length } -Descending

        foreach ($m in $mappings) {
            $prefix = $m.Env.TrimEnd('\', '/')
            if ($result.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                $rest = $result.Substring($prefix.Length)
                if ($rest.Length -eq 0 -or $rest[0] -eq '\' -or $rest[0] -eq '/') {
                    $result = $m.Token + $rest
                    break
                }
            }
        }
    } else {
        if (-not [string]::IsNullOrWhiteSpace($HOME)) {
            $homePrefix = $HOME.TrimEnd('/')
            if ($result.StartsWith($homePrefix, [System.StringComparison]::Ordinal)) {
                $rest = $result.Substring($homePrefix.Length)
                if ($rest.Length -eq 0 -or $rest[0] -eq '/') {
                    $result = '~' + $rest
                }
            }
        }
    }

    if ($ScrubUserName) {
        $userName = [System.Environment]::UserName
        if (-not [string]::IsNullOrWhiteSpace($userName)) {
            $escaped = [regex]::Escape($userName)
            if ($IsWindows) {
                $result = [regex]::Replace($result, "(?i)\\Users\\$escaped(?=[\\/]|$)", '%USERPROFILE%')
                $result = [regex]::Replace($result, "(?i)$escaped", '<user>')
            } else {
                $result = [regex]::Replace($result, "/home/$escaped(?=/|$)", '~')
                $result = [regex]::Replace($result, "/Users/$escaped(?=/|$)", '~')
                $result = [regex]::Replace($result, $escaped, '<user>')
            }
        }
    }

    return $result
}

function Expand-ToolFaultPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }

    $expanded = $Path
    if ($IsWindows) {
        $expanded = [Environment]::ExpandEnvironmentVariables($expanded)
        if ($expanded -like '~/*' -or $expanded -like '~\*' -or $expanded -eq '~') {
            $expanded = $env:USERPROFILE + $expanded.Substring(1)
        }
    } else {
        if ($expanded -like '~/*' -or $expanded -eq '~') {
            $expanded = $HOME + $expanded.Substring(1)
        }
        $expanded = [regex]::Replace($expanded, '\$([A-Za-z_][A-Za-z0-9_]*)', {
            param($m)
            $val = [Environment]::GetEnvironmentVariable($m.Groups[1].Value)
            if ($null -ne $val) { $val } else { $m.Value }
        })
    }
    return $expanded
}

function Test-ToolFaultSafeCatalogPath {
    param([Parameter(Mandatory)][string]$Path)

    # Reject UNC / network shares
    if ($Path.StartsWith('\\') -or $Path.StartsWith('//')) {
        Add-ToolFaultTrace "Refused learned catalog on network share: $Path"
        return $false
    }

    if (-not (Test-Path -LiteralPath $Path)) {
        return $true
    }

    if ($IsWindows) {
        try {
            $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
            foreach ($ace in $acl.Access) {
                if ($ace.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow) {
                    $id = $ace.IdentityReference.Value
                    if ($id -match '^(Everyone|BUILTIN\\Users|NT AUTHORITY\\Authenticated Users)$') {
                        $writeMask = [System.Security.AccessControl.FileSystemRights]::Write -bor
                                     [System.Security.AccessControl.FileSystemRights]::Modify -bor
                                     [System.Security.AccessControl.FileSystemRights]::FullControl
                        if (($ace.FileSystemRights -band $writeMask) -ne 0) {
                            Add-ToolFaultTrace "Refused shared/world-writable learned catalog ($id): $Path"
                            return $false
                        }
                    }
                }
            }
        } catch {
            Add-ToolFaultTrace "ACL inspection skipped for '$Path': $($_.Exception.Message)"
        }
    } else {
        try {
            $mode = (& stat -c '%a' $Path 2>$null)
            if ($mode -and $mode.Length -ge 3) {
                $otherBits = [int]($mode[$mode.Length - 1].ToString())
                if (($otherBits -band 2) -ne 0) {
                    Add-ToolFaultTrace "Refused world-writable learned catalog (mode $mode): $Path"
                    return $false
                }
            }
        } catch { }
    }

    return $true
}

function Test-ToolFaultNewerCatalog {
    # Whether catalog A is newer than B: by version (yyyy.M.d or yyyy.M.d.n), or by date for files without one.
    param([Parameter(Mandatory)]$A, [Parameter(Mandatory)]$B)
    $va = $A.version -as [version]; $vb = $B.version -as [version]
    if ($va -and $vb) { return $va -gt $vb }
    return ([string]$A.generated -gt [string]$B.generated)
}

function Get-ToolFaultShippedCatalogPath {
    param([string]$OS)
    if ([string]::IsNullOrWhiteSpace($OS)) {
        $OS = (Get-ToolFaultPlatformInfo).OS
    }

    $bundled = Join-Path (Join-Path $script:ModuleRoot 'Catalog') "$OS.json"
    $updated = Join-Path (Get-ToolFaultDataDir) "catalog-$OS.json"

    if ((Test-Path -LiteralPath $updated) -and (Test-ToolFaultSafeCatalogPath -Path $updated)) {
        if (-not (Test-Path -LiteralPath $bundled)) {
            return $updated
        }
        try {
            $bMeta = Get-Content -LiteralPath $bundled -Raw -Encoding utf8 | ConvertFrom-Json
            $uMeta = Get-Content -LiteralPath $updated -Raw -Encoding utf8 | ConvertFrom-Json
            if ($uMeta.schema -eq 1 -and (Test-ToolFaultNewerCatalog -A $uMeta -B $bMeta)) {
                return $updated
            }
        } catch {
            Add-ToolFaultTrace "Ignoring invalid updated catalog cache '$updated': $($_.Exception.Message)"
        }
    }

    return $bundled
}

function Get-ToolFaultLearnedCatalogPath {
    return Join-Path (Get-ToolFaultDataDir) 'learned.json'
}

function Read-ToolFaultCatalogFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Layer
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }
    try {
        $data = Get-Content -LiteralPath $Path -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $data -or $null -eq $data.tools) {
            return $null
        }
        return $data
    } catch {
        Add-ToolFaultTrace "Failed reading $Layer catalog '$Path': $($_.Exception.Message)"
        return $null
    }
}

function Set-ToolFaultNoteProperty {
    param($Object, [string]$Name, $Value)
    $existing = $Object.PSObject.Properties[$Name]
    if ($null -ne $existing) { $existing.Value = $Value }
    else { $Object.PSObject.Properties.Add([psnoteproperty]::new($Name, $Value)) }
}

function Initialize-ToolFaultCatalogIndex {
    param(
        [string]$OS,
        [switch]$Force
    )

    if ([string]::IsNullOrWhiteSpace($OS)) {
        $OS = (Get-ToolFaultPlatformInfo).OS
    }

    if (-not $Force -and $script:CatalogLoadedOS -eq $OS -and $null -ne $script:CommandIndex) {
        return
    }

    $shippedPath = Get-ToolFaultShippedCatalogPath -OS $OS
    $learnedPath = Get-ToolFaultLearnedCatalogPath

    $shippedData = Read-ToolFaultCatalogFile -Path $shippedPath -Layer 'Shipped'
    $learnedData = $null
    if ((Test-Path -LiteralPath $learnedPath) -and (Test-ToolFaultSafeCatalogPath -Path $learnedPath)) {
        $learnedData = Read-ToolFaultCatalogFile -Path $learnedPath -Layer 'Learned'
    }

    $shippedTools = [System.Collections.Generic.List[psobject]]::new()
    $learnedTools = [System.Collections.Generic.List[psobject]]::new()
    $mergedById   = [System.Collections.Generic.Dictionary[string, psobject]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $cmdIndex     = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[psobject]]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $learnedPrefs = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    if ($null -ne $shippedData -and $null -ne $shippedData.tools) {
        foreach ($t in @($shippedData.tools)) {
            $clone = $t   # freshly parsed from the file; no clone needed
            # Direct property adds: Add-Member costs about 0.3 ms a call, and this loop makes several hundred.
            Set-ToolFaultNoteProperty -Object $clone -Name 'CatalogLayer' -Value 'Shipped'
            foreach ($r in @($clone.recipes)) { Set-ToolFaultNoteProperty -Object $r -Name 'CatalogLayer' -Value 'Shipped' }
            if ($null -eq $clone.observations) { Set-ToolFaultNoteProperty -Object $clone -Name 'observations' -Value @() }
            $shippedTools.Add($clone)
            $mergedById[$clone.id] = $clone
        }
    }

    # Shipped setup declarations live beside the catalog: Catalog/<os>.setup.json, keyed by tool id.
    $setupPath = Join-Path (Join-Path $script:ModuleRoot 'Catalog') "$OS.setup.json"
    if (Test-Path -LiteralPath $setupPath) {
        try {
            $setupData = Get-Content -LiteralPath $setupPath -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $script:ShippedSetupVersion = [string]$setupData.version
            foreach ($prop in $setupData.setup.PSObject.Properties) {
                if ($mergedById.ContainsKey($prop.Name)) {
                    Set-ToolFaultNoteProperty -Object $mergedById[$prop.Name] -Name 'setup' -Value @($prop.Value)
                }
            }
        } catch {
            Add-ToolFaultTrace "Failed reading setup declarations '$setupPath': $($_.Exception.Message)"
        }
    }

    if ($null -ne $learnedData) {
        if ($null -ne $learnedData.preferences) {
            foreach ($prop in $learnedData.preferences.PSObject.Properties) {
                $learnedPrefs[$prop.Name] = [string]$prop.Value
            }
        }
        if ($null -ne $learnedData.tools) {
            foreach ($lt in @($learnedData.tools)) {
                $lClone = $lt   # freshly parsed from the file; no clone needed
                $lClone | Add-Member -NotePropertyName 'CatalogLayer' -NotePropertyValue 'Learned' -Force
                foreach ($r in @($lClone.recipes)) {
                    $r | Add-Member -NotePropertyName 'CatalogLayer' -NotePropertyValue 'Learned' -Force
                }
                if ($null -eq $lClone.observations) {
                    $lClone | Add-Member -NotePropertyName 'observations' -NotePropertyValue @() -Force
                }
                $learnedTools.Add($lClone)

                if ($mergedById.ContainsKey($lClone.id)) {
                    $existing = $mergedById[$lClone.id]
                    # Merge observations from learned layer onto the shipped tool view
                    $obsList = [System.Collections.Generic.List[object]]::new()
                    foreach ($o in @($existing.observations)) { $obsList.Add($o) }
                    foreach ($o in @($lClone.observations))   { $obsList.Add($o) }
                    $existing.observations = $obsList.ToArray()

                    # Merge any newly learned recipes or learned `requires` additions
                    $recipeList = [System.Collections.Generic.List[object]]::new()
                    foreach ($er in @($existing.recipes)) { $recipeList.Add($er) }
                    foreach ($lr in @($lClone.recipes)) {
                        $match = $recipeList | Where-Object { $_.mechanism -eq $lr.mechanism -and $_.package -eq $lr.package } | Select-Object -First 1
                        if ($null -ne $match) {
                            # Merge any newly discovered undeclared `requires`
                            $reqSet = [System.Collections.Generic.List[string]]::new()
                            foreach ($rq in @($match.requires)) { if (-not $reqSet.Contains($rq)) { $reqSet.Add($rq) } }
                            foreach ($rq in @($lr.requires))    { if (-not $reqSet.Contains($rq)) { $reqSet.Add($rq) } }
                            $match.requires = $reqSet.ToArray()
                        } else {
                            $recipeList.Add($lr)
                        }
                    }
                    $existing.recipes = $recipeList.ToArray()
                } else {
                    $mergedById[$lClone.id] = $lClone
                }
            }
        }
    }

    # Build command -> tools index from merged tools (shipped + learned)
    foreach ($tool in $mergedById.Values) {
        $names = if ($tool.standsInFor) { @($tool.commands) + @($tool.standsInFor) } else { @($tool.commands) }
        foreach ($cmd in $names) {
            if ([string]::IsNullOrWhiteSpace($cmd)) { continue }
            $key = $cmd.ToLowerInvariant()
            if (-not $cmdIndex.ContainsKey($key)) {
                $cmdIndex[$key] = [System.Collections.Generic.List[psobject]]::new()
            }
            $cmdIndex[$key].Add($tool)
        }
    }

    $script:CatalogLoadedOS = $OS
    $script:ShippedCatalogData = $shippedData
    $script:LearnedCatalogData = $learnedData
    $script:ShippedTools = $shippedTools.ToArray()
    $script:LearnedTools = $learnedTools.ToArray()
    $script:ToolIdIndex = $mergedById
    $script:CommandIndex = $cmdIndex
    $script:LearnedPreferences = $learnedPrefs
    if (Get-Command -Name Update-ToolFaultHintIndex -ErrorAction Ignore) { Update-ToolFaultHintIndex }
}

function Get-ToolFaultLearnedCatalogObject {
    $path = Get-ToolFaultLearnedCatalogPath
    $plat = Get-ToolFaultPlatformInfo
    if ((Test-Path -LiteralPath $path) -and (Test-ToolFaultSafeCatalogPath -Path $path)) {
        try {
            $obj = Get-Content -LiteralPath $path -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $obj.tools) {
                $obj | Add-Member -NotePropertyName 'tools' -NotePropertyValue @() -Force
            }
            if ($null -eq $obj.preferences) {
                $obj | Add-Member -NotePropertyName 'preferences' -NotePropertyValue ([pscustomobject]@{}) -Force
            }
            return $obj
        } catch {
            Add-ToolFaultTrace "Creating fresh learned catalog object after parse error: $($_.Exception.Message)"
        }
    }

    return [pscustomobject]@{
        schema      = 1
        os          = $plat.OS
        generated   = [DateTime]::UtcNow.ToString('yyyy-MM-dd')
        description = 'ToolFault user learned catalog.'
        preferences = [pscustomobject]@{}
        tools       = @()
    }
}

function Save-ToolFaultLearnedCatalogObject {
    param([Parameter(Mandatory)][psobject]$CatalogObject)

    $dataDir = Get-ToolFaultDataDir
    if (-not (Test-Path -LiteralPath $dataDir)) {
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    }

    $path = Get-ToolFaultLearnedCatalogPath
    if (-not (Test-ToolFaultSafeCatalogPath -Path $path)) {
        throw "Refusing to write learned catalog to unsafe path '$path'."
    }

    $CatalogObject.generated = [DateTime]::UtcNow.ToString('yyyy-MM-dd')
    $tmp = "$path.tmp.$([Guid]::NewGuid().ToString('N'))"
    $json = $CatalogObject | ConvertTo-Json -Depth 15
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $path -Force

    Initialize-ToolFaultCatalogIndex -Force
}

function Add-ToolFaultObservation {
    param(
        [Parameter(Mandatory)][psobject]$Tool,
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][ValidateSet('ok', 'failed')][string]$Result,
        [string]$Scope,
        [string]$BinArch,
        [string]$ToolVersion,
        [string]$Location,
        [string[]]$PathAdded = @(),
        [string]$Runtime,
        [string]$ErrorMessage,
        [psobject]$EnvApplied,
        [string]$SessionInitApplied,
        [object[]]$Setup = @()
    )

    # Adding winget is built in, not a catalog recipe, so there is nothing to learn about it.
    if ($Recipe.mechanism -eq 'winget-bootstrap') { return $null }

    $plat = Get-ToolFaultPlatformInfo
    $learned = Get-ToolFaultLearnedCatalogObject

    $portableLocation = if ($Location) { ConvertTo-ToolFaultPortablePath -Path $Location } else { $null }
    $portablePaths = @(
        foreach ($p in @($PathAdded)) {
            if (-not [string]::IsNullOrWhiteSpace($p)) {
                ConvertTo-ToolFaultPortablePath -Path $p
            }
        }
    )

    $obs = [ordered]@{
        date        = [DateTime]::UtcNow.ToString('yyyy-MM-dd')
        osVersion   = $plat.OSVersion
        arch        = $plat.NativeArch
        binArch     = $BinArch
        scope       = $Scope
        mechanism   = $Recipe.mechanism
        package     = $Recipe.package
        toolVersion = $ToolVersion
        location    = $portableLocation
        pathAdded   = $portablePaths
        result      = $Result
        catalogVersion = [string]$script:ShippedCatalogData.version
    }
    if ($Runtime)            { $obs['runtime']     = $Runtime }
    if ($ErrorMessage)       { $obs['error']       = $ErrorMessage }
    if ($EnvApplied)         { $obs['env']         = $EnvApplied }
    if ($SessionInitApplied) { $obs['sessionInit'] = $SessionInitApplied }
    if (@($Setup).Count -gt 0) { $obs['setup'] = @($Setup | ForEach-Object { [ordered]@{ id = $_.Id; result = $_.Result } }) }

    $obsObj = [pscustomobject]$obs

    $toolsList = [System.Collections.Generic.List[object]]::new()
    foreach ($t in @($learned.tools)) { $toolsList.Add($t) }

    $entry = $toolsList | Where-Object { $_.id -eq $Tool.id } | Select-Object -First 1
    if ($null -eq $entry) {
        # Strip runtime-only CatalogLayer property before persisting
        $cleanRecipe = ($Recipe | ConvertTo-Json -Depth 10 | ConvertFrom-Json)
        if ($cleanRecipe.PSObject.Properties['CatalogLayer']) {
            $cleanRecipe.PSObject.Properties.Remove('CatalogLayer')
        }
        $entry = [pscustomobject]@{
            id             = $Tool.id
            name           = $Tool.name
            category       = if ($Tool.category) { $Tool.category } else { 'cli' }
            commands       = @($Tool.commands)
            commandsSource = if ($Tool.commandsSource) { $Tool.commandsSource } else { 'curated' }
            verify         = if ($Tool.verify) { $Tool.verify } else { [pscustomobject]@{ type = 'exists'; command = (@($Tool.commands)[0]) } }
            recipes        = @($cleanRecipe)
            observations   = @($obsObj)
        }
        $toolsList.Add($entry)
    } else {
        # Ensure recipe is present in learned entry
        $rList = [System.Collections.Generic.List[object]]::new()
        foreach ($r in @($entry.recipes)) { $rList.Add($r) }
        $existingR = $rList | Where-Object { $_.mechanism -eq $Recipe.mechanism -and $_.package -eq $Recipe.package } | Select-Object -First 1
        if ($null -eq $existingR) {
            $cleanRecipe = ($Recipe | ConvertTo-Json -Depth 10 | ConvertFrom-Json)
            if ($cleanRecipe.PSObject.Properties['CatalogLayer']) {
                $cleanRecipe.PSObject.Properties.Remove('CatalogLayer')
            }
            $rList.Add($cleanRecipe)
            $entry.recipes = $rList.ToArray()
        }

        $oList = [System.Collections.Generic.List[object]]::new()
        foreach ($o in @($entry.observations)) { $oList.Add($o) }
        $oList.Add($obsObj)
        $entry.observations = $oList.ToArray()
    }

    $learned.tools = $toolsList.ToArray()
    Save-ToolFaultLearnedCatalogObject -CatalogObject $learned
    return $obsObj
}

function Add-ToolFaultLearnedDependency {
    param(
        [Parameter(Mandatory)][psobject]$Tool,
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][string]$DependencyToolId
    )

    $learned = Get-ToolFaultLearnedCatalogObject
    $toolsList = [System.Collections.Generic.List[object]]::new()
    foreach ($t in @($learned.tools)) { $toolsList.Add($t) }

    $entry = $toolsList | Where-Object { $_.id -eq $Tool.id } | Select-Object -First 1
    if ($null -eq $entry) {
        $cleanRecipe = ($Recipe | ConvertTo-Json -Depth 10 | ConvertFrom-Json)
        if ($cleanRecipe.PSObject.Properties['CatalogLayer']) {
            $cleanRecipe.PSObject.Properties.Remove('CatalogLayer')
        }
        $reqList = [System.Collections.Generic.List[string]]::new()
        foreach ($rq in @($cleanRecipe.requires)) { if (-not $reqList.Contains($rq)) { $reqList.Add($rq) } }
        if (-not $reqList.Contains($DependencyToolId)) { $reqList.Add($DependencyToolId) }
        $cleanRecipe | Add-Member -NotePropertyName 'requires' -NotePropertyValue $reqList.ToArray() -Force

        $entry = [pscustomobject]@{
            id             = $Tool.id
            name           = $Tool.name
            category       = if ($Tool.category) { $Tool.category } else { 'cli' }
            commands       = @($Tool.commands)
            commandsSource = if ($Tool.commandsSource) { $Tool.commandsSource } else { 'curated' }
            verify         = $Tool.verify
            recipes        = @($cleanRecipe)
            observations   = @()
        }
        $toolsList.Add($entry)
    } else {
        $rMatch = @($entry.recipes) | Where-Object { $_.mechanism -eq $Recipe.mechanism -and $_.package -eq $Recipe.package } | Select-Object -First 1
        if ($null -ne $rMatch) {
            $reqList = [System.Collections.Generic.List[string]]::new()
            foreach ($rq in @($rMatch.requires)) { if (-not $reqList.Contains($rq)) { $reqList.Add($rq) } }
            if (-not $reqList.Contains($DependencyToolId)) { $reqList.Add($DependencyToolId) }
            $rMatch | Add-Member -NotePropertyName 'requires' -NotePropertyValue $reqList.ToArray() -Force
        }
    }

    $learned.tools = $toolsList.ToArray()
    Save-ToolFaultLearnedCatalogObject -CatalogObject $learned
}

function Set-ToolFaultLearnedPreference {
    param(
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$ToolId
    )
    $learned = Get-ToolFaultLearnedCatalogObject
    $key = $Command.ToLowerInvariant()
    $learned.preferences | Add-Member -NotePropertyName $key -NotePropertyValue $ToolId -Force
    Save-ToolFaultLearnedCatalogObject -CatalogObject $learned
}

function Get-ToolFaultLearnedPreference {
    param([Parameter(Mandatory)][string]$Command)
    Initialize-ToolFaultCatalogIndex
    $key = $Command.ToLowerInvariant()
    if ($script:LearnedPreferences.ContainsKey($key)) {
        return $script:LearnedPreferences[$key]
    }
    return $null
}

function Get-ToolFaultLearnedPathDirectories {
    Initialize-ToolFaultCatalogIndex
    $dirs = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($t in @($script:LearnedTools)) {
        foreach ($o in @($t.observations)) {
            if ($o.result -ne 'ok') { continue }
            foreach ($p in @($o.pathAdded)) {
                $exp = Expand-ToolFaultPath -Path $p
                if (-not [string]::IsNullOrWhiteSpace($exp) -and (Test-Path -LiteralPath $exp -PathType Container)) {
                    if ($seen.Add($exp)) { $dirs.Add($exp) }
                }
            }
            if ($o.location) {
                $expLoc = Expand-ToolFaultPath -Path $o.location
                if (-not [string]::IsNullOrWhiteSpace($expLoc) -and (Test-Path -LiteralPath $expLoc -PathType Leaf)) {
                    $parent = Split-Path -Parent $expLoc
                    if ((Test-Path -LiteralPath $parent -PathType Container) -and $seen.Add($parent)) {
                        $dirs.Add($parent)
                    }
                }
            }
        }
    }

    return $dirs.ToArray()
}

function ConvertTo-ToolFaultSanitizedExport {
    param([Parameter(Mandatory)][psobject]$Entry)

    $copy = ($Entry | ConvertTo-Json -Depth 15 | ConvertFrom-Json)
    if ($copy.PSObject.Properties['CatalogLayer']) {
        $copy.PSObject.Properties.Remove('CatalogLayer')
    }

    foreach ($r in @($copy.recipes)) {
        if ($r.PSObject.Properties['CatalogLayer']) {
            $r.PSObject.Properties.Remove('CatalogLayer')
        }
        if ($null -ne $r.path -and $null -ne $r.path.hints) {
            $r.path.hints = @($r.path.hints | ForEach-Object { ConvertTo-ToolFaultPortablePath -Path $_ -ScrubUserName })
        }
    }

    foreach ($o in @($copy.observations)) {
        if ($o.location) {
            $o.location = ConvertTo-ToolFaultPortablePath -Path $o.location -ScrubUserName
        }
        if ($null -ne $o.pathAdded) {
            $o.pathAdded = @($o.pathAdded | ForEach-Object { ConvertTo-ToolFaultPortablePath -Path $_ -ScrubUserName })
        }
    }

    return $copy
}
