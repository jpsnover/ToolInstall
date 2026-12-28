# Two-layer catalog (Shipped + Learned), in-memory command index, observations, and sanitization.

function ConvertTo-TIPortablePath {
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

function Expand-TIPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }

    $expanded = $Path
    # {arch}: some packages ship one folder per architecture side by side (x64, arm64).
    if ($expanded.Contains('{arch}')) { $expanded = $expanded.Replace('{arch}', (Get-TIPlatformInfo).NativeArch) }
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

function Test-TISafeCatalogPath {
    param([Parameter(Mandatory)][string]$Path)

    # Reject UNC / network shares
    if ($Path.StartsWith('\\') -or $Path.StartsWith('//')) {
        Write-TIFallback "'$Path' is on a network share, where others may change it" 'nothing from that file' -ShowOnce
        return $false
    }

    if (-not (Test-Path -LiteralPath $Path)) {
        return $true
    }

    if ($IsWindows) {
        try {
            # Through .NET: Get-Acl is missing when Windows PowerShell is started with the module path of PowerShell 7.
            $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
            $acl = if ($PSVersionTable.PSVersion.Major -lt 6) { $item.GetAccessControl() } else { [System.IO.FileSystemAclExtensions]::GetAccessControl($item) }
            foreach ($ace in $acl.GetAccessRules($true, $true, [System.Security.Principal.NTAccount])) {
                if ($ace.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow) {
                    $id = $ace.IdentityReference.Value
                    if ($id -match '^(Everyone|BUILTIN\\Users|NT AUTHORITY\\Authenticated Users)$') {
                        $writeMask = [System.Security.AccessControl.FileSystemRights]::Write -bor
                                     [System.Security.AccessControl.FileSystemRights]::Modify -bor
                                     [System.Security.AccessControl.FileSystemRights]::FullControl
                        if (($ace.FileSystemRights -band $writeMask) -ne 0) {
                            Write-TIFallback "Other accounts ($id) can change '$Path'" 'nothing from that file' -ShowOnce
                            return $false
                        }
                    }
                }
            }
        } catch {
            Write-TIFallback "ACL inspection skipped for '$Path'" 'the file, without that check' $_
        }
    } else {
        try {
            $mode = (& stat -c '%a' $Path 2>$null)
            if ($mode -and $mode.Length -ge 3) {
                $otherBits = [int]($mode[$mode.Length - 1].ToString())
                if (($otherBits -band 2) -ne 0) {
                    Write-TIFallback "Every account can change '$Path' (mode $mode)" 'nothing from that file' -ShowOnce
                    return $false
                }
            }
        } catch { Write-TIFallback "Could not read the permissions of '$Path'" 'the file, without that check' $_ }
    }

    return $true
}

function Test-TINewerCatalog {
    # Whether catalog A is newer than B: by version (yyyy.M.d or yyyy.M.d.n), or by date for files without one.
    param([Parameter(Mandatory)]$A, [Parameter(Mandatory)]$B)
    $va = $A.version -as [version]; $vb = $B.version -as [version]
    if ($va -and $vb) { return $va -gt $vb }
    return ([string]$A.generated -gt [string]$B.generated)
}

# The catalog format that this module reads. Raise it, here and in the catalog files, whenever a module that is
# already installed could not use the new catalog correctly. Those modules then refuse it and ask for a module update.
$script:CatalogSchema = 1

function Get-TICatalogUri {
    param([Parameter(Mandatory)][string]$OS)
    return "https://raw.githubusercontent.com/jpsnover/ToolInstall/main/ToolInstall/Catalog/$($OS.ToLowerInvariant()).json"
}

function Get-TICatalogProblem {
    # Why this module cannot use a catalog, or $null when it can. NewerFormat: only a module update helps.
    param([AllowNull()][psobject]$Data, [Parameter(Mandatory)][string]$OS)
    $problem = {
        param($m, [bool]$newer = $false)
        $steps = if ($newer) { "Run $how to update the module"; 'Open a new PowerShell window' }
                 else { "Compare it with the catalog of the project: $(Get-TICatalogUri -OS $OS)"; 'Get that one: Update-TICatalog' }
        [pscustomobject]@{ Message = $m; NewerFormat = $newer; NextSteps = [string[]]$steps }
    }
    $schema = if ($null -ne $Data) { $Data.schema -as [int] } else { $null }
    if (-not $schema) { return (& $problem 'The file is not a ToolInstall catalog: it has no format number (schema).') }
    if ($schema -gt $script:CatalogSchema) {
        $how = if ($PSVersionTable.PSVersion -ge [version]'7.4') { 'Update-PSResource ToolInstall' } else { 'Update-Module ToolInstall' }
        return (& $problem "The catalog uses format $schema, and this version of ToolInstall reads format $($script:CatalogSchema). Update the module to get it: run $how, then open a new window." $true)
    }
    if ($schema -lt $script:CatalogSchema) {
        return (& $problem "The catalog uses the old format $schema, and this version of ToolInstall reads format $($script:CatalogSchema).")
    }
    if ($Data.os -and -not ([string]$Data.os).Equals($OS, [System.StringComparison]::OrdinalIgnoreCase)) {
        return (& $problem "The catalog is for '$($Data.os)', not '$OS'.")
    }
    $tools = @($Data.tools | Where-Object { $null -ne $_ })
    if ($tools.Count -eq 0) { return (& $problem 'The catalog has no tools.') }
    foreach ($t in $tools) {
        $ok = $t.id -is [string] -and $t.id -and $t.name -and @($t.commands | Where-Object { $_ -is [string] -and $_ }).Count -gt 0 -and
            @($t.recipes).Count -gt 0 -and @($t.recipes | Where-Object { -not $_.mechanism }).Count -eq 0
        if (-not $ok) { return (& $problem "The catalog is damaged: the entry '$($t.id)' is incomplete.") }
    }
    return $null
}

function Get-TICatalogFile {
    # Downloads a catalog and reads it. Throws when the download fails or the file is not JSON.
    param([Parameter(Mandatory)][string]$Uri, [Parameter(Mandatory)][string]$OutFile, [int]$TimeoutSec = 60, [int]$Tries = 3)
    if ($script:CatalogDownloadOverride) { & $script:CatalogDownloadOverride $Uri $OutFile }
    else { Save-TIWebFile -Uri $Uri -OutFile $OutFile -TimeoutSec $TimeoutSec -Tries $Tries }
    return (Get-Content -LiteralPath $OutFile -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)
}

function Get-TIPendingCatalogPath {
    param([Parameter(Mandatory)][string]$OS)
    return (Join-Path (Get-TIDataDir) "catalog-pending-$OS.json")
}

function Set-TICatalogCheckTime {
    # When the project's catalog may be looked at again.
    param([Parameter(Mandatory)][string]$OS, [Parameter(Mandatory)][double]$Hours)
    try { Write-TIJsonFile -Path (Join-Path (Get-TIDataDir) "catalog-check-$OS.json") -Data @{ next = [DateTime]::UtcNow.AddHours($Hours).ToString('o') } }
    catch { Write-TIFallback 'Could not save the catalog check time' 'checking again for the next unknown command' $_ }
}

function Test-TICatalogCheckDue {
    param([Parameter(Mandatory)][string]$OS)
    $path = Join-Path (Get-TIDataDir) "catalog-check-$OS.json"
    if (-not (Test-Path -LiteralPath $path)) { return $true }
    try {
        $m = [regex]::Match([System.IO.File]::ReadAllText($path), '"next"\s*:\s*"([^"]+)"')
        $next = [DateTimeOffset]::Parse($m.Groups[1].Value, [cultureinfo]::InvariantCulture).UtcDateTime
        # A time further away than any we write means that the clock was changed.
        return ([DateTime]::UtcNow -ge $next -or $next -gt [DateTime]::UtcNow.AddHours(25))
    } catch { Write-TIFallback "'$path' does not hold a valid time" 'a check for a new catalog now' $_; return $true }
}

function Install-TICatalogFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$OS)
    $dest = Join-Path (Get-TIDataDir) "catalog-$OS.json"
    Move-Item -LiteralPath $Path -Destination $dest -Force -ErrorAction Stop
    $pending = Get-TIPendingCatalogPath -OS $OS
    Remove-TITempItem $pending
    Initialize-TICatalogIndex -OS $OS -Force
    return $dest
}

function Find-TICatalogUpdate {
    # Looks for a newer catalog that knows these commands or ids. The project's catalog is downloaded at most once a
    # day (after a failure, once an hour) and kept, so that other commands can be looked up in it without the network.
    # Nothing about the command is sent. Returns $null, or Message (something to tell the user) and Found.
    param([Parameter(Mandatory)][string[]]$Names, [switch]$NoDownload, [scriptblock]$BeforeDownload, [psobject]$Config = (Get-TIEffectiveConfig))
    if ($Config.CatalogUpdates -eq 'Off') { return $null }
    $os = (Get-TIPlatformInfo).OS
    $pending = Get-TIPendingCatalogPath -OS $os
    $data = $null; $fresh = $false
    try {
        if (-not $NoDownload -and (Test-TICatalogCheckDue -OS $os)) {
            $dir = Get-TIDataDir
            if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
            Set-TICatalogCheckTime -OS $os -Hours 1
            if ($BeforeDownload) { & $BeforeDownload }
            $data = Get-TICatalogFile -Uri (Get-TICatalogUri -OS $os) -OutFile $pending -TimeoutSec 10 -Tries 1
            Set-TICatalogCheckTime -OS $os -Hours 24
            $fresh = $true
        } elseif ((Test-Path -LiteralPath $pending) -and (Test-TISafeCatalogPath -Path $pending)) {
            $data = Get-Content -LiteralPath $pending -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        } else { return $null }

        $problem = Get-TICatalogProblem -Data $data -OS $os
        if ($problem -or -not (Test-TINewerCatalog -A $data -B $script:ShippedCatalogData)) {
            Remove-TITempItem $pending
            if ($problem) { Write-TIFallback "The newer catalog cannot be used. $($problem.Message.TrimEnd('.'))" 'the catalog that is here' }
            if ($problem -and $problem.NewerFormat) { return [pscustomobject]@{ Version = [string]$data.version; Found = @(); Message = $problem.Message } }
            return $null
        }
        $found = @(foreach ($t in $data.tools) {
            if (@(@($t.id) + @($t.commands) + @($t.standsInFor) | Where-Object { $_ -and $_ -in $Names }).Count -gt 0) { $t }
        })
        $message = if ($found.Count -eq 0 -and $fresh) { "A newer catalog ($($data.version)) is available, but it does not have '$($Names -join "', '")' either. To get it, run Update-TICatalog." } else { $null }
        return [pscustomobject]@{ Version = [string]$data.version; Found = $found; Message = $message }
    } catch {
        Write-TIFallback 'Catalog check failed' 'the catalog that is here' $_
        return $null
    }
}

function Request-TICatalogUpdate {
    # At the prompt, for commands that the catalog lacks: offers a newer catalog that has them.
    # Returns $true when the catalog was updated, so the caller can carry on with the command.
    param([Parameter(Mandatory)][string[]]$Commands, [psobject]$Config = (Get-TIEffectiveConfig))
    if ($Config.CatalogUpdates -eq 'Off' -or -not (Test-TIInteractive)) { return $false }
    Initialize-TICatalogIndex
    $unknown = @($Commands | Where-Object { $_ -and -not $script:CommandIndex.ContainsKey($_) })
    if ($unknown.Count -eq 0) { return $false }
    $adapter = Get-TIConsoleAdapter
    # A likely typo is not worth a download, but a catalog that is already here may have the exact name.
    $typo = @($unknown | Where-Object { $null -ne (Find-TITypoMatch -Name $_) }).Count -gt 0
    $say = { & $adapter.WriteLine "ToolInstall: '$($unknown -join "', '")' is not in the catalog. Checking for a newer catalog..." }.GetNewClosure()
    $update = Find-TICatalogUpdate -Names $unknown -NoDownload:$typo -BeforeDownload $say -Config $Config
    if ($null -eq $update) { return $false }
    if ($update.Message) { & $adapter.WriteLine "ToolInstall: $($update.Message)" }
    # Only commands count here; an id alone would not make the command known.
    $found = @($update.Found | Where-Object { @(@($_.commands) + @($_.standsInFor) | Where-Object { $_ -in $unknown }).Count -gt 0 })
    if ($found.Count -eq 0) { return $false }

    & $adapter.WriteLine "ToolInstall: a newer catalog has it: $(@($found | ForEach-Object { $_.name }) -join ', '). Yours is version $($script:ShippedCatalogData.version); the new one is $($update.Version)."
    & $adapter.FlushInput
    $answer = [string](& $adapter.ReadLine 'Update the catalog and continue?  [Y] Yes  [N] No')
    if ($answer.Trim() -notmatch '^(?i)y(es)?$') { return $false }
    try {
        $os = (Get-TIPlatformInfo).OS
        $null = Install-TICatalogFile -Path (Get-TIPendingCatalogPath -OS $os) -OS $os
        return $true
    } catch {
        Write-TIProblem -Goal "Updating the catalog to version $($update.Version)" -Problem (Get-TIErrorProblem $_) -NextSteps 'Run Update-TICatalog to download it again', "Check that you can write to '$(Get-TIDataDir)'" -ErrorRecord $_
        return $false
    }
}

function Get-TIShippedCatalogPath {
    param([string]$OS)
    if ([string]::IsNullOrWhiteSpace($OS)) {
        $OS = (Get-TIPlatformInfo).OS
    }

    $bundled = Join-Path (Join-Path $script:ModuleRoot 'Catalog') "$OS.json"
    $updated = Join-Path (Get-TIDataDir) "catalog-$OS.json"

    if ((Test-Path -LiteralPath $updated) -and (Test-TISafeCatalogPath -Path $updated)) {
        if (-not (Test-Path -LiteralPath $bundled)) {
            return $updated
        }
        try {
            $bMeta = Get-Content -LiteralPath $bundled -Raw -Encoding utf8 | ConvertFrom-Json
            $uMeta = Get-Content -LiteralPath $updated -Raw -Encoding utf8 | ConvertFrom-Json
            if ($uMeta.schema -eq $script:CatalogSchema -and (Test-TINewerCatalog -A $uMeta -B $bMeta)) {
                return $updated
            }
        } catch {
            Write-TIFallback "Ignoring invalid updated catalog cache '$updated'" 'the catalog that came with the module' $_ -ShowOnce
        }
    }

    return $bundled
}

function Get-TILearnedCatalogPath {
    return Join-Path (Get-TIDataDir) 'learned.json'
}

function Read-TICatalogFile {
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
        Write-TIFallback "Failed reading $Layer catalog '$Path'" 'no tools from that file' $_ -ShowOnce
        return $null
    }
}

function Set-TINoteProperty {
    param($Object, [string]$Name, $Value)
    $existing = $Object.PSObject.Properties[$Name]
    if ($null -ne $existing) { $existing.Value = $Value }
    else { $Object.PSObject.Properties.Add([psnoteproperty]::new($Name, $Value)) }
}

function Initialize-TICatalogIndex {
    param(
        [string]$OS,
        [switch]$Force
    )

    if ([string]::IsNullOrWhiteSpace($OS)) {
        $OS = (Get-TIPlatformInfo).OS
    }

    if (-not $Force -and $script:CatalogLoadedOS -eq $OS -and $null -ne $script:CommandIndex) {
        return
    }

    $shippedPath = Get-TIShippedCatalogPath -OS $OS
    $learnedPath = Get-TILearnedCatalogPath

    $shippedData = Read-TICatalogFile -Path $shippedPath -Layer 'Shipped'
    $learnedData = $null
    if ((Test-Path -LiteralPath $learnedPath) -and (Test-TISafeCatalogPath -Path $learnedPath)) {
        $learnedData = Read-TICatalogFile -Path $learnedPath -Layer 'Learned'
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
            Set-TINoteProperty -Object $clone -Name 'CatalogLayer' -Value 'Shipped'
            foreach ($r in @($clone.recipes)) { Set-TINoteProperty -Object $r -Name 'CatalogLayer' -Value 'Shipped' }
            if ($null -eq $clone.observations) { Set-TINoteProperty -Object $clone -Name 'observations' -Value @() }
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
                    Set-TINoteProperty -Object $mergedById[$prop.Name] -Name 'setup' -Value @($prop.Value)
                }
            }
        } catch {
            Write-TIFallback "Failed reading setup declarations '$setupPath'" 'installs without setup steps' $_ -ShowOnce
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
    if (Get-Command -Name Update-TIHintIndex -ErrorAction Ignore) { Update-TIHintIndex }
}

function Get-TILearnedCatalogObject {
    $path = Get-TILearnedCatalogPath
    $plat = Get-TIPlatformInfo
    if ((Test-Path -LiteralPath $path) -and (Test-TISafeCatalogPath -Path $path)) {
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
            Copy-Item -LiteralPath $path -Destination "$path.unreadable" -Force   # the next save replaces the file
            Write-TIFallback "Could not read what ToolInstall learned on this PC, in '$path'" "an empty list, with a copy of the file kept as '$path.unreadable'" $_ -ShowOnce
        }
    }

    return [pscustomobject]@{
        schema      = 1
        os          = $plat.OS
        generated   = [DateTime]::UtcNow.ToString('yyyy-MM-dd')
        description = 'ToolInstall user learned catalog.'
        preferences = [pscustomobject]@{}
        tools       = @()
    }
}

function Save-TILearnedCatalogObject {
    param([Parameter(Mandatory)][psobject]$CatalogObject)

    $dataDir = Get-TIDataDir
    if (-not (Test-Path -LiteralPath $dataDir)) {
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    }

    $path = Get-TILearnedCatalogPath
    if (-not (Test-TISafeCatalogPath -Path $path)) {
        throw (New-TIError -Goal 'Saving what ToolInstall learned on this PC' -Problem "'$path' is on a network share, or other accounts can change it, so writing there is not safe." -NextSteps @(
            "See who can change it: Get-Acl '$(Split-Path -Parent $path)' | Format-List"
            'Check that TOOLINSTALL_DATA_DIR, if it is set, points to a folder of your own on this PC') -ErrorId UnsafePath -Category SecurityError -TargetObject $path)
    }

    $CatalogObject.generated = [DateTime]::UtcNow.ToString('yyyy-MM-dd')
    $tmp = "$path.tmp.$([Guid]::NewGuid().ToString('N'))"
    $json = $CatalogObject | ConvertTo-Json -Depth 15
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $path -Force

    Initialize-TICatalogIndex -Force
}

function Add-TIObservation {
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

    $plat = Get-TIPlatformInfo
    $learned = Get-TILearnedCatalogObject

    $portableLocation = if ($Location) { ConvertTo-TIPortablePath -Path $Location } else { $null }
    $portablePaths = @(
        foreach ($p in @($PathAdded)) {
            if (-not [string]::IsNullOrWhiteSpace($p)) {
                ConvertTo-TIPortablePath -Path $p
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
    Save-TILearnedCatalogObject -CatalogObject $learned
    return $obsObj
}

function Add-TILearnedDependency {
    param(
        [Parameter(Mandatory)][psobject]$Tool,
        [Parameter(Mandatory)][psobject]$Recipe,
        [Parameter(Mandatory)][string]$DependencyToolId
    )

    $learned = Get-TILearnedCatalogObject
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
    Save-TILearnedCatalogObject -CatalogObject $learned
}

function Set-TILearnedPreference {
    param(
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$ToolId
    )
    $learned = Get-TILearnedCatalogObject
    $key = $Command.ToLowerInvariant()
    $learned.preferences | Add-Member -NotePropertyName $key -NotePropertyValue $ToolId -Force
    Save-TILearnedCatalogObject -CatalogObject $learned
}

function Get-TILearnedPreference {
    param([Parameter(Mandatory)][string]$Command)
    Initialize-TICatalogIndex
    $key = $Command.ToLowerInvariant()
    if ($script:LearnedPreferences.ContainsKey($key)) {
        return $script:LearnedPreferences[$key]
    }
    return $null
}

function Get-TILearnedPathDirectories {
    Initialize-TICatalogIndex
    $dirs = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($t in @($script:LearnedTools)) {
        foreach ($o in @($t.observations)) {
            if ($o.result -ne 'ok') { continue }
            foreach ($p in @($o.pathAdded)) {
                $exp = Expand-TIPath -Path $p
                if (-not [string]::IsNullOrWhiteSpace($exp) -and (Test-Path -LiteralPath $exp -PathType Container)) {
                    if ($seen.Add($exp)) { $dirs.Add($exp) }
                }
            }
            if ($o.location) {
                $expLoc = Expand-TIPath -Path $o.location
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

function ConvertTo-TISanitizedExport {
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
            $r.path.hints = @($r.path.hints | ForEach-Object { ConvertTo-TIPortablePath -Path $_ -ScrubUserName })
        }
    }

    foreach ($o in @($copy.observations)) {
        if ($o.location) {
            $o.location = ConvertTo-TIPortablePath -Path $o.location -ScrubUserName
        }
        if ($null -ne $o.pathAdded) {
            $o.pathAdded = @($o.pathAdded | ForEach-Object { ConvertTo-TIPortablePath -Path $_ -ScrubUserName })
        }
    }

    return $copy
}
