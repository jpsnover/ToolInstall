#Requires -Version 7.4
<#
.SYNOPSIS
    Puts the result of Find-CatalogChange.ps1 on GitHub: changes in a pull request, findings in an issue.
.DESCRIPTION
    For .github/workflows/catalog-changes.yml. It never writes to main. It leaves the pull request alone when a person
    has added commits to it, and does not propose changes again that were refused by closing the pull request. When main
    has moved on, it makes the branch again from main, so that the tests use the newest code.
.PARAMETER ResultFolder
    The folder with changes.md, findings.md, result.json and the changed catalog files.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ResultFolder)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'ToolInstall/Private/Errors.ps1')
Set-Location -LiteralPath $repo

$branch = 'catalog-update'
$issueTitle = 'Catalog check: tools that need a look'
$bot = '41898282+github-actions[bot]@users.noreply.github.com'
# Only these files can change, whatever else the result folder holds.
$files = 'ToolInstall/Catalog/windows.json', 'Data/toolinstall-catalog-windows.json', 'ToolInstall/CATALOG.md'

function Invoke-Tool {
    param([Parameter(Mandatory)][string]$Goal, [Parameter(Mandatory)][string]$Name, [string[]]$Arguments, [string[]]$NextSteps = @('Read the output of this step in the Actions log', 'Run the workflow again: Actions > Catalog changes > Run workflow'))
    $out = & $Name @Arguments 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw (New-TIError -Goal $Goal -Problem "$Name $($Arguments[0..1] -join ' ') ended with exit code $LASTEXITCODE. $($out -join ' ')" -NextSteps $NextSteps) }
    return $out
}
function Get-List([string]$Goal, [string[]]$Arguments) { return @((Invoke-Tool $Goal gh $Arguments) -join "`n" | ConvertFrom-Json) }

$result = Get-Content -LiteralPath (Join-Path $ResultFolder 'result.json') -Raw | ConvertFrom-Json

# ---- Findings: one issue, replaced every week ----
$issue = Get-List 'Looking for the issue with the findings' @('issue', 'list', '--state', 'open', '--author', 'app/github-actions', '--limit', '100', '--json', 'number,title,body') | Where-Object title -eq $issueTitle | Select-Object -First 1
$findFile = Join-Path $ResultFolder 'findings.md'
if ($result.findings -gt 0) {
    if (-not $issue) { Invoke-Tool 'Opening the issue with the findings' gh @('issue', 'create', '--title', $issueTitle, '--body-file', $findFile) | Write-Host }
    elseif (($issue.body -replace '\s+', ' ').Trim() -ne ((Get-Content -LiteralPath $findFile -Raw) -replace '\s+', ' ').Trim()) { Invoke-Tool 'Updating the issue with the findings' gh @('issue', 'edit', "$($issue.number)", '--body-file', $findFile) | Write-Host }
    else { Write-Host "Issue $($issue.number) already says this." }
} elseif ($issue) { Invoke-Tool 'Closing the issue with the findings' gh @('issue', 'close', "$($issue.number)", '--comment', 'The weekly check found nothing left to decide.') | Write-Host }

# ---- Changes: one pull request ----
if ($result.changes -eq 0) { Write-Host 'No changes to propose.'; return }
$mark = "<!-- catalog-changes: $($result.key) -->"
$prs = Get-List 'Looking for earlier pull requests' @('pr', 'list', '--state', 'all', '--head', $branch, '--limit', '100', '--json', 'number,state,body')
$same = $prs | Where-Object { $_.state -in 'OPEN', 'CLOSED' -and "$($_.body)".Contains($mark) } | Select-Object -First 1
$open = $prs | Where-Object state -eq 'OPEN' | Select-Object -First 1
if ($same -and $same.state -eq 'CLOSED') { Write-Host "Pull request $($same.number) proposed exactly these changes and was closed, so they are not proposed again."; return }

$remote = Invoke-Tool 'Looking for the branch of the pull request' git @('ls-remote', '--heads', 'origin', $branch)
if ($remote) {
    $null = Invoke-Tool 'Getting the branch of the pull request' git @('fetch', 'origin', "+refs/heads/${branch}:refs/remotes/origin/$branch")
    $others = @(Invoke-Tool 'Reading who changed the branch' git @('log', "HEAD..origin/$branch", '--format=%ae') | Where-Object { $_ -and $_ -ne $bot })
    if ($open -and $others.Count -gt 0) {
        Write-Host "::warning title=Pull request $($open.number) was left alone::It has commits from a person, and updating it would remove them. Merge or close it, and the next run proposes the newer changes."
        return
    }
    if ($same) {
        # Exit code 1 only means that main has moved on. Then the branch is made again, so that it is tested with today's code.
        $null = & git merge-base --is-ancestor HEAD "origin/$branch"
        if ($LASTEXITCODE -eq 0) { Write-Host "Pull request $($same.number) already proposes exactly these changes."; return }
    }
}

# Written as new files, not copied: a copy keeps its old time, and git can then miss a change that keeps the size the same.
foreach ($f in $files) { [System.IO.File]::WriteAllBytes((Join-Path $repo $f), [System.IO.File]::ReadAllBytes((Join-Path (Resolve-Path -LiteralPath $ResultFolder).Path $f))) }
$null = Invoke-Tool 'Making the branch' git @('switch', '-C', $branch)
$null = Invoke-Tool 'Adding the changed files' git (@('add', '--') + $files)
$title = "Catalog $($result.version): changes in $(@($result.ids).Count) tools"
$null = Invoke-Tool 'Saving the changes' git @('-c', 'user.name=github-actions[bot]', '-c', "user.email=$bot", 'commit', '-m', $title)
$null = Invoke-Tool 'Letting git use the token of the workflow' gh @('auth', 'setup-git')
$null = Invoke-Tool 'Sending the branch' git @('push', '--force', 'origin', "HEAD:refs/heads/$branch")

$body = Join-Path $ResultFolder 'pull-request.md'
@(Get-Content -LiteralPath (Join-Path $ResultFolder 'changes.md')) + '', 'The tests, and a real install of the changed tools, run on this branch. Wait for both to pass before merging.', '', $mark | Set-Content -LiteralPath $body -Encoding utf8
if ($open) { Invoke-Tool 'Updating the pull request' gh @('pr', 'edit', "$($open.number)", '--title', $title, '--body-file', $body) | Write-Host }
else {
    Invoke-Tool 'Opening the pull request' gh @('pr', 'create', '--base', 'main', '--head', $branch, '--title', $title, '--body-file', $body) -NextSteps @(
        'Allow it once: Settings > Actions > General > Workflow permissions > Allow GitHub Actions to create and approve pull requests'
        "Or open it by hand: $env:GITHUB_SERVER_URL/$env:GITHUB_REPOSITORY/compare/main...$branch"
        'Then run the workflow again: Actions > Catalog changes > Run workflow') | Write-Host
}

# GitHub does not start workflows for what a workflow pushes, so start them here.
$null = Invoke-Tool 'Starting the tests' gh @('workflow', 'run', 'tests.yml', '--ref', $branch)
$null = Invoke-Tool 'Starting the installs of the changed tools' gh @('workflow', 'run', 'catalog.yml', '--ref', $branch, '-f', "ids=$(@($result.ids) -join ' ')")
Write-Host 'Started the tests and the installs of the changed tools.'
