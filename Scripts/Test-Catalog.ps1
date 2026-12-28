#Requires -Version 7.4
<#
.SYNOPSIS
    Installs, checks and uninstalls catalog tools for real. For GitHub Actions or a throwaway virtual machine.
.DESCRIPTION
    Each tool runs in its own process with a time limit, so one stuck installer cannot stop the rest. Tools that are
    already on the machine are skipped, because Test-TIRecipe would uninstall them.
    With -Report, combines the result files of several runs, and exits 1 if any tool failed.
#>
[CmdletBinding(DefaultParameterSetName = 'Test')]
param(
    [Parameter(ParameterSetName = 'Test')][string[]]$Id,
    [Parameter(ParameterSetName = 'Test')][int]$Shard = 0,
    [Parameter(ParameterSetName = 'Test')][int]$Of = 1,
    [Parameter(ParameterSetName = 'Test')][string]$ResultPath = 'catalog-results.json',
    [Parameter(ParameterSetName = 'Test')][int]$TimeoutMinutes = 10,
    [Parameter(ParameterSetName = 'Test')][switch]$Force,
    [Parameter(ParameterSetName = 'One', Mandatory)][string]$One,
    [Parameter(ParameterSetName = 'One', Mandatory)][string]$OneResult,
    [Parameter(ParameterSetName = 'Report', Mandatory)][string]$Report
)
$ErrorActionPreference = 'Stop'

function Format-Cell([string]$Text) {
    $t = ($Text -replace '\x1b\[[0-9;]*[A-Za-z]', '' -replace '[\x00-\x1f]+', ' ' -replace '\|', '\|' -replace '<', '&lt;').Trim()
    if ($t.Length -gt 300) { $t.Substring(0, 300) + '...' } else { $t }
}
function Write-Annotation([string]$Level, [string]$Title, [string]$Text) {
    if ($env:GITHUB_ACTIONS) { Write-Host "::$Level title=$Title::$($Text -replace '%', '%25' -replace "`r", '' -replace "`n", '%0A')" }
}

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'ToolInstall/Private/Errors.ps1')

if ($PSCmdlet.ParameterSetName -eq 'Report') {
    $files = @(Get-ChildItem -Path $Report -Filter '*.json' -File)
    if ($files.Count -eq 0) { throw (New-TIError -Goal 'Making the report of the catalog installs' -Problem "There are no .json files in '$Report'." -NextSteps 'Look at the install jobs of this run: they write one file each', 'Check the download step in .github/workflows/catalog.yml') }
    $rows = @($files | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json } | Sort-Object Id, Arch)
    $rows | Export-Csv -Path (Join-Path $Report 'catalog-results.csv')
    $bad = @($rows | Where-Object Result -eq 'Failed')
    $md = [System.Collections.Generic.List[string]]::new()
    $md.Add('## Catalog installs'); $md.Add(''); $md.Add('| PC | Passed | Failed | Skipped |'); $md.Add('|---|---|---|---|')
    foreach ($g in ($rows | Group-Object Arch)) {
        $n = @{}; $g.Group | Group-Object Result | ForEach-Object { $n[$_.Name] = $_.Count }
        $md.Add("| $($g.Name) | $([int]$n['Passed']) | $([int]$n['Failed']) | $([int]$n['Skipped']) |")
        Write-Annotation notice "$($g.Name) catalog installs" "$([int]$n['Passed']) passed, $([int]$n['Failed']) failed, $([int]$n['Skipped']) skipped"
    }
    foreach ($kind in 'Failed', 'Skipped') {
        $some = @($rows | Where-Object Result -eq $kind)
        if ($some.Count -eq 0) { continue }
        $md.Add(''); $md.Add("### $kind"); $md.Add(''); $md.Add('| Tool | PC | Package | Why |'); $md.Add('|---|---|---|---|')
        foreach ($r in $some) { $md.Add("| $($r.Id) | $($r.Arch) | $($r.Package) | $(Format-Cell $r.Detail) |") }
    }
    $md | Write-Host
    if ($env:GITHUB_STEP_SUMMARY) { $md | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8 }
    if ($bad.Count -gt 0) { Write-Host "$($bad.Count) failed."; exit 1 }
    exit 0
}

Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'ToolInstall/ToolInstall.psd1')
$module = Get-Module ToolInstall

if ($PSCmdlet.ParameterSetName -eq 'One') {
    # Child process: test one tool and write what happened.
    $out = [ordered]@{ Result = 'Failed'; Version = ''; BinArch = ''; Uninstalled = $null; Detail = '' }
    try {
        $r = Test-TIRecipe -Id $One -Confirm:$false
        $out.Result = if ($r.Passed) { 'Passed' } else { 'Failed' }
        $out.Version = [string]$r.ToolVersion; $out.BinArch = [string]$r.BinArch; $out.Uninstalled = $r.UninstallSucceeded
        $out.Detail = (@($r.Errors) -join '; ')
    } catch { $out.Detail = $_.Exception.Message }
    $out | ConvertTo-Json | Set-Content -LiteralPath $OneResult -Encoding utf8
    exit 0
}

if (-not $env:GITHUB_ACTIONS -and -not $Force) {
    throw (New-TIError -Goal 'Testing the catalog' -Problem 'This installs and uninstalls real programs, and this is not a GitHub Actions runner.' -NextSteps 'Run the "Catalog installs" workflow on GitHub', 'Or, on a machine that you can throw away, add -Force')
}

# Not worth, or not safe, installing on a shared runner.
$never = @{
    'wsl' = 'Changes Windows features'; 'docker-desktop' = 'Needs a restart'; 'vs-buildtools' = 'Many gigabytes'; 'cuda' = 'Many gigabytes'
    'virtualbox' = 'Installs network drivers'; 'wireguard' = 'Installs network drivers'; 'tailscale' = 'Installs network drivers'
    'nvm' = 'Takes over the Node.js that the npm tools need'
}

$arch = & $module { (Get-TIPlatformInfo).NativeArch }
$all = @(Get-TIRecipe | Sort-Object id -Unique)
$Id = @($Id | Where-Object { $_ })
if ($Id.Count -gt 0) {
    $unknown = @($Id | Where-Object { $_ -notin $all.id })
    if ($unknown.Count -gt 0) { throw (New-TIError -Goal "Testing $($Id -join ', ')" -Problem "Not in the catalog: $($unknown -join ', ')." -NextSteps 'See the ids that exist: Get-TIRecipe | Select-Object id, name') }
    $all = @($all | Where-Object { $_.id -in $Id })
}
$mine = @(for ($i = 0; $i -lt $all.Count; $i++) { if ($i % $Of -eq $Shard) { $all[$i] } })
Write-Host "${arch}: $($mine.Count) of $($all.Count) tools (part $Shard of $Of)."

Write-Host 'Adding winget, Node.js, uv and the .NET SDK if they are missing.'
foreach ($p in 'winget', 'node', 'uv', 'dotnet') {
    try { Install-Tool $p -Confirm:$false | Out-Host }
    catch {
        $why = "$($_.Exception.Message)`n$(Get-TIFailure | Select-Object -First 1 | ConvertTo-Json -Depth 6)"
        Write-Host $why; Write-Annotation error "Could not install $p" $why.Substring(0, [Math]::Min(3500, $why.Length)); throw
    }
}
foreach ($c in 'winget', 'npm', 'uv', 'dotnet') {
    if (-not (Get-Command $c -CommandType Application -ErrorAction Ignore)) { Write-Annotation error "Missing $c" "$c could not be installed on this runner."; throw (New-TIError -Goal 'Preparing this machine to test the catalog' -Problem "$c is still missing after installing it." -NextSteps 'Read the output of Install-Tool above', "Check whether a new PATH is needed: Get-Command $c") }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) "catalog-$PID"; $null = New-Item -ItemType Directory -Path $tmp -Force
$results = [System.Collections.Generic.List[object]]::new()
foreach ($t in $mine) {
    $row = [ordered]@{ Id = $t.id; Arch = $arch; Package = [string]@($t.recipes)[0].package; Result = 'Skipped'; Version = ''; BinArch = ''; Uninstalled = $null; Seconds = 0; Detail = '' }
    $here = & $module { param($x) Test-TIToolInstalled -Tool $x } $t
    if ($never.ContainsKey($t.id)) { $row.Detail = $never[$t.id] }
    elseif ($here.Installed) { $row.Detail = "Already on the runner: $($here.Path)" }
    else {
        $file = Join-Path $tmp "$($t.id).json"; $sw = [Diagnostics.Stopwatch]::StartNew()
        $p = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -NoNewWindow -ArgumentList @('-NoProfile', '-NonInteractive', '-File', "`"$PSCommandPath`"", '-One', $t.id, '-OneResult', "`"$file`"")
        $done = $p.WaitForExit($TimeoutMinutes * 60000)
        if (-not $done) { $p.Kill($true) }
        $row.Seconds = [int]$sw.Elapsed.TotalSeconds; $row.Result = 'Failed'
        if (-not $done) { $row.Detail = "Stopped after $TimeoutMinutes minutes." }
        elseif (-not (Test-Path -LiteralPath $file)) { $row.Detail = "The test process exited with $($p.ExitCode) and no result." }
        else {
            $got = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
            foreach ($k in 'Result', 'Version', 'BinArch', 'Uninstalled', 'Detail') { $row[$k] = $got.$k }
        }
    }
    $results.Add([pscustomobject]$row)
    Write-Host ("{0,-8} {1,-28} {2,4}s  {3}" -f $row.Result, $row.Id, $row.Seconds, (Format-Cell $(if ($row.Detail) { $row.Detail } else { $row.Version })))
    if ($row.Result -eq 'Failed') { Write-Annotation error "$($t.id) on $arch" (Format-Cell $row.Detail) }
    # Saved after every tool, so a job that is stopped early still reports what it did.
    $dir = Split-Path -Parent $ResultPath; if ($dir) { $null = New-Item -ItemType Directory -Path $dir -Force }
    ConvertTo-Json -InputObject $results.ToArray() -Depth 4 | Set-Content -LiteralPath $ResultPath -Encoding utf8
}
exit 0
