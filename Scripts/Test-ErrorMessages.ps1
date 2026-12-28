<#
.SYNOPSIS
    Checks the code against the rules for error messages in CLAUDE.md. Returns one object for each violation.
.DESCRIPTION
    Runs in the test suite and in Build-Module.ps1. It reads the code without running it. No output means that all is well.
#>
[CmdletBinding()]
param([string[]]$Path)

$root = Split-Path -Parent $PSScriptRoot
if (-not $Path) {
    $Path = @(Get-ChildItem -LiteralPath (Join-Path $root 'ToolInstall'), (Join-Path $root 'Scripts') -Recurse -File | Where-Object { $_.Extension -in '.ps1', '.psm1' } | ForEach-Object FullName) +
        @((Join-Path $root 'Tests/Invoke-Tests.ps1')) + @(Get-ChildItem -LiteralPath (Join-Path $root '.github/workflows') -Filter '*.yml' | ForEach-Object FullName)
}
$makers = 'New-TIError', 'New-TINotFoundError'
$loggers = 'Write-TIFallback', 'Write-TIProblem', 'Write-TILog', 'Write-Error'
$parts = 'Goal:', 'Problem:', 'Location:', 'Next steps:'
$vague = '^\W*(please\s+)?(try|retry|run it|do it)?\s*(again|later|retry|contact (your )?(support|administrator))?\W*$|^\W*(please\s+)?contact support'
$hasParts = { param($text) @($parts | Where-Object { -not $text.Contains($_) }).Count -eq 0 }
$calls = { param($ast, $names) @($ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $x.GetCommandName() -in $names }, $true)) }

foreach ($file in $Path) {
    $text = [System.IO.File]::ReadAllText($file)
    $name = $file.Replace($root, '').TrimStart('\', '/')
    $report = { param($line, $rule) [pscustomobject]@{ File = $name; Line = $line; Rule = $rule } }
    $lineOf = { param($index) ($text.Substring(0, $index) -split "`n").Count }

    # Also inside strings, where scripts for other processes are kept.
    foreach ($m in [regex]::Matches($text, 'catch(\s*\[[^\]]+\])*\s*\{(\s|#[^\n]*\n)*\}')) { & $report (& $lineOf $m.Index) 'Empty catch block. Log the fallback with Write-TIFallback, or let the error go on.' }

    if ($file -like '*.yml') {
        foreach ($m in [regex]::Matches($text, 'throw\s+[''"](?<t>[^\n]*)')) {
            if (-not (& $hasParts $m.Groups['t'].Value)) { & $report (& $lineOf $m.Index) 'throw without the four parts (Goal, Problem, Location, Next steps).' }
        }
        continue
    }
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$errors)
    if ($errors) { & $report $errors[0].Extent.StartLineNumber "The file does not parse: $($errors[0].Message)"; continue }
    $isHelper = [System.IO.Path]::GetFileName($file) -eq 'Errors.ps1'

    foreach ($t in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.ThrowStatementAst] }, $true)) {
        if ($null -eq $t.Pipeline -or (& $calls $t $makers).Count -gt 0 -or (& $hasParts $t.Extent.Text)) { continue }
        & $report $t.Extent.StartLineNumber 'throw without the four parts. Use: throw (New-TIError -Goal ... -Problem ... -NextSteps ...).'
    }
    foreach ($c in (& $calls $ast 'Write-Error')) {
        if ((& $calls $c $makers).Count -eq 0) { & $report $c.Extent.StartLineNumber 'Write-Error without the four parts. Use: Write-Error -ErrorRecord (New-TIError ...).' }
    }
    foreach ($m in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and "$($x.Member)" -in 'ThrowTerminatingError', 'WriteError', 'WriteWarning' }, $true)) {
        # ThrowTerminatingError($_) in a trap or catch passes on the caught error, as a bare throw does.
        $handler = $m.Parent
        while ($handler -and $handler -isnot [System.Management.Automation.Language.TrapStatementAst] -and $handler -isnot [System.Management.Automation.Language.CatchClauseAst]) { $handler = $handler.Parent }
        if ($handler -and "$($m.Member)" -eq 'ThrowTerminatingError' -and @($m.Arguments).Count -eq 1 -and $m.Arguments[0].Extent.Text -eq '$_') { continue }
        if ((& $calls $m $makers).Count -eq 0) { & $report $m.Extent.StartLineNumber "$($m.Member) without the four parts. Give it New-TIError." }
    }
    if (-not $isHelper) {
        foreach ($c in (& $calls $ast 'Write-Warning')) { & $report $c.Extent.StartLineNumber 'Write-Warning. Use Write-TIProblem for a failure, or Write-TIFallback -Show for a fallback, so that it is complete and logged.' }
    }
    foreach ($c in (& $calls $ast ('New-TIError', 'Write-TIProblem'))) {
        $given = @($c.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object ParameterName)
        foreach ($p in 'Goal', 'Problem', 'NextSteps') { if ($p -notin $given) { & $report $c.Extent.StartLineNumber "$($c.GetCommandName()) without -$p." } }
        for ($i = 0; $i -lt $c.CommandElements.Count - 1; $i++) {
            $e = $c.CommandElements[$i]
            if ($e -isnot [System.Management.Automation.Language.CommandParameterAst] -or $e.ParameterName -notin 'Goal', 'Problem', 'NextSteps') { continue }
            foreach ($s in $c.CommandElements[$i + 1].FindAll({ param($x) $x -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $x.Parent -isnot [System.Management.Automation.Language.CommandAst] -or $x -eq $c.CommandElements[$i + 1] -and $x -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
                if ($s.Value -match '\w' -and $s.Value -match $vague) { & $report $s.Extent.StartLineNumber "-$($e.ParameterName) says nothing specific: '$($s.Value)'." }
            }
        }
    }
    foreach ($k in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CatchClauseAst] }, $true)) {
        $passesOn = $k.Body.FindAll({ param($x) $x -is [System.Management.Automation.Language.ThrowStatementAst] -or ($x -is [System.Management.Automation.Language.VariableExpressionAst] -and $x.VariablePath.UserPath -in '_', 'PSItem') }, $true)
        if (@($passesOn).Count -eq 0 -and (& $calls $k.Body $loggers).Count -eq 0) { & $report $k.Extent.StartLineNumber 'catch hides the error. Log the fallback with Write-TIFallback ... $_, or let the error go on.' }
    }
    foreach ($c in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $x.GetCommandName() -match '^(Remove|Set|New|Move|Copy|Add|Invoke|Start|Install|Save|Out)-' }, $true)) {
        if ($c.Extent.Text -match '-(ErrorAction|EA)\s+[''"]?(SilentlyContinue|Ignore|0)\b') { & $report $c.Extent.StartLineNumber "$($c.GetCommandName()) hides its errors. Use -ErrorAction Stop in a try block, and log the fallback." }
    }
}
