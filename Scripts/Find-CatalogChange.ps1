#Requires -Version 7.4
<#
.SYNOPSIS
    Finds what changed in the packages of the catalog, and can put the safe changes in the catalog.
.DESCRIPTION
    For every tool this compares two versions of its package: the one that the catalog was checked against
    (provenance.manifestVersion) and the newest one. Only what changed between those two counts, so values that were
    set by hand are left alone. It reads winget's own index and manifests, the npm registry, PyPI and NuGet. It never
    installs or runs a package.

    There are two kinds of result:
    - Changes that follow directly from the package: architectures, installer types, scopes, the oldest Windows version,
      elevation and the runtime that it needs. With -Apply these go into the catalog files.
    - Findings that need a person: a package that is gone or deprecated, commands that came or went, and downloads that
      come from another place.

    .github/workflows/catalog-changes.yml runs this every week and opens a pull request.
.PARAMETER Id
    Check only these tools.
.PARAMETER Apply
    Write the changes to both catalog files and to CATALOG.md.
.PARAMETER OutputFolder
    Write changes.md, findings.md and result.json here.
.PARAMETER FactsPath
    A JSON file with the facts of the packages. If it exists it is used and nothing is downloaded; otherwise the
    downloaded facts are saved there.
.PARAMETER CatalogPath
    The catalog to check. -Apply copies the result to Data/ as well, but only for the catalog of this repository.
.EXAMPLE
    ./Scripts/Find-CatalogChange.ps1

    Shows what changed, and changes nothing.
.EXAMPLE
    ./Scripts/Find-CatalogChange.ps1 -Id jq, prettier -Apply

    Checks two tools and updates their entries.
#>
[CmdletBinding()]
param(
    [string[]]$Id,
    [switch]$Apply,
    [string]$OutputFolder,
    [string]$FactsPath,
    [string]$CatalogPath
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'ToolInstall/Private/Errors.ps1')
$shipped = Join-Path $repo 'ToolInstall/Catalog/windows.json'
if (-not $CatalogPath) { $CatalogPath = $shipped }

function Get-WingetVersion {
    # The newest version of each package, from the index that winget itself downloads. Keys are package ids.
    param([string[]]$Package)
    $url = 'https://cdn.winget.microsoft.com/cache/source2.msix'
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) "winget-index-$PID"
    $null = New-Item -ItemType Directory -Path $tmp -Force
    try {
        $zip = Join-Path $tmp 'source.zip'
        Invoke-WebRequest -Uri $url -OutFile $zip -TimeoutSec 60 -MaximumRetryCount 3 -RetryIntervalSec 5
        $archive = [System.IO.Compression.ZipFile]::OpenRead($zip)
        try { [System.IO.Compression.ZipFileExtensions]::ExtractToFile($archive.GetEntry('Public/index.db'), (Join-Path $tmp 'index.db')) }
        finally { $archive.Dispose() }
        $js = 'const {DatabaseSync}=require("node:sqlite");const d=new DatabaseSync(process.argv[1],{readOnly:true});console.log(JSON.stringify(d.prepare("select id,latest_version from packages").all()))'
        $text = & node --no-warnings -e $js (Join-Path $tmp 'index.db')
        if ($LASTEXITCODE -ne 0) { throw (New-TIError -Goal 'Reading the index of winget' -Problem "node ended with exit code $LASTEXITCODE. This needs Node.js 22.13 or later, and this is $(node --version)." -NextSteps 'Update Node.js: Update-Tool node', 'Read the output of node above') }
        $all = @{}
        foreach ($p in ($text | ConvertFrom-Json)) { $all[$p.id] = $p.latest_version }
        if ($all.Count -lt 1000) { throw (New-TIError -Goal 'Reading the index of winget' -Problem "The index has only $($all.Count) packages, so it is not complete." -NextSteps "Open $url in a browser and check that it is about 4 MB or more", 'Check whether Microsoft changed the format: https://github.com/microsoft/winget-cli') }
        return $all
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
}

# Runs for many packages at the same time, so everything it needs is inside it.
$readFacts = {
    param($Want)
    $get = {
        param($Url)
        for ($n = 1; ; $n++) {
            try {
                $r = Invoke-WebRequest -Uri $Url -TimeoutSec 30 -SkipHttpErrorCheck
                if ($r.StatusCode -eq 200) { return $(if ($r.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($r.Content) } else { $r.Content }) }
                if ($r.StatusCode -eq 404) { return $null }
                $why = "HTTP $($r.StatusCode)"
            } catch { $why = $_.Exception.Message }
            if ($n -ge 4) { return [pscustomobject]@{ Failed = "$why from $Url, $n times" } }
            Start-Sleep -Seconds (3 * $n)
        }
    }
    $f = [ordered]@{ found = $true; version = $Want.Version; arch = @(); installerTypes = @(); scopes = @(); minOS = $null; elevation = @(); runtime = $null; commands = @(); from = @(); deprecated = $null; error = $null }
    $uniq = { param($x) , @($x | Where-Object { $_ } | Sort-Object -Unique) }

    switch ($Want.Mechanism) {
        'winget' {
            $path = "$($Want.Package.Substring(0, 1).ToLowerInvariant())/$($Want.Package.Replace('.', '/'))/$($Want.Version)/$($Want.Package).installer.yaml"
            $text = & $get "https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/$([uri]::EscapeUriString($path))"
            if ($text -isnot [string]) { break }
            # The part of YAML that manifests use: top-level keys, and a list of installers whose keys override them.
            $top = @{}; $blocks = @(); $now = $top; $section = ''
            foreach ($line in ($text -split "`r?`n")) {
                if ($line -match '^([A-Za-z]+):\s*(.*)$') { $section = $Matches[1]; $now = $top; if ($Matches[2]) { $top[$section] = $Matches[2].Trim("'`" ") } }
                elseif ($section -eq 'Installers') {
                    if ($line -match '^- ') { $now = @{ inner = '' }; $blocks += $now; $line = '  ' + $line.Substring(2) }
                    if ($line -match '^  ([A-Za-z]+):\s*(.*)$') { $now.inner = $Matches[1]; if ($Matches[2]) { $now[$Matches[1]] = $Matches[2].Trim("'`" ") } }
                    elseif ($now.inner -eq 'Commands' -and $line -match '^  - (.+)$') { $now['Commands'] = @($now['Commands']) + $Matches[1].Trim("'`" ") }
                    elseif ($line -match 'PortableCommandAlias:\s*(.+)$') { $now['Alias'] = @($now['Alias']) + $Matches[1].Trim("'`" ") }
                }
                elseif ($section -eq 'Commands' -and $line -match '^- (.+)$') { $top['CommandList'] = @($top['CommandList']) + $Matches[1].Trim("'`" ") }
                elseif ($line -match 'PortableCommandAlias:\s*(.+)$') { $top['Alias'] = @($top['Alias']) + $Matches[1].Trim("'`" ") }
            }
            $value = { param($b, $k) if ($b[$k]) { $b[$k] } else { $top[$k] } }
            $f.arch = & $uniq @($blocks | ForEach-Object { $_['Architecture'] })
            $f.installerTypes = & $uniq @($blocks | ForEach-Object { $t = & $value $_ 'InstallerType'; $in = & $value $_ 'NestedInstallerType'; if ($t -eq 'zip' -and $in) { "zip/$in" } else { $t } })
            $f.scopes = & $uniq @($blocks | ForEach-Object { switch (& $value $_ 'Scope') { 'user' { 'CurrentUser' } 'machine' { 'AllUsers' } } })
            $min = & $uniq @($blocks | ForEach-Object { & $value $_ 'MinimumOSVersion' })
            $f.minOS = $min | Sort-Object { [version]$_ } | Select-Object -First 1
            $f.elevation = & $uniq @($blocks | ForEach-Object { & $value $_ 'ElevationRequirement' })
            $f.commands = & $uniq @($top['CommandList'] + $top['Alias'] + @($blocks | ForEach-Object { $_['Commands']; $_['Alias'] }))
            $f.from = & $uniq @($blocks | ForEach-Object {
                    $u = [uri]$_['InstallerUrl']
                    if ($u.Host -eq 'github.com') { "github.com/$((($u.AbsolutePath -split '/')[1..2]) -join '/')".ToLowerInvariant() } else { $u.Host }
                })
        }
        'npm' {
            $text = & $get "https://registry.npmjs.org/$($Want.Package.Replace('/', '%2f'))/$(if ($Want.Version) { $Want.Version } else { 'latest' })"
            if ($text -isnot [string]) { break }
            $p = $text | ConvertFrom-Json -AsHashtable
            $f.version = $p['version']
            $f.runtime = if ($p['engines'] -is [System.Collections.IDictionary] -and $p['engines']['node']) { "node $($p['engines']['node'])" }
            $f.commands = & $uniq @(if ($p['bin'] -is [string]) { ($p['name'] -split '/')[-1] } elseif ($p['bin']) { $p['bin'].Keys })
            if ($p['deprecated']) { $f.deprecated = [string]$p['deprecated'] }
        }
        'uv' {
            $name = $Want.Package -replace '\[.*$'
            $text = & $get "https://pypi.org/pypi/$name/$(if ($Want.Version) { "$($Want.Version)/" })json"
            if ($text -isnot [string]) { break }
            $p = ($text | ConvertFrom-Json -AsHashtable)['info']
            $f.version = $p['version']
            $f.runtime = if ($p['requires_python']) { "python $($p['requires_python'])" }
            if ($p['yanked']) { $f.deprecated = "Withdrawn from PyPI. $($p['yanked_reason'])".Trim() }
            elseif (@($p['classifiers']) -contains 'Development Status :: 7 - Inactive') { $f.deprecated = 'Its maintainers marked it as inactive on PyPI.' }
        }
        'dotnet-tool' {
            $text = & $get "https://api.nuget.org/v3-flatcontainer/$($Want.Package.ToLowerInvariant())/index.json"
            if ($text -isnot [string]) { break }
            $f.version = if ($Want.Version) { $Want.Version } else { @(($text | ConvertFrom-Json).versions | Where-Object { $_ -notmatch '-' })[-1] }
        }
    }
    if ($null -eq $text) { $f.found = $false } elseif ($text -isnot [string]) { $f.found = $false; $f.error = $text.Failed }
    return [pscustomobject]$f
}

function Get-PackageFact {
    # Two sets of facts for each tool: about the version in the catalog, and about the newest one.
    param([object[]]$Tool)
    $winget = if ($Tool.recipes.mechanism -contains 'winget') { Get-WingetVersion } else { @{} }
    $wants = foreach ($t in $Tool) {
        $r = @($t.recipes)[0]
        if ($r.mechanism -eq 'preinstalled') { continue }
        $known = [string]$r.provenance.manifestVersion
        $newest = if ($r.mechanism -eq 'winget') { [string]$winget[$r.package] } else { '' }
        [pscustomobject]@{ Key = "$($t.id)|new"; Mechanism = $r.mechanism; Package = $r.package; Version = $newest }
        if ($known -and $known -ne $newest) { [pscustomobject]@{ Key = "$($t.id)|old"; Mechanism = $r.mechanism; Package = $r.package; Version = $known } }
    }
    $code = $readFacts.ToString()
    $facts = @{}
    foreach ($x in ($wants | ForEach-Object -ThrottleLimit 16 -Parallel {
                $w = $_
                $f = if ($w.Mechanism -eq 'winget' -and -not $w.Version) { [pscustomobject]@{ found = $false; error = $null } } else { & ([scriptblock]::Create($using:code)) $w }
                [pscustomobject]@{ Key = $w.Key; Facts = $f }
            })) { $facts[$x.Key] = $x.Facts }
    return $facts
}

$catalog = Get-Content -LiteralPath $CatalogPath -Raw -Encoding utf8 | ConvertFrom-Json
$tools = @($catalog.tools | Where-Object { -not $Id -or $_.id -in $Id })
if ($FactsPath -and (Test-Path -LiteralPath $FactsPath)) { $facts = Get-Content -LiteralPath $FactsPath -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable }
else {
    $facts = Get-PackageFact -Tool $tools
    if ($FactsPath) { $facts | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $FactsPath -Encoding utf8 }
}

# ---- Compare ----

function Get-Text($Value) { return ((@($Value | Where-Object { $_ }) | Sort-Object) -join ', ') }
function Test-Same($A, $B) { return ((Get-Text $A) -replace '\s+', '') -eq ((Get-Text $B) -replace '\s+', '') }
function Format-Value($Value) {
    # Text from a package goes into a pull request: as code, so that it cannot add links, images or @mentions.
    $t = ((Get-Text $Value) -replace '[\x00-\x1f`]+', ' ' -replace '\|', '/').Trim()
    if ($t.Length -gt 200) { $t = $t.Substring(0, 200) + '...' }
    return $(if ($t) { "``$t``" } else { '*none*' })
}

$labels = [ordered]@{ arch = 'Architectures'; installerTypes = 'Installer types'; scopes = 'Scopes'; minOS = 'Oldest Windows version'; elevation = 'Elevation'; runtime = 'Needs' }
$onlyWinget = 'arch', 'installerTypes', 'scopes', 'minOS', 'elevation'
$changes = [System.Collections.Generic.List[object]]::new()
$findings = [System.Collections.Generic.List[object]]::new()
$newBase = [System.Collections.Generic.List[object]]::new()   # the old version is no longer published, and nothing differs
$notRead = 0

foreach ($t in $tools) {
    $r = @($t.recipes)[0]
    $new = $facts["$($t.id)|new"]
    if (-not $new) { continue }
    $find = { param($What) $findings.Add([pscustomobject]@{ Id = $t.id; Package = "$($r.mechanism) $($r.package)"; What = $What }) }
    if ($new.error) { $notRead++; & $find "Could not be checked: $(Format-Value $new.error)"; continue }
    if (-not $new.found) { & $find "The package is gone from $($r.mechanism), so installing it fails. Look for a new name, or remove the tool."; continue }
    if ($new.deprecated) { & $find "Deprecated: $(Format-Value $new.deprecated)" }

    $old = $facts["$($t.id)|old"]
    $lost = $false
    if (-not $old) { $old = $new }
    elseif ($old.error) { $notRead++; & $find "Version $(Format-Value $old.version) could not be read: $(Format-Value $old.error)"; continue }
    elseif (-not $old.found) { $lost = $true }

    $before = $findings.Count
    foreach ($k in $labels.Keys) {
        if ($k -in $onlyWinget -and $r.mechanism -ne 'winget') { continue }
        $ours = if ($r.PSObject.Properties[$k]) { $r.$k }
        if ($lost) {
            if (-not $r.provenance.PSObject.Properties["${k}Source"] -and -not (Test-Same $ours $new.$k)) { & $find "$($labels[$k]): the catalog says $(Format-Value $ours), and version $(Format-Value $new.version) says $(Format-Value $new.$k). The version that the catalog was checked against is no longer published, so it is not clear whether this was set by hand." }
            continue
        }
        if ((Test-Same $old.$k $new.$k) -or (Test-Same $ours $new.$k)) { continue }
        if (Test-Same $ours $old.$k) { $changes.Add([pscustomobject]@{ Id = $t.id; Package = "$($r.mechanism) $($r.package)"; Field = $k; Old = $ours; New = $new.$k; Version = $new.version }) }
        else { & $find "$($labels[$k]) changed from $(Format-Value $old.$k) to $(Format-Value $new.$k), but the catalog has $(Format-Value $ours), which was set by hand." }
    }
    if (-not $lost) {
        $gone = @($old.commands | Where-Object { $_ -and $_ -notin $new.commands -and $_ -in $t.commands })
        $came = @($new.commands | Where-Object { $_ -and $_ -notin $old.commands -and $_ -notin $t.commands })
        if ($gone.Count -gt 0 -and @($new.commands).Count -gt 0) { & $find "Commands that the package no longer has: $(Format-Value $gone)" }
        if ($came.Count -gt 0) { & $find "New commands: $(Format-Value $came)" }
        if (-not (Test-Same $old.from $new.from)) { & $find "Downloads now come from $(Format-Value $new.from) instead of $(Format-Value $old.from). Check that this is the same publisher." }
    } elseif ($findings.Count -eq $before) { $newBase.Add([pscustomobject]@{ Id = $t.id; Version = $new.version }) }
}
if ($notRead -gt [Math]::Max(5, $tools.Count / 10)) {
    throw (New-TIError -Goal 'Checking the packages of the catalog' -Problem "$notRead of $($tools.Count) tools could not be checked. The first: $($findings[0].Id): $($findings[0].What)" -NextSteps 'Check that the package sources answer: https://www.githubstatus.com and https://status.npmjs.org', 'Run it for one tool to see more: ./Scripts/Find-CatalogChange.ps1 -Id jq')
}

# ---- Report ----

$changeMd = [System.Collections.Generic.List[string]]::new()
$changedIds = @($changes.Id | Select-Object -Unique)
if ($changes.Count -gt 0) {
    $changeMd.AddRange([string[]]@("The weekly check found changes in the packages of $($changedIds.Count) tools. Each row is a difference between the version that the catalog was checked against and the newest one.", '', '| Tool | Package | Newest version | What | Catalog now | Proposed |', '|---|---|---|---|---|---|'))
    foreach ($c in $changes) { $changeMd.Add("| $($c.Id) | $(Format-Value $c.Package) | $(Format-Value $c.Version) | $($labels[$c.Field]) | $(Format-Value $c.Old) | $(Format-Value $c.New) |") }
    $changeMd.AddRange([string[]]@('', '**Merging this makes the new catalog available to everyone who has ToolInstall 0.3.7 or later.** To refuse it, close the pull request: the same changes are not proposed again.'))
}
$findMd = [System.Collections.Generic.List[string]]::new()
if ($findings.Count -gt 0) {
    $findMd.AddRange([string[]]@("The weekly check found something that a person has to decide ($($findings.Count) in total). This list is replaced every week, and the issue closes by itself when nothing is left.", '', '| Tool | Package | What |', '|---|---|---|'))
    foreach ($f in $findings) { $findMd.Add("| $($f.Id) | $(Format-Value $f.Package) | $($f.What) |") }
    $findMd.AddRange([string[]]@('', 'After checking a tool by hand, correct its entry in both catalog files and set `provenance.manifestVersion` to the version that you checked. Then it is not reported again.'))
}
Write-Host "Checked $($tools.Count) tools: $($changes.Count) changes in $($changedIds.Count) tools, and $($findings.Count) for a person to decide."
$changeMd + '' + $findMd | Write-Host

# ---- Apply ----

$version = [string]$catalog.version
if ($Apply -and $changes.Count -gt 0) {
    $today = [DateTime]::UtcNow
    $byId = @{}; foreach ($t in $catalog.tools) { $byId[$t.id] = @($t.recipes)[0] }
    foreach ($c in $changes) {
        # Values that stay keep their order and their place in the file, so that the pull request shows only what changed.
        $value = if ($c.Field -in 'minOS', 'runtime') { $c.New } else { , @(@($c.Old | Where-Object { $_ -in $c.New }) + @($c.New | Where-Object { $_ -notin $c.Old })) }
        if ($byId[$c.Id].PSObject.Properties[$c.Field]) { $byId[$c.Id].($c.Field) = $value }
        else { $byId[$c.Id] | Add-Member -NotePropertyName $c.Field -NotePropertyValue $value }
    }
    foreach ($x in @($changes | Select-Object Id, Version -Unique) + $newBase) {
        # Not for a tool that also has a finding: moving its version on would hide the finding next week.
        if ($x.Id -in $findings.Id) { continue }
        $byId[$x.Id].provenance.manifestVersion = $x.Version
        $byId[$x.Id].provenance.checked = $today.ToString('yyyy-MM-dd')
    }
    # Later than the current version, also when that one was made today or its date is ahead.
    $next = [version]"$($today.ToString('yyyy.M.d')).1"
    $now = [version]$version
    if ($next -le $now) { $next = [version]::new($now.Major, $now.Minor, $now.Build, $now.Revision + 1) }
    $version = '{0:0000}.{1:00}.{2:00}.{3}' -f $next.Major, $next.Minor, $next.Build, $next.Revision
    $catalog.version = $version
    $catalog.generated = $today.ToString('yyyy-MM-dd')
    if ($catalog.PSObject.Properties['summary']) { $catalog.summary.nativeArm64 = @($catalog.tools | Where-Object { $_.recipes.arch -contains 'arm64' }).Count }
    $text = (($catalog | ConvertTo-Json -Depth 20) -replace "`r?`n", "`r`n") + "`r`n"
    [System.IO.File]::WriteAllText($CatalogPath, $text)
    if ((Resolve-Path -LiteralPath $CatalogPath).Path -eq (Resolve-Path -LiteralPath $shipped).Path) {
        [System.IO.File]::WriteAllText((Join-Path $repo 'Data/toolinstall-catalog-windows.json'), $text)
        & (Join-Path $PSScriptRoot 'Build-CatalogDoc.ps1')
    }
    Write-Host "Wrote version $version of the catalog."
}

if ($OutputFolder) {
    $null = New-Item -ItemType Directory -Path $OutputFolder -Force
    $key = ($changes | ForEach-Object { "$($_.Id)|$($_.Field)|$(Get-Text $_.New)" } | Sort-Object) -join "`n"
    $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($key))).Substring(0, 16)
    Set-Content -LiteralPath (Join-Path $OutputFolder 'changes.md') -Value ($changeMd -join "`n") -Encoding utf8
    Set-Content -LiteralPath (Join-Path $OutputFolder 'findings.md') -Value ($findMd -join "`n") -Encoding utf8
    [ordered]@{ changes = $changes.Count; findings = $findings.Count; version = $version; key = $hash; ids = $changedIds } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $OutputFolder 'result.json') -Encoding utf8
}
