#Requires -Version 5.1
# Pester 5+ tests for the ToolInstall module. Nothing here touches a real package manager:
# installs go through $script:ProcessRunnerOverride, prompts through $script:ConsoleAdapter,
# and all user state lives under TestDrive via TOOLINSTALL_DATA_DIR / TOOLINSTALL_POLICY_PATH.

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:ModulePath = Join-Path $RepoRoot 'ToolInstall/ToolInstall.psd1'
    $env:TOOLINSTALL_DATA_DIR = Join-Path ([IO.Path]::GetTempPath()) ("tf-tests-" + [guid]::NewGuid().ToString('N'))
    $env:TOOLINSTALL_POLICY_PATH = Join-Path $env:TOOLINSTALL_DATA_DIR 'no-policy.json'
    New-Item -ItemType Directory -Path $env:TOOLINSTALL_DATA_DIR -Force | Out-Null
    Import-Module $ModulePath -Force
    # No test may search GitHub, sign in, open a browser or download the catalog.
    function Block-TIIssueTraffic {
        InModuleScope ToolInstall {
            $script:IssueSearchOverride = { $null }; $script:GhSignedInOverride = $false; $script:OpenUrlOverride = { throw 'a test opened a browser' }
            $script:CatalogDownloadOverride = { throw 'a test downloaded the catalog' }
            $script:UpdateCheckOverride = { throw 'a test started a background check' }
            $script:RetryDelayMs = 0
        }
    }
    Block-TIIssueTraffic

    # Builds a console adapter that answers ReadLine from a queue and reports keys from another queue.
    function New-FakeConsole {
        param([string[]]$Answers = @(), [object[]]$Keys = @(), [bool]$Interactive = $true, [bool]$CanPoll = $true)
        $state = [pscustomobject]@{
            Answers = [System.Collections.Generic.Queue[string]]::new([string[]]$Answers)
            Keys    = [System.Collections.Generic.Queue[object]]::new([object[]]$Keys)
            Output  = [System.Collections.Generic.List[string]]::new()
            Prompts = [System.Collections.Generic.List[string]]::new()
            Flushes = 0
            Slept   = 0
            KeyAfterMs = -1
        }
        $adapter = [pscustomobject]@{
            State         = $state
            IsInteractive = { $Interactive }.GetNewClosure()
            CanPollKey    = { $CanPoll }.GetNewClosure()
            FlushInput    = { $state.Flushes++ }.GetNewClosure()
            KeyAvailable  = { $state.Keys.Count -gt 0 -and $state.Slept -ge $state.KeyAfterMs }.GetNewClosure()
            ReadKey       = { $state.Keys.Dequeue() }.GetNewClosure()
            ReadLine      = { param($p) $state.Prompts.Add($p); if ($state.Answers.Count) { $state.Answers.Dequeue() } else { $null } }.GetNewClosure()
            WriteLine     = { param($t) $state.Output.Add([string]$t) }.GetNewClosure()
            SleepMs       = { param($ms) $state.Slept += $ms }.GetNewClosure()
        }
        return $adapter
    }

    function New-Key([System.ConsoleKey]$Key, [char]$Char, [bool]$Ctrl = $false) {
        [System.ConsoleKeyInfo]::new($Char, $Key, $false, $false, $Ctrl)
    }

    # Writes a learned catalog holding a fake tool 'tfdemo' whose binary lands in $BinDir.
    function Set-DemoLearnedCatalog {
        param([string]$BinDir, [string[]]$Requires = @(), [object[]]$ExtraTools = @(), [string[]]$Scopes = @('CurrentUser', 'AllUsers'))
        $tools = @(
            [ordered]@{
                id = 'tfdemo'; name = 'TF Demo'; category = 'test'; commands = @('tfdemo', 'tfdemo2'); commandsSource = 'curated'
                verify = @{ type = 'run'; command = 'tfdemo'; args = @('--version') }
                recipes = @(@{
                    mechanism = 'winget'; package = 'Test.TfDemo'; source = 'winget'; requires = $Requires
                    arch = @('any'); scopes = $Scopes; minOS = $null
                    path = @{ hints = @($BinDir); persist = 'installer' }
                })
                observations = @()
            }
        ) + $ExtraTools
        $obj = [ordered]@{ schema = 1; os = 'windows'; generated = '2026-12-23'; preferences = @{}; tools = $tools }
        $obj | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json')
        InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
    }

    # Process runner: an install of Test.* writes the demo binary as a .cmd; anything else "succeeds".
    function New-FakeRunner {
        param([string]$BinDir, [int]$InstallExit = 0, [switch]$InstallsBeforeExit)
        $log = [System.Collections.Generic.List[object]]::new()
        $runner = {
            param($FilePath, $Arguments, $Elevate, $Method)
            $log.Add([pscustomobject]@{ FilePath = $FilePath; Arguments = @($Arguments); Elevate = $Elevate })
            $joined = @($Arguments) -join ' '
            if ($joined -match 'install' -and $joined -match 'Test\.') {
                if ($InstallExit -ne 0 -and -not $InstallsBeforeExit) { return [pscustomobject]@{ ExitCode = $InstallExit; StdOut = ''; StdErr = 'boom'; Elevated = $false } }
                New-Item -ItemType Directory -Path $BinDir -Force | Out-Null
                Set-Content -LiteralPath (Join-Path $BinDir 'tfdemo.cmd') -Value "@echo tfdemo-ran %*`r`n@if `"%1`"==`"--version`" echo tfdemo 1.2.3"
                Set-Content -LiteralPath (Join-Path $BinDir 'tfdemo2.cmd') -Value '@echo tfdemo2-ran %*'
                if ($InstallExit -ne 0) { return [pscustomobject]@{ ExitCode = $InstallExit; StdOut = ''; StdErr = ''; Elevated = $false } }
            }
            return [pscustomobject]@{ ExitCode = 0; StdOut = 'tfdemo 1.2.3'; StdErr = ''; Elevated = [bool]$Elevate }
        }.GetNewClosure()
        [pscustomobject]@{ Runner = $runner; Log = $log }
    }
}

AfterAll {
    Remove-Module ToolInstall -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $env:TOOLINSTALL_DATA_DIR -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Env:TOOLINSTALL_DATA_DIR, Env:TOOLINSTALL_POLICY_PATH -ErrorAction SilentlyContinue
}

Describe 'Module surface' {
    It 'exports exactly the commands in the spec and the setup proposal' {
        $expected = 'Enable-TI', 'Disable-TI', 'Invoke-TI', 'Resolve-TI', 'Get-TIRecipe',
            'Find-TIRecipe', 'Test-TIRecipe', 'Export-TIRecipe', 'Update-TICatalog',
            'Get-TIHistory', 'Get-TIConfig', 'Set-TIConfig', 'Register-TIResolver',
            'Get-TISetup', 'Invoke-TISetup', 'Get-TISetupProfile', 'Set-TISetupProfile',
            'Export-TISetupProfile', 'Import-TISetupProfile', 'Install-Tool', 'Get-TIFailure', 'Submit-TIIssue',
            'Get-TIUpdate', 'Update-Tool'
        (Get-Command -Module ToolInstall).Name | Sort-Object | Should -Be ($expected | Sort-Object)
    }
    It 'does not hook CommandNotFoundAction on import' {
        Import-Module $ModulePath -Force
        Block-TIIssueTraffic
        InModuleScope ToolInstall { $script:HandlerEnabled | Should -BeFalse }
    }
    It 'parses every script file without errors' {
        Get-ChildItem (Join-Path $RepoRoot 'ToolInstall') -Recurse -Include *.ps1, *.psm1 | ForEach-Object {
            $errs = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$errs)
            $errs | Should -BeNullOrEmpty -Because $_.Name
        }
    }
}

Describe 'Shipped Windows catalog' {
    BeforeAll {
        $script:cat = Get-Content (Join-Path $RepoRoot 'ToolInstall/Catalog/windows.json') -Raw | ConvertFrom-Json
        $script:data = Get-Content (Join-Path $RepoRoot 'Data/toolinstall-catalog-windows.json') -Raw | ConvertFrom-Json
    }
    It 'is the data file' {
        ($cat | ConvertTo-Json -Depth 20) | Should -BeExactly ($data | ConvertTo-Json -Depth 20)
    }
    It 'holds 310 tools and 416 commands' {
        $cat.tools.Count | Should -Be 310
        ($cat.tools.commands | Sort-Object -Unique).Count | Should -Be 416
    }
    It 'has the mechanism mix the spec states' {
        $mech = $cat.tools.recipes | Group-Object mechanism -AsHashTable
        $mech['winget'].Count | Should -Be 237
        $mech['uv'].Count | Should -Be 35
        $mech['npm'].Count | Should -Be 36
        $mech['dotnet-tool'].Count | Should -Be 1
        $mech['preinstalled'].Count | Should -Be 1
    }
    It 'has unique tool ids and a well-formed recipe for every tool' {
        ($cat.tools.id | Sort-Object -Unique).Count | Should -Be 310
        foreach ($t in $cat.tools) {
            $t.commands.Count | Should -BeGreaterThan 0 -Because $t.id
            $t.commandsSource | Should -BeIn @('manifest', 'partial', 'curated') -Because $t.id
            $t.verify.type | Should -BeIn @('run', 'exists') -Because $t.id
            @($t.observations | Where-Object { $_ }).Count | Should -Be 0 -Because $t.id
            foreach ($r in $t.recipes) {
                $r.mechanism | Should -BeIn @('winget', 'scoop', 'brew', 'apt', 'dnf', 'npm', 'uv', 'dotnet-tool', 'cargo', 'preinstalled', 'url') -Because $t.id
                if ($r.mechanism -ne 'preinstalled') { $r.package | Should -Not -BeNullOrEmpty -Because $t.id }
            }
        }
    }
    It 'has every requires id present in the catalog' {
        $ids = [System.Collections.Generic.HashSet[string]]::new([string[]]$cat.tools.id)
        foreach ($r in $cat.tools.recipes) { foreach ($q in @($r.requires)) { $ids.Contains($q) | Should -BeTrue -Because $q } }
    }
    It 'indexes commands to tools at load, many-to-many' {
        InModuleScope ToolInstall {
            Initialize-TICatalogIndex -Force
            $script:CommandIndex['npm'][0].id | Should -Be 'node'
            $script:CommandIndex['node'][0].commands | Should -Contain 'npx'
        }
        (Get-TIRecipe -Command git).recipes[0].package | Should -Be 'Git.Git'
        Find-TIRecipe -Query python | Should -Not -BeNullOrEmpty
    }
    It 'CATALOG.md is generated from the JSON' {
        $out = Join-Path $env:TOOLINSTALL_DATA_DIR 'CATALOG.md'
        & (Join-Path $RepoRoot 'Scripts/Build-CatalogDoc.ps1') -OutputPath $out
        $md = Get-Content $out -Raw
        $md | Should -Match 'Git\.Git'
        $md | Should -Match 'typescript'
    }
}

Describe 'Google, Microsoft and AWS command-line tools' {
    It 'maps <Cmd> to <Pkg> (<Mech>)' -ForEach @(
        @{ Cmd = 'gcloud'; Mech = 'winget'; Pkg = 'Google.CloudSDK' }, @{ Cmd = 'gemini'; Mech = 'npm'; Pkg = '@google/gemini-cli' },
        @{ Cmd = 'gemini-api'; Mech = 'winget'; Pkg = 'Google.GeminiAPICLI' }, @{ Cmd = 'firebase'; Mech = 'npm'; Pkg = 'firebase-tools' },
        @{ Cmd = 'clasp'; Mech = 'npm'; Pkg = '@google/clasp' }, @{ Cmd = 'gws'; Mech = 'winget'; Pkg = 'Google.WorkspaceCLI' },
        @{ Cmd = 'gwscli'; Mech = 'npm'; Pkg = '@googleworkspace/gwscli' }, @{ Cmd = 'agy'; Mech = 'winget'; Pkg = 'Google.AntigravityCLI' },
        @{ Cmd = 'workiq'; Mech = 'npm'; Pkg = '@microsoft/workiq' }, @{ Cmd = 'atk'; Mech = 'npm'; Pkg = '@microsoft/m365agentstoolkit-cli' },
        @{ Cmd = 'swa'; Mech = 'npm'; Pkg = '@azure/static-web-apps-cli' }, @{ Cmd = 'tfx'; Mech = 'npm'; Pkg = 'tfx-cli' },
        @{ Cmd = 'fab'; Mech = 'uv'; Pkg = 'ms-fabric-cli' }, @{ Cmd = 'a365'; Mech = 'dotnet-tool'; Pkg = 'Microsoft.Agents.A365.DevTools.Cli' },
        @{ Cmd = 'aspire'; Mech = 'winget'; Pkg = 'Microsoft.Aspire' }, @{ Cmd = 'winapp'; Mech = 'winget'; Pkg = 'Microsoft.WinAppCli' },
        @{ Cmd = 'cdk'; Mech = 'npm'; Pkg = 'aws-cdk' }, @{ Cmd = 'agentcore'; Mech = 'npm'; Pkg = '@aws/agentcore' },
        @{ Cmd = 'eb'; Mech = 'uv'; Pkg = 'awsebcli' }, @{ Cmd = 'cfn-lint'; Mech = 'uv'; Pkg = 'cfn-lint' }
    ) {
        $t = @(Get-TIRecipe -Command $Cmd)
        $t.Count | Should -Be 1
        $t[0].recipes[0].mechanism | Should -Be $Mech
        $t[0].recipes[0].package | Should -Be $Pkg
    }
}

Describe 'Error messages' {
    # The rules are in CLAUDE.md. If the first test fails, fix the messages that it names; do not change the check.
    BeforeAll { $script:checker = Join-Path $RepoRoot 'Scripts/Test-ErrorMessages.ps1' }

    It 'follow the rules everywhere' {
        @(& $checker | ForEach-Object { "$($_.File):$($_.Line) $($_.Rule)" }) -join "`n" | Should -BeNullOrEmpty
    }
    It 'are checked for: <Name>' -ForEach @(
        @{ Name = 'a bare throw'; Code = "throw 'something broke'" }
        @{ Name = 'a bare exception'; Code = "throw [System.Exception]::new('x')" }
        @{ Name = 'Write-Error with text'; Code = "Write-Error 'x'" }
        @{ Name = 'Write-Warning'; Code = "Write-Warning 'x'" }
        @{ Name = 'an empty catch'; Code = 'try { Get-Date } catch { }' }
        @{ Name = 'a catch with only a comment'; Code = "try { Get-Date } catch {`n # never mind`n}" }
        @{ Name = 'a catch that hides the error'; Code = 'try { Get-Date } catch { return $null }' }
        @{ Name = 'an empty catch inside a script text'; Code = "`$x = 'try { 1 } catch { }'" }
        @{ Name = 'a bare terminating error'; Code = '$PSCmdlet.ThrowTerminatingError($_)' }
        @{ Name = 'a new terminating error in a catch'; Code = 'try { Get-Date } catch { $PSCmdlet.ThrowTerminatingError($other) }' }
        @{ Name = 'a missing part'; Code = "throw (New-TIError -Goal 'Loading x' -Problem 'No file y')" }
        @{ Name = 'a vague next step'; Code = "throw (New-TIError -Goal 'Loading x' -Problem 'No file y' -NextSteps 'Try again.')" }
        @{ Name = 'contact support'; Code = "Write-TIProblem -Goal 'Loading x' -Problem 'No file y' -NextSteps 'Run z', 'Contact support'" }
        @{ Name = 'a change that hides its errors'; Code = 'Remove-Item x -ErrorAction SilentlyContinue' }
    ) {
        $file = Join-Path $TestDrive 'bad.ps1'
        Set-Content -LiteralPath $file -Value $Code
        @(& $checker -Path $file).Count | Should -BeGreaterThan 0
    }
    It 'accepts code that follows the rules' {
        $file = Join-Path $TestDrive 'good.ps1'
        Set-Content -LiteralPath $file -Value 'try { Get-Date } catch { throw }', 'trap { $PSCmdlet.ThrowTerminatingError($_) }', 'try { Get-Date } catch { Write-TIFallback "a" "b" $_ }',
            'throw (New-TIError -Goal "Loading x" -Problem "No file y" -NextSteps "Run z" -ErrorRecord $_)', 'Get-Command x -ErrorAction SilentlyContinue'
        & $checker -Path $file | Should -BeNullOrEmpty
    }
    It 'have the four parts, name the function and file, and keep the first error' {
        $err = $null
        try { Update-TICatalog -SourceUri (Join-Path $TestDrive 'no-such.json') } catch { $err = $_ }
        $err.Exception.Message | Should -Match '(?s)^\s+Goal:     Updating the windows catalog.*\n  Problem:  There is no file .*no-such\.json.*\n  Location: Update-TICatalog \(Public/Update-TICatalog\.ps1, line \d+\)\r?\n  Next steps:\r?\n   1\. \S'
        $err.FullyQualifiedErrorId | Should -Match '^SourceNotFound'

        Set-Content -LiteralPath (Join-Path $TestDrive 'bad.json') -Value '{ not json'
        try { Update-TICatalog -SourceUri (Join-Path $TestDrive 'bad.json') } catch { $err = $_ }
        $err.Exception.InnerException | Should -Not -BeNullOrEmpty
        $err.Exception.Data['OriginalStackTrace'] | Should -Match 'Update-TICatalog'
    }
    It 'keep their layout in the default view at the prompt' {
        # Without a script file, as at the prompt. PowerShell 7 joins the lines of an error that comes from a file.
        # GitHub sets Stop, and then Windows PowerShell throws at the first error line of the child process.
        $ErrorActionPreference = 'Continue'
        foreach ($line in 'Update-TICatalog -SourceUri .\no-such.json', 'Install-Tool no-such-one', 'no-such-cmd-xyz') {
            $text = "`$env:TOOLINSTALL_DATA_DIR = '$env:TOOLINSTALL_DATA_DIR'; Import-Module '$ModulePath'; `$null = Set-TIConfig -CatalogUpdates Off; Enable-TI; try { $line } catch { `$_ | Out-String }; if (`$Error) { `$Error[0] | Out-String }"
            $out = (& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $text 2>&1 | Out-String) -replace "$([char]27)\[[0-9;]*m"
            $out | Should -Match '(?m)^  Goal: .*\n  Problem: ' -Because $line
            $out | Should -Match '(?m)^  Next steps:\s*\n   1\. ' -Because $line
        }
    }
    It 'name the right file in the published single-file module' {
        $dir = Join-Path $TestDrive 'built'
        $null = New-Item -ItemType Directory -Path $dir -Force
        $body = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ToolInstall/Private/Errors.ps1'))
        $file = Join-Path $dir 'ToolInstall.psm1'
        [System.IO.File]::WriteAllText($file, "#region Private\Errors.ps1`n$body`n#endregion Private\Errors.ps1`n#region Public\Get-Demo.ps1`nfunction Get-Demo {`n    throw (New-TIError -Goal 'g' -Problem 'p' -NextSteps 's')`n}`n#endregion Public\Get-Demo.ps1`n")
        $made = & { . ([scriptblock]::Create("Import-Module '$file' -Prefix Built -DisableNameChecking")); try { Get-BuiltDemo } catch { $_.Exception.Message } }
        Remove-Module ToolInstall -Force -ErrorAction SilentlyContinue
        Import-Module $ModulePath -Force
        Block-TIIssueTraffic
        $made | Should -Match 'Location: Get-Demo \(Public/Get-Demo\.ps1, line 2\)'
    }
    It 'never hold a secret' {
        InModuleScope ToolInstall {
            $e = New-TIError -Goal 'Asking a server' -Problem 'It said no to https://me:hunter2@host.example/x?sig=abc123 with token=abcdef123456' -NextSteps 'Check Authorization: Bearer abcdef1234567890'
            $all = "$($e.Exception.Message) $($e.Exception.Data['ToolInstallProblem']) $($e.Exception.Data['ToolInstallNextSteps'])"
            $all | Should -Not -Match 'hunter2|abc123|abcdef'
            $all | Should -Match '<secret>'
        }
    }
    It 'do not come from the permission check, which works without Get-Acl' {
        InModuleScope ToolInstall {
            $file = Join-Path (Get-TIDataDir) 'acl.json'
            [System.IO.File]::WriteAllText($file, '{}')
            Test-TISafeCatalogPath -Path $file | Should -BeTrue
            $null = icacls $file /grant '*S-1-1-0:(M)'
            Test-TISafeCatalogPath -Path $file | Should -BeFalse
            Get-Content -LiteralPath (Join-Path (Get-TIDataDir) 'toolinstall.log') -Raw | Should -Not -Match 'ACL inspection skipped'
        }
    }
    It 'log each fallback once, with the reason and the stack trace' {
        InModuleScope ToolInstall {
            $log = Join-Path (Get-TIDataDir) 'toolinstall.log'
            $path = Join-Path (Get-TIDataDir) 'broken-settings.json'
            [System.IO.File]::WriteAllText($path, '{ "a": ')
            foreach ($n in 1, 2) { $null = Read-TIJsonHashtable -Path $path -WarningAction SilentlyContinue 3>$null }
            $found = @(Get-Content -LiteralPath $log | Where-Object { $_ -match 'broken-settings' -and $_ -match ' WARN ' })
            $found.Count | Should -Be 1
            $found[0] | Should -Match 'Read-TIJsonHashtable \(Private/Setup\.ps1, line \d+\): .*Using instead: .*Cause: '
            (Get-Content -LiteralPath $log -Raw) | Should -Match '(?m)^    at Read-TIJsonHashtable'
        }
    }
    It 'come only after a temporary failure was tried again' {
        InModuleScope ToolInstall {
            $script:tries = 0
            Invoke-TIWithRetry 'A test request' { $script:tries++; if ($script:tries -lt 3) { throw [System.TimeoutException]::new('slow') }; 'ok' } | Should -Be 'ok'
            $script:tries | Should -Be 3
            $script:tries = 0
            { Invoke-TIWithRetry 'Another request' { $script:tries++; throw [System.UnauthorizedAccessException]::new('no') } } | Should -Throw '*no*'
            $script:tries | Should -Be 1
        }
    }
    It 'keep a copy of a learned file that cannot be read' {
        InModuleScope ToolInstall {
            $path = Get-TILearnedCatalogPath
            $had = if (Test-Path -LiteralPath $path) { [System.IO.File]::ReadAllText($path) }
            try {
                [System.IO.File]::WriteAllText($path, 'damaged')
                $null = Get-TILearnedCatalogObject 3>$null
                [System.IO.File]::ReadAllText("$path.unreadable") | Should -Be 'damaged'
            } finally {
                Remove-Item -LiteralPath $path, "$path.unreadable" -Force -ErrorAction SilentlyContinue
                if ($had) { [System.IO.File]::WriteAllText($path, $had) }
            }
        }
    }
    It 'summarize a list when some of it failed' {
        Install-Tool no-such-one, no-such-two -ErrorAction SilentlyContinue -ErrorVariable e -WarningVariable w -WarningAction SilentlyContinue
        $e.Count | Should -BeGreaterOrEqual 2
        "$w" | Should -Match '2 of 2 were not installed: no-such-one, no-such-two'
    }
}

Describe 'Weekly catalog check' -Skip:($PSVersionTable.PSVersion -lt [version]'7.4') {
    BeforeAll {
        $script:finder = Join-Path $RepoRoot 'Scripts/Find-CatalogChange.ps1'
        function script:New-Fact([hashtable]$With = @{}) {
            $f = @{ found = $true; version = '2.0'; arch = @('x64'); installerTypes = @('zip/portable'); scopes = @(); minOS = $null; elevation = @(); runtime = $null; commands = @('one'); from = @('a.example'); deprecated = $null; error = $null }
            foreach ($k in $With.Keys) { $f[$k] = $With[$k] }
            return $f
        }
        function script:Invoke-Finder([hashtable]$Facts, [hashtable]$Recipe = @{}) {
            $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $dir
            $r = [ordered]@{ mechanism = 'winget'; package = 'Test.One'; arch = @('x64'); scopes = @(); installerTypes = @('zip/portable'); minOS = $null; provenance = [ordered]@{ manifestVersion = '1.0'; checked = '2026-01-01' } }
            foreach ($k in $Recipe.Keys) { $r[$k] = $Recipe[$k] }
            [ordered]@{ schema = 1; version = '2999.01.02.3'; generated = '2026-01-01'; tools = @([ordered]@{ id = 'one'; commands = @('one'); recipes = @($r) }) } | ConvertTo-Json -Depth 9 | Set-Content (Join-Path $dir 'cat.json')
            $Facts | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $dir 'facts.json')
            & $finder -CatalogPath (Join-Path $dir 'cat.json') -FactsPath (Join-Path $dir 'facts.json') -Apply -OutputFolder $dir 6>$null
            [pscustomobject]@{
                Result = Get-Content (Join-Path $dir 'result.json') -Raw | ConvertFrom-Json; Catalog = Get-Content (Join-Path $dir 'cat.json') -Raw | ConvertFrom-Json
                Findings = Get-Content (Join-Path $dir 'findings.md') -Raw; Changes = Get-Content (Join-Path $dir 'changes.md') -Raw; Dir = $dir
            }
        }
    }
    It 'applies what changed upstream, and gives the catalog a later version' {
        $x = Invoke-Finder @{ 'one|old' = New-Fact @{ version = '1.0' }; 'one|new' = New-Fact @{ arch = @('arm64', 'x64') } }
        $x.Result.changes | Should -Be 1
        $x.Result.findings | Should -Be 0
        $x.Catalog.tools[0].recipes[0].arch | Should -Be 'x64', 'arm64'
        $x.Catalog.tools[0].recipes[0].provenance.manifestVersion | Should -Be '2.0'
        $x.Catalog.version | Should -Be '2999.01.02.4'
    }
    It 'changes nothing for a new version that is otherwise the same' {
        $x = Invoke-Finder @{ 'one|old' = New-Fact @{ version = '1.0' }; 'one|new' = New-Fact }
        $x.Result.changes + $x.Result.findings | Should -Be 0
        $x.Catalog.version | Should -Be '2999.01.02.3'
    }
    It 'leaves a value alone that was set by hand, and reports it' {
        $x = Invoke-Finder @{ 'one|old' = New-Fact @{ minOS = '10.0.17763.0' }; 'one|new' = New-Fact @{ minOS = '10.0.19041.0' } } @{ minOS = '10.0.22000.0' }
        $x.Result.changes | Should -Be 0
        $x.Findings | Should -Match 'set by hand'
        $x.Catalog.tools[0].recipes[0].minOS | Should -Be '10.0.22000.0'
    }
    It 'reports <Name>' -ForEach @(
        @{ Name = 'a package that is gone'; New = @{ found = $false }; Want = 'is gone from winget' }
        @{ Name = 'a deprecated package'; New = @{ deprecated = 'use two' }; Want = 'Deprecated: `use two`' }
        @{ Name = 'a command that is gone'; New = @{ commands = @('uno') }; Want = 'no longer has: `one`' }
        @{ Name = 'downloads from another place'; New = @{ from = @('b.example') }; Want = 'now come from `b.example`' }
        @{ Name = 'a package that could not be read'; New = @{ found = $false; error = 'HTTP 500' }; Want = 'Could not be checked: `HTTP 500`' }
    ) {
        $x = Invoke-Finder @{ 'one|old' = New-Fact @{ version = '1.0' }; 'one|new' = New-Fact $New }
        $x.Result.findings | Should -BeGreaterThan 0
        $x.Findings | Should -Match ([regex]::Escape($Want))
        $x.Catalog.version | Should -Be '2999.01.02.3'
    }
    It 'does not let text from a package add links, mentions or table cells' {
        $x = Invoke-Finder @{ 'one|new' = New-Fact @{ deprecated = "a``| @someone <img src=x>`n# [b](https://c.example)" } }
        $x.Findings | Should -Match '`a / @someone <img src=x> # \[b\]\(https://c\.example\)`'
    }
    It 'opens one pull request and one issue, and respects a refusal and the work of a person' {
        # A real git repository with a local folder as its server, and a stand-in for gh.
        $root = Join-Path $TestDrive 'pub'; $work = Join-Path $root 'work'; $tools = Join-Path $root 'bin'
        $null = New-Item -ItemType Directory $root, $tools, (Join-Path $work 'Scripts'), (Join-Path $work 'ToolInstall/Private'), (Join-Path $work 'ToolInstall/Catalog'), (Join-Path $work 'Data') -Force
        Copy-Item (Join-Path $RepoRoot 'Scripts/Publish-CatalogChange.ps1') (Join-Path $work 'Scripts'); Copy-Item (Join-Path $RepoRoot 'ToolInstall/Private/Errors.ps1') (Join-Path $work 'ToolInstall/Private')
        $files = 'ToolInstall/Catalog/windows.json', 'Data/toolinstall-catalog-windows.json', 'ToolInstall/CATALOG.md'
        foreach ($f in $files) { Set-Content (Join-Path $work $f) 'old' }
        Set-Content (Join-Path $tools 'gh.ps1') @"
Add-Content '$root/gh.log' (`$args -join ' ')
if (`$args[1] -eq 'list') { `$p = "$root/`$(`$args[0]).json"; if (Test-Path `$p) { Get-Content `$p -Raw } else { '[]' } }
if (`$args[0] -eq 'pr' -and `$args[1] -eq 'create' -and (Test-Path '$root/forbid')) { 'GitHub Actions is not permitted to create or approve pull requests'; `$global:LASTEXITCODE = 1; exit 1 }
`$global:LASTEXITCODE = 0
"@
        $g = { git -C $work -c user.name=T -c user.email=t@example.invalid @args 2>&1 | Out-Null }
        git init -q --bare "$root/server.git"; git init -q -b main $work
        & $g add -A; & $g commit -q -m first; & $g remote add origin "$root/server.git"; & $g push -q origin main
        $res = Join-Path $root 'res'; $null = New-Item -ItemType Directory (Join-Path $res 'ToolInstall/Catalog'), (Join-Path $res 'Data') -Force
        foreach ($f in $files) { Set-Content (Join-Path $res $f) 'new' }
        Set-Content (Join-Path $res 'changes.md') 'table'; Set-Content (Join-Path $res 'findings.md') 'look'
        $say = { param($Key, $Findings) @{ changes = 1; findings = $Findings; version = '2999.01.02.4'; key = $Key; ids = @('one', 'two') } | ConvertTo-Json | Set-Content (Join-Path $res 'result.json') }
        $run = {
            Remove-Item "$root/gh.log" -Force -ErrorAction Ignore
            & $g switch main
            $path = $env:PATH; $here = Get-Location
            try { $env:PATH = "$tools;$env:PATH"; $null = & (Join-Path $work 'Scripts/Publish-CatalogChange.ps1') -ResultFolder $res 6>&1 }
            finally { $env:PATH = $path; Set-Location $here }
            (Get-Content "$root/gh.log" -Raw)
        }
        & $say 'K1' 1
        $log = & $run
        $log | Should -Match 'issue create'
        $log | Should -Match 'pr create --base main --head catalog-update'
        $log | Should -Match 'workflow run tests\.yml --ref catalog-update'
        $log | Should -Match 'workflow run catalog\.yml --ref catalog-update -f ids=one two'
        git -C "$root/server.git" show 'catalog-update:Data/toolinstall-catalog-windows.json' | Should -Be 'new'
        git -C "$root/server.git" show 'main:Data/toolinstall-catalog-windows.json' | Should -Be 'old'

        # Refused before: not proposed again. No findings left: the issue is closed.
        '[{"number":7,"state":"CLOSED","body":"x <!-- catalog-changes: K1 -->"}]' | Set-Content "$root/pr.json"
        '[{"number":3,"title":"Catalog check: tools that need a look","body":"look"}]' | Set-Content "$root/issue.json"
        & $say 'K1' 0
        $log = & $run
        $log | Should -Match 'issue close 3'
        $log | Should -Not -Match 'pr (create|edit)|workflow run'

        # Other changes: the open pull request is updated, unless a person worked on it.
        '[{"number":8,"state":"OPEN","body":"<!-- catalog-changes: K1 -->"}]' | Set-Content "$root/pr.json"
        foreach ($f in $files) { Set-Content (Join-Path $res $f) 'newer' }
        & $say 'K2' 1
        & $run | Should -Match 'pr edit 8'

        # The same changes again: nothing to do, until main has newer code to test them with.
        '[{"number":8,"state":"OPEN","body":"<!-- catalog-changes: K2 -->"}]' | Set-Content "$root/pr.json"
        & $run | Should -Not -Match 'pr edit|workflow run'
        & $g switch main; Set-Content (Join-Path $work 'code.txt') 'fixed'; & $g add -A; & $g commit -q -m fix; & $g push -q origin main
        & $run | Should -Match '(?s)pr edit 8.*workflow run tests'
        git -C "$root/server.git" show 'catalog-update:code.txt' | Should -Be 'fixed'
        & $g switch catalog-update; Set-Content (Join-Path $work 'mine.txt') 'x'; & $g add -A; & $g commit -q -m mine; & $g push -q origin catalog-update
        & $say 'K3' 1
        & $run | Should -Not -Match 'pr edit|workflow run'
        git -C "$root/server.git" show 'catalog-update:mine.txt' | Should -Be 'x'

        # The repository setting is off: the error says where it is.
        Remove-Item "$root/pr.json"; Set-Content "$root/forbid" ''
        & $say 'K4' 0
        { & $run } | Should -Throw '*Allow GitHub Actions to create and approve pull requests*'
    }
}

Describe 'Catalog format' {
    # Modules that are already installed read new catalogs. If this test fails, the catalog now holds something that
    # they do not know. Raise CatalogSchema in Private/Catalog.ps1 and "schema" in the catalog files, so that they ask
    # for a module update instead of misreading it, and then add the new names here. Adding a name without raising the
    # number is right only when older modules can safely ignore it, as with windowsType.
    It 'uses only what format 1 modules understand' {
        $raw = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'ToolInstall/Catalog/windows.json'))
        $catalog = $raw | ConvertFrom-Json
        $catalog.schema | Should -Be 1
        $names = { param($items) @($items | Where-Object { $null -ne $_ } | ForEach-Object { $_.PSObject.Properties.Name } | Sort-Object -Unique) }
        $values = { param($items) @($items | Where-Object { $_ } | Sort-Object -Unique) }
        $known = @{
            tool     = 'category', 'commands', 'commandsSource', 'id', 'missingHint', 'name', 'notes', 'observations', 'recipes', 'standsInFor', 'verify'
            recipe   = 'arch', 'elevation', 'installerTypes', 'mechanism', 'minOS', 'package', 'path', 'provenance', 'requires', 'resume', 'runtime', 'scopes', 'source', 'windowsType', 'windowsTypeHint'
            path     = 'hints', 'persist'
            verify   = 'args', 'command', 'type'
        }
        $tools = $catalog.tools
        & $names $tools | ForEach-Object { $_ | Should -BeIn $known.tool }
        & $names $tools.recipes | ForEach-Object { $_ | Should -BeIn $known.recipe }
        & $names $tools.recipes.path | ForEach-Object { $_ | Should -BeIn $known.path }
        & $names $tools.verify | ForEach-Object { $_ | Should -BeIn $known.verify }
        & $values $tools.verify.type | ForEach-Object { $_ | Should -BeIn 'exists', 'run' }
        & $values $tools.recipes.mechanism | ForEach-Object { $_ | Should -BeIn 'winget', 'npm', 'uv', 'dotnet-tool', 'preinstalled' }
        & $values $tools.recipes.windowsType | ForEach-Object { $_ | Should -BeIn 'client', 'server' }
        & $values $tools.recipes.path.persist | ForEach-Object { $_ | Should -BeIn 'installer', 'manager', 'none', 'toolinstall' }
        & $values $tools.recipes.elevation | ForEach-Object { $_ | Should -BeIn 'elevatesSelf', 'elevationRequired' }
        & $values $tools.recipes.arch | ForEach-Object { $_ | Should -BeIn 'x64', 'arm64', 'x86', 'arm', 'any', 'neutral' }
        & $values ([regex]::Matches($raw, '\{\w+\}') | ForEach-Object { $_.Value }) | ForEach-Object { $_ | Should -Be '{arch}' }
    }
    It 'is the format that the module reads, in every catalog file' {
        $reads = InModuleScope ToolInstall { $script:CatalogSchema }
        foreach ($os in 'windows', 'linux', 'macos') {
            $data = Get-Content -LiteralPath (Join-Path $RepoRoot "ToolInstall/Catalog/$os.json") -Raw -Encoding utf8 | ConvertFrom-Json
            $data.schema | Should -Be $reads
            InModuleScope ToolInstall -Parameters @{ D = $data; O = $os } { Get-TICatalogProblem -Data $D -OS $O } | Should -BeNullOrEmpty
        }
    }
}

Describe 'Catalog updates' {
    BeforeAll {
        function Clear-CatalogState {
            Get-ChildItem -LiteralPath $env:TOOLINSTALL_DATA_DIR -Filter '*.json' -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -like 'catalog-*' -or $_.Name -eq 'learned.json' } | Remove-Item -Force
            InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
        }
        function Set-Download([scriptblock]$Download) { InModuleScope ToolInstall -Parameters @{ D = $Download } { $script:CatalogDownloadOverride = $D } }
        # What the project offers: the shipped catalog, with a different version and one more tool.
        function Set-ProjectCatalog([string]$Version = '2099.1.1', $Schema = 1, [switch]$WithTool, [switch]$Damaged, [string]$Command = 'tfbrandnew') {
            $data = Get-Content -LiteralPath (Join-Path $RepoRoot 'ToolInstall/Catalog/windows.json') -Raw -Encoding utf8 | ConvertFrom-Json
            $data.version = $Version; $data.schema = $Schema
            $data.tools = @($data.tools | Where-Object { $_.id -in 'winget', 'jq' })
            if ($WithTool -or $Damaged) {
                $data.tools += [pscustomobject]@{
                    id = 'tf-brand-new'; name = 'TF Brand New'; category = 'test'; commands = @($Command); commandsSource = 'curated'
                    verify = @{ type = 'exists'; command = $Command }
                    recipes = @(if (-not $Damaged) { @{ mechanism = 'winget'; package = 'Test.TfBrandNew'; source = 'winget'; requires = @(); arch = @('any'); scopes = @('CurrentUser')
                            minOS = $null; path = @{ hints = @($bin); persist = 'installer' } } })
                    observations = @()
                }
            }
            $script:site = [pscustomobject]@{ Json = ($data | ConvertTo-Json -Depth 12); Downloads = [System.Collections.Generic.List[string]]::new() }
            $offer = $script:site
            Set-Download { param($Uri, $OutFile) $offer.Downloads.Add($Uri); [System.IO.File]::WriteAllText($OutFile, $offer.Json) }.GetNewClosure()
        }
        function Use-Console([string[]]$Answers = @(), [bool]$Interactive = $true) {
            $script:con = New-FakeConsole -Answers $Answers -Interactive $Interactive
            InModuleScope ToolInstall -Parameters @{ C = $con; R = $runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        }
        function Invoke-Missing([string]$Name = 'tfbrandnew') { try { Invoke-TI -Name $Name -WarningAction SilentlyContinue } catch [System.Management.Automation.CommandNotFoundException] { } }
        function Get-CatalogVersion { InModuleScope ToolInstall { [string]$script:ShippedCatalogData.version } }
    }
    BeforeEach {
        $script:bin = Join-Path $env:TOOLINSTALL_DATA_DIR ('bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $target = $bin
        $script:runner = {
            $null = New-Item -ItemType Directory -Path $target -Force
            Set-Content -LiteralPath (Join-Path $target 'tfbrandnew.cmd') -Value '@echo brand new'
            [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; Elevated = $false }
        }.GetNewClosure()
        $null = Set-TIConfig -Reset -Confirm:$false
        Clear-CatalogState
        $script:own = Get-CatalogVersion
    }
    AfterAll {
        $null = Set-TIConfig -Reset -Confirm:$false
        Clear-CatalogState
        InModuleScope ToolInstall { $script:ConsoleAdapter = $null; $script:ProcessRunnerOverride = $null }
        Block-TIIssueTraffic
    }

    It 'offers a newer catalog that has the command, and then carries on with the install' {
        Set-ProjectCatalog -WithTool
        Use-Console -Answers 'y', 'y'
        $r = Invoke-Missing
        $con.State.Prompts[0] | Should -BeLike 'Update the catalog and continue?*'
        ($con.State.Output -join "`n") | Should -Match 'a newer catalog has it: TF Brand New'
        $r.ToolId | Should -Be 'tf-brand-new'
        Get-CatalogVersion | Should -Be '2099.1.1'
        $site.Downloads.Count | Should -Be 1
    }
    It 'changes nothing when the answer is no' {
        Set-ProjectCatalog -WithTool
        Use-Console -Answers 'n', 'n'
        Invoke-Missing | Should -BeNullOrEmpty
        Get-CatalogVersion | Should -Be $own
        Get-TIRecipe tfbrandnew | Should -BeNullOrEmpty
    }
    It 'does not ask when the newer catalog lacks the command too, and downloads only once a day' {
        Set-ProjectCatalog
        Use-Console -Answers 'n', 'n'
        Invoke-Missing
        @($con.State.Prompts | Where-Object { $_ -like 'Update the catalog*' }).Count | Should -Be 0
        ($con.State.Output -join "`n") | Should -Match "does not have 'tfbrandnew' either. To get it, run Update-TICatalog"
        Use-Console -Answers 'n'
        Invoke-Missing 'tfsomethingelse'
        $site.Downloads.Count | Should -Be 1
        ($con.State.Output -join "`n") | Should -Not -Match 'newer catalog'
    }
    It 'says nothing when the catalog is already the newest' {
        Set-ProjectCatalog -Version $own -WithTool
        Use-Console -Answers 'n'
        Invoke-Missing
        ($con.State.Output -join "`n") | Should -Not -Match 'a newer catalog has|newer catalog \('
    }
    It 'asks for a module update when the catalog has a newer format, and does not use it' {
        Set-ProjectCatalog -Schema 2 -WithTool
        Use-Console -Answers 'n'
        Invoke-Missing
        ($con.State.Output -join "`n") | Should -Match 'uses format 2, .* reads format 1\. Update the module .*Update-(PSResource|Module) ToolInstall'
        { Update-TICatalog } | Should -Throw '*was not updated*format 2*'
        Get-CatalogVersion | Should -Be $own
    }
    It 'does not download for a likely typo, in a session with nobody there, or when turned off' {
        Set-ProjectCatalog -WithTool
        InModuleScope ToolInstall { Mock Find-TITypoMatch { [pscustomobject]@{ Input = $Name; Suggestion = 'git' } } -ParameterFilter { $Name -eq 'gti' } }
        Use-Console; Invoke-Missing 'gti'
        Use-Console -Interactive $false; Invoke-Missing
        $null = Set-TIConfig -CatalogUpdates Off -Confirm:$false
        Use-Console -Answers 'n'; Invoke-Missing
        (Get-TIConfig).CatalogUpdates | Should -Be 'Off'
        $site.Downloads.Count | Should -Be 0
    }
    It 'obeys machine policy, for the command too' {
        $old = $env:TOOLINSTALL_POLICY_PATH
        $env:TOOLINSTALL_POLICY_PATH = Join-Path $TestDrive 'no-updates.json'
        try {
            '{"ForbidCatalogUpdates":true}' | Set-Content -LiteralPath $env:TOOLINSTALL_POLICY_PATH
            Set-ProjectCatalog -WithTool
            Use-Console -Answers 'n'; Invoke-Missing
            { Update-TICatalog } | Should -Throw '*policy*'
            $site.Downloads.Count | Should -Be 0
        } finally { $env:TOOLINSTALL_POLICY_PATH = $old; $null = InModuleScope ToolInstall { Get-TIEffectiveConfig -Refresh } }
    }
    It 'carries on when the download fails, and does not try again at once' {
        $tries = [System.Collections.Generic.List[int]]::new()
        Set-Download { $tries.Add(1); throw 'offline' }.GetNewClosure()
        Use-Console -Answers 'n', 'n'
        Invoke-Missing; Invoke-Missing
        $tries.Count | Should -Be 1
        @($con.State.Prompts | Where-Object { $_ -match 'Search for an installer' }).Count | Should -Be 2
    }
    It 'updates from the project by default, and only to something newer' {
        Set-ProjectCatalog -WithTool
        $r = Update-TICatalog
        $r.Updated | Should -BeTrue
        $r.Version | Should -Be '2099.1.1'
        $r.PreviousVersion | Should -Be $own
        $site.Downloads[0] | Should -Be 'https://raw.githubusercontent.com/jpsnover/ToolInstall/main/ToolInstall/Catalog/windows.json'
        (Get-TIRecipe tfbrandnew).id | Should -Be 'tf-brand-new'
        Set-ProjectCatalog -Version '2020.1.1'
        $r = Update-TICatalog
        $r.Updated | Should -BeFalse
        $r.Version | Should -Be '2099.1.1'
    }
    It 'refuses a damaged catalog and keeps the one it has' {
        Set-ProjectCatalog -Damaged
        { Update-TICatalog } | Should -Throw "*'tf-brand-new' is incomplete*"
        Set-Download { param($Uri, $OutFile) [System.IO.File]::WriteAllText($OutFile, '<html>Not found</html>') }
        { Update-TICatalog } | Should -Throw
        Get-CatalogVersion | Should -Be $own
    }
    It 'goes back to its own catalog when a saved one has another format' {
        Set-ProjectCatalog -Schema 2 -WithTool
        [System.IO.File]::WriteAllText((Join-Path $env:TOOLINSTALL_DATA_DIR 'catalog-windows.json'), $site.Json)
        InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
        Get-CatalogVersion | Should -Be $own
    }
    It 'tells Install-Tool users to update, without a prompt' {
        Set-ProjectCatalog -WithTool
        Use-Console
        Install-Tool tf-brand-new -ErrorAction SilentlyContinue -ErrorVariable err
        "$err" | Should -Match 'A newer catalog has it\. Run Update-TICatalog'
        $con.State.Prompts.Count | Should -Be 0
    }
}

Describe 'Tool updates' {
    BeforeAll {
        # A PC with jq (winget), prettier (npm) and black (uv) recorded, and gh there but not from ToolInstall.
        $script:pc = [pscustomobject]@{ Versions = @{}; Latest = @{}; Calls = [System.Collections.Generic.List[string]]::new(); Broken = @(); FailWith = 0; NoChange = $false }
        $world = $pc
        $script:updateRunner = {
            param($FilePath, $Arguments)
            $line = @($Arguments) -join ' '
            $exe = [System.IO.Path]::GetFileNameWithoutExtension($FilePath)
            $world.Calls.Add("$exe $line")
            $say = { param($out, $code = 0, $err = '') [pscustomobject]@{ ExitCode = $code; StdOut = $out; StdErr = $err; Elevated = $false } }
            $old = { param($m) @($world.Versions.Keys | Where-Object { $_ -like "$m|*" -and $world.Versions[$_] -ne $world.Latest[$_] } | Sort-Object) }
            if ($exe -in $world.Broken) { return (& $say '' 1 'no network') }
            if ($line -eq 'upgrade --accept-source-agreements') {
                $rows = foreach ($k in (& $old 'winget')) { "Some Name 1.0   $($k.Split('|')[1])   $($world.Versions[$k])   $($world.Latest[$k])   winget" }
                return (& $say ("Naam   Id   Versie   Beschikbaar   Bron`r`n-----------`r`n$($rows -join "`r`n")`r`nOther App   Vendor.Other   1.0   2.0   winget`r`n2 upgrades`r`n"))
            }
            if ($line -eq 'outdated -g --json') {
                $h = [ordered]@{ 'someone-else' = @{ current = '1.0.0'; latest = '2.0.0' } }
                foreach ($k in (& $old 'npm')) { $h[$k.Split('|')[1]] = @{ current = $world.Versions[$k]; wanted = $world.Versions[$k]; latest = $world.Latest[$k] } }
                return (& $say ($h | ConvertTo-Json) 1)
            }
            if ($line -eq 'tool list --outdated') {
                return (& $say (@(foreach ($k in (& $old 'uv')) { "$($k.Split('|')[1]) v$($world.Versions[$k]) [latest: $($world.Latest[$k])]`n- x" }) -join "`n"))
            }
            $key = @($world.Versions.Keys | Where-Object { $line -match [regex]::Escape($_.Split('|')[1]) })[0]
            if ($key) {
                if ($world.FailWith) { return (& $say 'Installer failed' $world.FailWith) }
                if (-not $world.NoChange) { $world.Versions[$key] = $world.Latest[$key] }
            }
            & $say 'done'
        }.GetNewClosure()
        function Use-Pc([string[]]$Answers = @(), [bool]$Interactive = $true) {
            $script:con = New-FakeConsole -Answers $Answers -Interactive $Interactive
            InModuleScope ToolInstall -Parameters @{ C = $con; R = $updateRunner } {
                $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R
                $script:InstallPassthroughOverride = $false
            }
        }
    }
    BeforeEach {
        $null = Set-TIConfig -Reset -Confirm:$false
        $pc.Versions = @{ 'winget|jqlang.jq' = '1.7.1'; 'npm|prettier' = '3.0.0'; 'uv|black' = '24.1.0'; 'winget|GitHub.cli' = '2.40.0' }
        $pc.Latest = @{ 'winget|jqlang.jq' = '1.8.1'; 'npm|prettier' = '4.0.1'; 'uv|black' = '24.1.0'; 'winget|GitHub.cli' = '2.80.0' }
        $pc.Calls.Clear(); $pc.Broken = @(); $pc.FailWith = 0; $pc.NoChange = $false
        $script:bin = Join-Path $TestDrive 'updates-bin'
        $null = New-Item -ItemType Directory -Path $bin -Force
        foreach ($c in 'jq', 'prettier', 'black', 'gh') { Set-Content -LiteralPath (Join-Path $bin "$c.cmd") -Value "@echo $c 1.0" }
        InModuleScope ToolInstall {
            $learned = Join-Path (Get-TIDataDir) 'learned.json'
            if (Test-Path -LiteralPath $learned) { Remove-Item -LiteralPath $learned -Force }
            $state = Get-TIUpdateStatePath
            if (Test-Path -LiteralPath $state) { Remove-Item -LiteralPath $state -Force }
            Initialize-TICatalogIndex -Force
            foreach ($id in 'jq', 'prettier', 'black') {
                $tool = $script:ToolIdIndex[$id]
                $null = Add-TIObservation -Tool $tool -Recipe @($tool.recipes)[0] -Result ok -Scope CurrentUser
            }
        }
        $folder = $bin
        $here = { param($c, $t) $p = Join-Path $folder "$c.cmd"; if (Test-Path -LiteralPath $p) { $p } }.GetNewClosure()
        InModuleScope ToolInstall -Parameters @{ H = $here } { $script:InstalledCommandOverride = $H }
        Use-Pc
    }
    AfterAll {
        InModuleScope ToolInstall {
            $script:ConsoleAdapter = $null; $script:ProcessRunnerOverride = $null; $script:InstallPassthroughOverride = $null; $script:InstalledCommandOverride = $null
            Remove-Item -LiteralPath (Join-Path (Get-TIDataDir) 'learned.json'), (Get-TIUpdateStatePath) -Force -ErrorAction SilentlyContinue
            Initialize-TICatalogIndex -Force
        }
        $null = Set-TIConfig -Reset -Confirm:$false
        Block-TIIssueTraffic
    }

    It 'lists updates only for what ToolInstall installed, and with -All for other catalog tools' {
        $u = @(Get-TIUpdate)
        $u.Id | Should -Be 'jq', 'prettier'
        $u[0].Current | Should -Be '1.7.1'
        $u[0].Available | Should -Be '1.8.1'
        $u[0].Major | Should -BeFalse
        $u[1].Note | Should -Be 'major version'
        $all = @(Get-TIUpdate -All)
        $all.Id | Should -Contain 'gh'
        ($all | Where-Object Id -eq 'gh').Note | Should -Be 'not installed by ToolInstall'
        ($all | Where-Object Id -eq 'jq').InstalledByToolInstall | Should -BeTrue
        (Get-TIUpdate gh).Id | Should -Be 'gh'
        $pc.Calls | Where-Object { $_ -match 'install|upgrade --id' } | Should -BeNullOrEmpty
    }
    It 'asks once, updates with the right package manager, and checks the version afterwards' {
        Use-Pc -Answers 'y'
        $r = @(Update-Tool)
        $con.State.Prompts.Count | Should -Be 1
        ($con.State.Output -join "`n") | Should -Match '1\.7\.1 -> 1\.8\.1'
        $r.Id | Should -Be 'jq', 'prettier'
        $r.Status | Should -Be 'Updated', 'Updated'
        ($pc.Calls -join "`n") | Should -Match 'winget upgrade --id jqlang\.jq --exact --source winget --accept-package-agreements'
        ($pc.Calls -join "`n") | Should -Match 'npm install -g prettier@latest'
        @(Get-TIUpdate).Count | Should -Be 0
        (Get-TIHistory -Command jq -Last 1).decision | Should -Be 'Update'
    }
    It 'changes nothing on no, on -WhatIf, or when nobody can answer' {
        Use-Pc -Answers 'n'
        Update-Tool | Should -BeNullOrEmpty
        Update-Tool -WhatIf | Should -BeNullOrEmpty
        Use-Pc -Interactive $false
        { Update-Tool } | Should -Throw '*-Force*'
        $pc.Versions['winget|jqlang.jq'] | Should -Be '1.7.1'
        (Update-Tool jq -Force).Status | Should -Be 'Updated'
        $pc.Versions['npm|prettier'] | Should -Be '3.0.0'
    }
    It 'says so when the version did not change, when an update fails, and when the tool breaks' {
        $pc.NoChange = $true
        $r = Update-Tool jq -Force -WarningAction SilentlyContinue
        $r.Status | Should -Be 'Unchanged'
        $r.Message | Should -Match 'still reports version 1\.7\.1'
        $pc.NoChange = $false; $pc.FailWith = -1978334975
        $r = Update-Tool jq -Force -WarningAction SilentlyContinue
        $r.Status | Should -Be 'Failed'
        $r.Message | Should -Match 'in use'
        $pc.FailWith = -1978335224; $pc.Calls.Clear()
        (Update-Tool jq -Force -WarningAction SilentlyContinue).Status | Should -Be 'Failed'
        @($pc.Calls | Where-Object { $_ -match 'upgrade --id jqlang' }).Count | Should -Be 2
        $pc.FailWith = 0
        Remove-Item -LiteralPath (Join-Path $bin 'jq.cmd')
        InModuleScope ToolInstall { Mock Find-TIBinary { $null } }
        $r = Update-Tool jq -Force -WarningAction SilentlyContinue
        $r.Status | Should -Be 'Failed'
        $r.Message | Should -Match 'did not pass its check'
        InModuleScope ToolInstall { @((Get-TILearnedCatalogObject).tools.observations | Where-Object result -eq 'failed').Count } | Should -Be 0
    }
    It 'warns when a package manager cannot answer, and still uses the others' {
        $pc.Broken = @('npm')
        $u = @(Get-TIUpdate -WarningVariable w -WarningAction SilentlyContinue)
        $u.Id | Should -Be 'jq'
        "$w" | Should -Match '(?s)updates with npm.*Exit code 1: no network'
    }
    It 'skips tools on hold until the hold ends' {
        Update-Tool -Hold prettier, jq
        (Get-TIConfig).HeldTools | Should -Be 'jq', 'prettier'
        @(Get-TIUpdate | Where-Object Held).Count | Should -Be 2
        Update-Tool jq -Force | Should -BeNullOrEmpty
        $pc.Versions['winget|jqlang.jq'] | Should -Be '1.7.1'
        Update-Tool -Unhold jq
        (Update-Tool -Force).Id | Should -Be 'jq'
        (Get-TIConfig).HeldTools | Should -Be 'prettier'
    }
    It 'updates only what comes down the pipeline, and nothing when that is empty' {
        (Get-TIUpdate jq | Update-Tool -Force).Id | Should -Be 'jq'
        Get-TIUpdate jq | Update-Tool -Force | Should -BeNullOrEmpty
        $pc.Versions['npm|prettier'] | Should -Be '3.0.0'
        Update-Tool no-such-tool -ErrorAction SilentlyContinue -ErrorVariable err | Should -BeNullOrEmpty
        "$err" | Should -Match "no catalog tool with the id 'no-such-tool'"
    }
    It 'does not update the program that runs this window' {
        $made = InModuleScope ToolInstall {
            $old = $env:WT_SESSION
            try {
                $env:WT_SESSION = 'x'
                Get-TIUpdateBlocker -Update ([pscustomobject]@{ Package = 'Microsoft.WindowsTerminal' })
                $env:WT_SESSION = $null
                [string](Get-TIUpdateBlocker -Update ([pscustomobject]@{ Package = 'Microsoft.WindowsTerminal' }))
                [string](Get-TIUpdateBlocker -Update ([pscustomobject]@{ Package = 'Microsoft.PowerShell' }))
            } finally { $env:WT_SESSION = $old }
        }
        $made[0] | Should -Match 'Windows Terminal'
        $made[1] | Should -BeNullOrEmpty
        [bool]$made[2] | Should -Be ($PSVersionTable.PSVersion.Major -ge 6)
    }
    It 'obeys machine policy' {
        $old = $env:TOOLINSTALL_POLICY_PATH
        $env:TOOLINSTALL_POLICY_PATH = Join-Path $TestDrive 'updates-policy.json'
        try {
            '{"AllowedMechanisms":["winget","npm"],"DenyCommands":["jq"],"ForbidUpdateNotices":true}' | Set-Content -LiteralPath $env:TOOLINSTALL_POLICY_PATH
            @(Get-TIUpdate).Id | Should -Be 'prettier'
            @($pc.Calls | Where-Object { $_ -like 'uv*' }).Count | Should -Be 0
            (Get-TIConfig).UpdateNotices | Should -Be 'Off'
        } finally { $env:TOOLINSTALL_POLICY_PATH = $old; $null = InModuleScope ToolInstall { Get-TIEffectiveConfig -Refresh } }
    }
    It 'reads .NET tools, and an npm that has no global folder' {
        $r = InModuleScope ToolInstall {
            Mock Get-TINuGetVersions { '1.0.0', '1.1.0', '1.2.0', '2.0.0-beta' }
            $script:ProcessRunnerOverride = { [pscustomobject]@{ ExitCode = 0; StdOut = "Package Id   Version   Commands`r`n-----`r`nmy.tool   1.0.0   mt`r`nother   1.0.0   o`r`n"; StdErr = '' } }
            (Get-TIManagerUpdates -Mechanism dotnet-tool -Packages 'My.Tool')['my.tool'].Available
            $script:ProcessRunnerOverride = { [pscustomobject]@{ ExitCode = 1; StdOut = '{"error":{"code":"ENOENT","summary":"x"}}'; StdErr = 'npm error code ENOENT' } }
            (Get-TIManagerUpdates -Mechanism npm -Packages 'prettier').Count
        }
        $r | Should -Be '1.2.0', 0
    }
    It 'checks once a week in the background, and shows the result once' {
        InModuleScope ToolInstall {
            Mock Test-TICommandLineSession { $false }
            $p = (Get-TIPlatformInfo).PSObject.Copy(); $p.IsElevated = $false
            Mock Get-TIPlatformInfo { $p }.GetNewClosure()
            $script:started = 0
            $script:UpdateCheckOverride = { $script:started++; Save-TIUpdateCheck }
            Show-TIUpdateNotice
            $script:started | Should -Be 1
        }
        $con.State.Output.Count | Should -Be 0
        InModuleScope ToolInstall {
            Mock Test-TICommandLineSession { $false }
            Show-TIUpdateNotice; Show-TIUpdateNotice
            $script:started | Should -Be 1
        }
        $con.State.Output.Count | Should -Be 1
        $con.State.Output[0] | Should -Be 'ToolInstall: 2 tools have updates: jq, prettier. Run Get-TIUpdate to see, or Update-Tool to update.'
    }
    It 'starts no check when it is off, in a script, as administrator, or with nothing installed' {
        InModuleScope ToolInstall {
            $script:started = 0
            $script:UpdateCheckOverride = { $script:started++ }
            Mock Test-TICommandLineSession { $true }
            Show-TIUpdateNotice
            Mock Test-TICommandLineSession { $false }
            $p = (Get-TIPlatformInfo).PSObject.Copy(); $p.IsElevated = $true
            Mock Get-TIPlatformInfo { $p }.GetNewClosure()
            Show-TIUpdateNotice
            $p.IsElevated = $false
            $null = Set-TIConfig -UpdateNotices Off -Confirm:$false
            Show-TIUpdateNotice
            $null = Set-TIConfig -UpdateNotices Weekly -Confirm:$false
            Mock Get-TIRecordedInstalls { }
            Show-TIUpdateNotice
            $script:started | Should -Be 0
            Test-TICommandLineSession -Arguments 'pwsh.exe', '-NoLogo' | Should -BeFalse
        }
    }
    It 'tells a window for typing from one that runs a script' {
        InModuleScope ToolInstall {
            Test-TICommandLineSession -Arguments 'pwsh.exe' | Should -BeFalse
            Test-TICommandLineSession -Arguments 'pwsh.exe', '-NoExit', '-Command', 'x' | Should -BeFalse
            Test-TICommandLineSession -Arguments 'pwsh.exe', '-Command', 'x' | Should -BeTrue
            Test-TICommandLineSession -Arguments 'powershell.exe', '-File', 'a.ps1' | Should -BeTrue
        }
    }
}

Describe 'Command help' {
    BeforeDiscovery {
        $commands = @(Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'ToolInstall\Public') -Filter *.ps1 | ForEach-Object { @{ Name = $_.BaseName } })
    }
    It 'describes <Name>, all its parameters, and gives examples that match them' -ForEach $commands {
        $command = Get-Command $Name -Module ToolInstall
        $help = Get-Help $Name -Full
        $help.Synopsis | Should -Not -Match "^\s*$Name"   # what PowerShell shows when there is none
        ($help.description.Text -join '') | Should -Not -BeNullOrEmpty
        foreach ($p in @($command.Parameters.Keys | Where-Object { $_ -notin [System.Management.Automation.Cmdlet]::CommonParameters })) {
            $text = @($help.parameters.parameter | Where-Object { $_.name -eq $p } | ForEach-Object { $_.description.Text }) -join ''
            $text | Should -Not -BeNullOrEmpty -Because "-$p needs a description"
        }
        $examples = @($help.examples.example)
        $examples.Count | Should -BeGreaterThan 0
        $source = [System.IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) "ToolInstall\Public\$Name.ps1")) -replace "`r", ''
        foreach ($m in [regex]::Matches($source, '(?ms)^    \.EXAMPLE\n(.+?)\n(?:\n(.+?))(?=^    \.|^    #>)')) {
            $m.Groups[2].Value.Trim() | Should -Not -BeNullOrEmpty -Because "each example says what it does"
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($m.Groups[1].Value, [ref]$null, [ref]$errors)
            $errors.Count | Should -Be 0 -Because $m.Groups[1].Value
            foreach ($call in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $used = Get-Command $call.GetCommandName() -Module ToolInstall -ErrorAction SilentlyContinue
                if ($null -eq $used) { continue }
                foreach ($a in @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] })) {
                    $a.ParameterName | Should -BeIn @($used.Parameters.Keys) -Because $call.Extent.Text
                }
            }
        }
    }
    It 'names only real tools in the examples for Install-Tool' {
        $ids = InModuleScope ToolInstall { @($script:ToolIdIndex.Keys) + @($script:CommandIndex.Keys) }
        foreach ($id in 'ripgrep', 'jq', 'gh', 'rg', 'node') { $id | Should -BeIn $ids }
    }
    It 'is right about -Query: no case, and several words are a phrase' {
        @(Find-TIRecipe kube).id | Should -Contain 'kubectl'
        @(Find-TIRecipe KUBE).Count | Should -Be @(Find-TIRecipe kube).Count

        @(Find-TIRecipe 'azure cli').id | Should -Contain 'azure-cli'
        @(Find-TIRecipe 'cli azure').Count | Should -Be 0
        @(Find-TIRecipe rg)[0].id | Should -Be 'ripgrep'
    }
    It 'supports the wildcards of PowerShell in -Query' {
        $fields = { param($t) @($t.commands) + $t.id + $t.name + $t.category + $t.notes + @($t.recipes.package) }
        foreach ($q in 'kube*', '*ctl', 'KUBE*', '[kh]*ctl', 'jq?', '?q', 'BurntSushi.*', '*azure*cli*') {
            $want = @(Get-TIRecipe | Where-Object { @((& $fields $_) -like $q).Count -gt 0 } | ForEach-Object id | Sort-Object)
            @(Find-TIRecipe -Query $q | ForEach-Object id | Sort-Object) -join ' ' | Should -BeExactly ($want -join ' ') -Because $q
        }
        @(Find-TIRecipe 'kube*').id | Should -Contain 'kubectl'
        @(Find-TIRecipe '*ctl').id | Should -Not -Contain 'kubectx'
        @(Find-TIRecipe '*kube*').Count | Should -Be @(Find-TIRecipe kube).Count
        @(Find-TIRecipe '*').Count | Should -Be @(Get-TIRecipe).Count
        @(Find-TIRecipe 'zz*zz').Count | Should -Be 0
    }
    It 'reports no error when Select-Object -First stops a command early' {
        $Error.Clear()
        (Find-TIRecipe 'kube*' | Select-Object -First 1).id | Should -Not -BeNullOrEmpty
        $Error.Count | Should -Be 0
        # The same in every other command that passes on its errors this way.
        $public = Join-Path (Split-Path -Parent $PSScriptRoot) 'ToolInstall/Public'
        $traps = @(Get-ChildItem $public -Filter *.ps1 | Select-String -Pattern '^\s*trap\b')
        $traps.Count | Should -BeGreaterThan 10
        foreach ($t in $traps) { $t.Line | Should -Match 'PipelineStoppedException\]\) \{ return \}' -Because $t.Filename }
    }
    It 'says what is wrong with a wildcard pattern that is not valid' {
        { Find-TIRecipe '[abc' } | Should -Throw '*not a valid wildcard pattern*'
    }
    It 'searches only the catalog for a pattern, and says so' {
        InModuleScope ToolInstall {
            Mock Invoke-TIIndexResolver { throw 'must not be asked' }
            $found = @(Find-TIRecipe 'kube*' -IncludeIndex -WarningVariable w -WarningAction SilentlyContinue 3>$null 6>$null)
            $found.id | Should -Contain 'kubectl'
            Should -Invoke Invoke-TIIndexResolver -Times 0 -Exactly
        }
    }
}

Describe 'The script that adds winget' {
    BeforeAll {
        # Runs the real script in a child PowerShell, with stand-ins for everything that would change the machine.
        function Invoke-Bootstrap([string]$Repair, [string]$Register) {
            $home2 = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory -Path (Join-Path $home2 'Microsoft\WindowsApps') -Force
            $script = InModuleScope ToolInstall { Get-TIWingetBootstrapScript }
            $fakes = @"
`$env:LOCALAPPDATA = '$home2'
function New-Alias2 { Set-Content -LiteralPath (Join-Path `$env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe') -Value x }
function Get-Module { [pscustomobject]@{ ModuleBase = "`$env:ProgramFiles\x"; Version = [version]'1.0' } }
function Import-Module { }
function Start-Sleep { }
function Repair-WinGetPackageManager { param([switch]`$AllUsers, [switch]`$Latest) $Repair }
function Add-AppxPackage { param([switch]`$RegisterByFamilyName, `$MainPackage) $Register }
"@
            $file = Join-Path $home2 'run.ps1'; Set-Content -LiteralPath $file -Value ($fakes + "`n" + $script)
            $exe = InModuleScope ToolInstall { Get-TIHostPath }
            InModuleScope ToolInstall -Parameters @{ E = $exe; F = $file } { Invoke-TIProcess -FilePath $E -Arguments @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $F) }
        }
    }
    It 'asks for the latest winget when the matching release is not on GitHub' {
        $r = Invoke-Bootstrap -Repair 'if (-not $Latest) { throw "Not Found" }; New-Alias2' -Register 'throw "not needed"'
        $r.ExitCode | Should -Be 0 -Because $r.StdErr
        $r.StdOut | Should -Match 'first attempt failed: Not Found'
    }
    It 'registers the copy on the machine when both attempts fail' {
        (Invoke-Bootstrap -Repair 'throw "offline"' -Register 'New-Alias2').ExitCode | Should -Be 0
    }
    It 'gives the reason when nothing works' {
        $r = Invoke-Bootstrap -Repair 'throw "offline"' -Register 'throw "no package"'
        $r.ExitCode | Should -Be 1
        $r.StdErr | Should -Match 'offline'
    }
}

Describe 'Architecture of what was installed' {
    It 'accepts an ARM64 uv launcher, but not an ARM64 binary from winget' {
        InModuleScope ToolInstall {
            $arm = (Get-TIPlatformInfo).PSObject.Copy(); $arm.NativeArch = 'arm64'
            Mock Get-TIBinaryArchitecture { [pscustomobject]@{ Architecture = 'arm64'; Architectures = @('arm64'); Runtime = $null } }
            $exe = Join-Path $TestDrive 'fab.exe'; Set-Content -LiteralPath $exe -Value 'x'
            foreach ($case in @(@('uv', $true), @('winget', $false))) {
                $tool = [pscustomobject]@{ verify = [pscustomobject]@{ type = 'exists' }; recipes = @([pscustomobject]@{ mechanism = $case[0] }) }
                (Invoke-TIVerifyCommand -Tool $tool -BinaryPath $exe -PlannedArch x64 -Platform $arm).Passed | Should -Be $case[1] -Because $case[0]
            }
        }
    }
    It 'accepts a 64-bit program from a 32-bit winget installer, but not one that the PC cannot run' {
        InModuleScope ToolInstall {
            $exe = Join-Path $TestDrive 'smartctl.exe'; Set-Content -LiteralPath $exe -Value 'x'
            $tool = [pscustomobject]@{ verify = [pscustomobject]@{ type = 'exists' }; recipes = @([pscustomobject]@{ mechanism = 'winget' }) }
            # processor, planned, landed, right
            foreach ($case in @(@('x64', 'x86', 'x64', $true), @('arm64', 'x86', 'x64', $true), @('x64', 'x86', 'x86', $true), @('x64', 'x86', 'arm64', $false), @('x64', 'x64', 'x86', $false))) {
                $pc = (Get-TIPlatformInfo).PSObject.Copy(); $pc.NativeArch = $case[0]; $script:landed = $case[2]
                Mock Get-TIBinaryArchitecture { [pscustomobject]@{ Architecture = $script:landed; Architectures = @($script:landed); Runtime = $null } }
                (Invoke-TIVerifyCommand -Tool $tool -BinaryPath $exe -PlannedArch $case[1] -Platform $pc).Passed | Should -Be $case[3] -Because ($case -join ' ')
            }
        }
    }
    It 'uninstalls with winget without asking anything' {
        InModuleScope ToolInstall {
            Mock Resolve-TIMechanismExecutable { 'winget' }
            $a = (Get-TIUninstallCommandSpec -Recipe (Get-TIRecipe -Id smartmontools).recipes[0]).Arguments
            foreach ($x in '--silent', '--accept-source-agreements', '--disable-interactivity') { $a | Should -Contain $x }
        }
    }
    It 'asks uv for x64 Python on ARM64 and not on x64' {
        InModuleScope ToolInstall {
            $recipe = (Get-TIRecipe -Command fab).recipes[0]
            $arm = (Get-TIPlatformInfo).PSObject.Copy(); $arm.NativeArch = 'arm64'
            $x64 = (Get-TIPlatformInfo).PSObject.Copy(); $x64.NativeArch = 'x64'
            Mock Resolve-TIMechanismExecutable { 'uv' }
            ((Get-TIInstallCommandSpec -Recipe $recipe -Scope CurrentUser -Arch x64 -Platform $arm).Arguments -join ' ') | Should -Be 'tool install --python cpython-3.13-windows-x86_64-none ms-fabric-cli'
            ((Get-TIInstallCommandSpec -Recipe $recipe -Scope CurrentUser -Arch x64 -Platform $x64).Arguments -join ' ') | Should -Be 'tool install ms-fabric-cli'
        }
    }
}

Describe 'Microsoft MXC executables' {
    BeforeAll {
        # An npm global folder outside %APPDATA%\npm, with both architectures side by side as in the real package.
        $script:prefix = Join-Path $TestDrive 'npm-global'
        foreach ($a in 'x64', 'arm64') {
            $d = Join-Path $prefix "node_modules\@microsoft\mxc-sdk\bin\$a"
            New-Item -ItemType Directory -Path $d -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $d 'wxc-exec.exe') -Value $a
        }
    }
    It 'maps <Cmd> to the npm package' -ForEach @(
        @{ Cmd = 'wxc-exec' }, @{ Cmd = 'mxc-diagnostic-console' }, @{ Cmd = 'wxc-windows-sandbox-daemon' },
        @{ Cmd = 'wxc-windows-sandbox-guest' }, @{ Cmd = 'wxc-wslc-daemon' }, @{ Cmd = 'wxc-test-proxy' }
    ) {
        $t = Get-TIRecipe -Command $Cmd
        $t.id | Should -Be 'mxc'
        $t.recipes[0].package | Should -Be '@microsoft/mxc-sdk'
    }
    It 'finds the <Arch> build in a custom npm folder' -ForEach @(@{ Arch = 'x64' }, @{ Arch = 'arm64' }) {
        InModuleScope ToolInstall -Parameters @{ A = $Arch; P = $prefix } {
            $arch = $A; $prefix = $P
            $recipe = (Get-TIRecipe -Command wxc-exec).recipes[0]
            Mock Get-TIPlatformInfo { [pscustomobject]@{ NativeArch = $arch } }
            Mock Invoke-TIExternalProbe { $prefix }
            $found = Find-TIBinary -CommandName 'wxc-exec' -Recipe $recipe
            $found.Path | Should -Be (Join-Path $prefix "node_modules\@microsoft\mxc-sdk\bin\$arch\wxc-exec.exe")
        }
    }
}

Describe 'Handler candidate filter' {
    It 'rejects <Name>' -ForEach @(
        @{ Name = 'get-git' }, @{ Name = './tool' }, @{ Name = 'C:\x\tool' }, @{ Name = '/usr/bin/tool' },
        @{ Name = 'Get-Thing' }, @{ Name = 'Invoke-Widget' }, @{ Name = '' }
    ) {
        InModuleScope ToolInstall -Parameters @{ N = $Name } { Test-TICandidate -Name $N | Should -BeFalse }
    }
    It 'accepts plain names and strips .exe' {
        InModuleScope ToolInstall {
            Test-TICandidate -Name 'rg' | Should -BeTrue
            Test-TICandidate -Name 'rg.exe' | Should -BeTrue
            Normalize-TICommandName 'rg.exe' | Should -Be 'rg'
        }
    }
    It 'faults on Runspace origin only by default' {
        InModuleScope ToolInstall {
            Test-TICandidate -Name 'rg' -Origin Internal | Should -BeFalse
            Test-TICandidate -Name 'rg' -Origin Runspace | Should -BeTrue
        }
    }
    It 'honours NeverFault' {
        Set-TIConfig -AddNeverFault 'zzneverme' -Confirm:$false
        InModuleScope ToolInstall { Test-TICandidate -Name 'zzneverme' | Should -BeFalse }
        Set-TIConfig -RemoveNeverFault 'zzneverme' -Confirm:$false
    }
    It 'rejects a name already in flight (loop protection)' {
        InModuleScope ToolInstall {
            $script:InFlightStack.Push('loopy')
            try { Test-TICandidate -Name 'loopy' | Should -BeFalse } finally { $null = $script:InFlightStack.Pop() }
        }
    }
}

Describe 'Typo detection' {
    It 'treats <In> as a typo of <Want>' -ForEach @(@{ In = 'gti'; Want = 'git' }, @{ In = 'pythno'; Want = 'python' }) {
        InModuleScope ToolInstall -Parameters @{ I = $In; W = $Want } {
            (Find-TITypoMatch -Name $I -ExistingCommands @($W, 'ls')).Suggestion | Should -Be $W
        }
    }
    It 'never treats a catalog command as a typo' {
        InModuleScope ToolInstall { Find-TITypoMatch -Name 'tsc' -ExistingCommands @('sc') | Should -BeNullOrEmpty }
    }
}

Describe 'Platform fit' {
    It 'prefers arm64, then x64 emulated, then x86 on Windows ARM64' {
        InModuleScope ToolInstall {
            $p = [pscustomobject]@{ OS = 'windows'; NativeArch = 'arm64'; RosettaInstalled = $false }
            $prefs = @(Get-TIArchPreference -Platform $p)
            $prefs.Arch | Should -Be @('arm64', 'x64', 'x86')
            $prefs[1].Emulated | Should -BeTrue
        }
    }
    It 'prefers x64 then x86 on Windows x64, exact on Linux' {
        InModuleScope ToolInstall {
            @(Get-TIArchPreference -Platform ([pscustomobject]@{ OS = 'windows'; NativeArch = 'x64' })).Arch | Should -Be @('x64', 'x86')
            @(Get-TIArchPreference -Platform ([pscustomobject]@{ OS = 'linux'; NativeArch = 'x64' })).Arch | Should -Be @('x64')
        }
    }
    It 'reads the PE machine of the running pwsh' {
        InModuleScope ToolInstall {
            $exe = (Get-Process -Id $PID).Path
            (Get-TIBinaryArchitecture -Path $exe).Architecture | Should -BeIn @('x64', 'arm64', 'x86')
        }
    }
    It 'reports the OS architecture, not the process architecture' {
        InModuleScope ToolInstall {
            (Get-TIPlatformInfo).NativeArch | Should -Be (Confirm-TINativeArch).NativeArch
            $machine = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment').PROCESSOR_ARCHITECTURE
            (Get-TIPlatformInfo -Refresh).NativeArch | Should -Be @{ AMD64 = 'x64'; ARM64 = 'arm64'; x86 = 'x86' }[$machine]
        }
    }
    It 'says which Windows a tool needs when this one is too old: <Command> on <Build>' -ForEach @(
        @{ Command = 'zed'; Build = '10.0.17763.0'; Text = 'Zed needs Windows 10 version 1903 (build 18362) or later. This PC has Windows build 17763.' }
        @{ Command = 'wxc-exec'; Build = '10.0.22631.0'; Text = 'needs Windows 11 version 24H2 (build 26100) or later. This PC has Windows build 22631.' }
        @{ Command = 'zed'; Build = '10.0.18362.0'; Text = $null }
        @{ Command = 'jq'; Build = '10.0.17763.0'; Text = $null }
    ) {
        $plan = InModuleScope ToolInstall -Parameters @{ C = $Command; B = $Build } {
            $script:InstalledCommandOverride = { param($c, $t) if ($c -in 'winget', 'node') { $c } }
            try {
                $p = (Get-TIPlatformInfo).PSObject.Copy(); $p.OSVersion = $B
                $made = New-TIPlan -Commands $C -Scope CurrentUser -Platform $p -SkipNetwork
                if ($made.ScopeFallback) { $made = New-TIPlan -Commands $C -Scope AllUsers -Platform $p -SkipNetwork }
                $made
            } finally { $script:InstalledCommandOverride = $null }
        }
        if ($Text) {
            $plan.CanProceed | Should -BeFalse
            $plan.Reason | Should -BeLike "*$Text"
            $plan.FailureNote | Should -Be $plan.Reason   # shown at the prompt too
        } else { $plan.CanProceed | Should -BeTrue -Because $plan.Reason }
    }
    It 'does not offer Docker Desktop on Windows Server, and says why' {
        $made = InModuleScope ToolInstall {
            $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { $c } }
            try {
                foreach ($type in 'client', 'server', $null) {
                    $p = (Get-TIPlatformInfo).PSObject.Copy(); $p.OSVersion = '10.0.26100.0'; $p.WindowsType = $type
                    foreach ($cmd in 'docker', 'docker-compose') {
                        $plan = New-TIPlan -Commands $cmd -Scope AllUsers -Platform $p -SkipNetwork
                        if ($plan.ScopeFallback) { $plan = New-TIPlan -Commands $cmd -Scope CurrentUser -Platform $p -SkipNetwork }
                        $ids = @(@($plan.Steps | ForEach-Object { $_.ToolId }) + @($plan.AmbiguousChoices.Values | ForEach-Object { $_ } | ForEach-Object { $_.Tool.id }))
                        [pscustomobject]@{ Key = "$type $cmd".Trim(); Ids = $ids; Plan = $plan }
                    }
                }
                $p = (Get-TIPlatformInfo).PSObject.Copy(); $p.OSVersion = '10.0.26100.0'; $p.WindowsType = 'server'
                [pscustomobject]@{ Key = 'by id'; Ids = @(); Plan = (New-TIPlan -Commands 'docker' -ToolId 'docker-desktop' -Scope AllUsers -Platform $p -SkipNetwork) }
            } finally { $script:InstalledCommandOverride = $null }
        }
        $get = { param($k) $made | Where-Object Key -eq $k }
        foreach ($k in 'client docker-compose', 'docker-compose') { (& $get $k).Ids | Should -Contain 'docker-desktop' -Because $k }
        $server = & $get 'server docker'
        $server.Ids | Should -Contain 'docker-cli'
        $server.Ids | Should -Not -Contain 'docker-desktop'
        ($server.Plan.Warnings -join ' ') | Should -Match 'Docker Desktop does not support Windows Server\..*needs a Docker engine'
        foreach ($k in 'server docker-compose', 'by id') {
            (& $get $k).Plan.CanProceed | Should -BeFalse -Because $k
            (& $get $k).Plan.FailureNote | Should -Match '^Docker Desktop does not support Windows Server\.' -Because $k
        }
    }
    It 'knows whether this is Windows or Windows Server' {
        $server = (Get-CimInstance Win32_OperatingSystem).ProductType -ne 1
        InModuleScope ToolInstall { (Get-TIPlatformInfo -Refresh).WindowsType } | Should -Be $(if ($server) { 'server' } else { 'client' })
    }
    It 'filters out recipes whose minOS is above this build' {
        InModuleScope ToolInstall {
            $plat = [pscustomobject]@{ OS = 'windows'; OSVersion = '10.0.19045'; NativeArch = 'x64' }
            Test-TIMinOS -MinOS '10.0.22000' -Platform $plat | Should -BeFalse
            Test-TIMinOS -MinOS '10.0.17763' -Platform $plat | Should -BeTrue
        }
    }
}

Describe 'Planning' {
    BeforeEach {
        # A clean machine: nothing but winget, which comes with Windows.
        InModuleScope ToolInstall { $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { 'C:\fake\winget.exe' } } }
    }
    AfterEach {
        InModuleScope ToolInstall { $script:InstalledCommandOverride = $null }
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
    }
    It 'plans tsc on a clean machine as Node.js LTS then TypeScript' {
        $plan = Resolve-TI -Name tsc
        $plan.CanProceed | Should -BeTrue
        $plan.Steps.Package | Should -Be @('OpenJS.NodeJS.LTS', 'typescript')
        $plan.Steps[0].IsDependency | Should -BeTrue
        $plan.Steps[1].DisplayCommand | Should -Match 'install -g typescript'
        ,$plan.RequestedCommands | Should -BeOfType [string[]]
        $plan.RequestedCommands[0] | Should -Be 'tsc'
    }
    It 'skips dependencies that are already installed' {
        InModuleScope ToolInstall { $script:InstalledCommandOverride = { param($c, $t) if ($c -in 'node', 'npm', 'npx', 'winget') { "C:\fake\$c.exe" } } }
        (Resolve-TI -Name tsc).Steps.Package | Should -Be @('typescript')
    }
    It 'adds winget first in an administrator session, unless policy leaves out its source' {
        InModuleScope ToolInstall {
            $script:InstalledCommandOverride = { param($c, $t) $null }
            $was = $script:CachedPlatformInfo.IsElevated
            $script:CachedPlatformInfo.IsElevated = $true
            try {
                (Resolve-TI -Name wt -Scope CurrentUser).Steps.Mechanism | Should -Be @('winget-bootstrap', 'winget')
                (Resolve-TI -Name tsc).Steps.Mechanism | Should -Be @('winget-bootstrap', 'winget', 'npm')
                (Resolve-TI -Name winget).Steps.Mechanism | Should -Be 'winget-bootstrap'
                $cfg = Get-TIEffectiveConfig -Refresh
                $cfg.PolicyAllowedSources = @('winget')
                $plan = New-TIPlan -Commands wt -Scope CurrentUser -Config $cfg
                $plan.CanProceed | Should -BeFalse
                $plan.Reason | Should -Match 'needs winget'
            } finally { $script:CachedPlatformInfo.IsElevated = $was; $null = Get-TIEffectiveConfig -Refresh }
        }
    }
    It 'the script that adds winget parses' {
        InModuleScope ToolInstall {
            $errs = $null
            $null = [System.Management.Automation.Language.Parser]::ParseInput((Get-TIWingetBootstrapScript), [ref]$null, [ref]$errs)
            $errs | Should -BeNullOrEmpty
        }
    }
    It 'stops with a way forward when winget itself is missing' {
        InModuleScope ToolInstall { $script:CachedPlatformInfo.IsElevated = $false; $script:InstalledCommandOverride = { param($c, $t) $null } }
        foreach ($cmd in 'wt', 'tsc', 'winget') {
            $plan = Resolve-TI -Name $cmd
            $plan.CanProceed | Should -BeFalse -Because $cmd
            $plan.FailureNote | Should -Match 'Repair-WinGetPackageManager' -Because $cmd
        }
        (Resolve-TI -Name wt).Reason | Should -Match "^Installing 'wt' needs winget"
    }
    It 'detects dependency cycles' {
        $a = [ordered]@{ id = 'cyc-a'; name = 'A'; commands = @('cyca'); verify = @{ type = 'exists' }; recipes = @(@{ mechanism = 'winget'; package = 'Test.A'; requires = @('cyc-b'); arch = @('any'); scopes = @('CurrentUser') }) }
        $b = [ordered]@{ id = 'cyc-b'; name = 'B'; commands = @('cycb'); verify = @{ type = 'exists' }; recipes = @(@{ mechanism = 'winget'; package = 'Test.B'; requires = @('cyc-a'); arch = @('any'); scopes = @('CurrentUser') }) }
        Set-DemoLearnedCatalog -BinDir 'C:\nowhere' -ExtraTools @($a, $b)
        $plan = Resolve-TI -Name cyca
        $plan.CanProceed | Should -BeFalse
        $plan.Reason | Should -Match 'cycle'
    }
    It 'never widens scope silently' {
        Set-DemoLearnedCatalog -BinDir 'C:\nowhere' -Scopes @('AllUsers')
        $plan = Resolve-TI -Name tfdemo -Scope CurrentUser
        $plan.CanProceed | Should -BeFalse
        $plan.ScopeFallback.AlternateScope | Should -Be 'AllUsers'
    }
    It 'asks the user when several providers fit' {
        $plan = Resolve-TI -Name java -Scope AllUsers
        $plan.IsAmbiguous | Should -BeTrue
        @($plan.AmbiguousChoices['java']).Tool.id | Should -Contain 'temurin'
    }
    It 'filters providers by scope: docker under CurrentUser is only the CLI' {
        $plan = Resolve-TI -Name docker -Scope CurrentUser
        $plan.IsAmbiguous | Should -BeFalse
        $plan.Steps[-1].Package | Should -Be 'Docker.DockerCLI'
    }
    It 'drops a recipe that failed on this platform before' {
        InModuleScope ToolInstall {
            $plat = Get-TIPlatformInfo
            $tool = [pscustomobject]@{ id = 'x'; observations = @([pscustomobject]@{ mechanism = 'winget'; package = 'P'; arch = $plat.NativeArch; osVersion = $plat.OSVersion; scope = 'CurrentUser'; result = 'failed' }); recipes = @() }
            $r = [pscustomobject]@{ mechanism = 'winget'; package = 'P' }
            (Get-TIRecipeObservationStatus -Tool $tool -Recipe $r -Scope CurrentUser -Platform $plat).FailedBefore | Should -BeTrue
        }
    }
    It 'refuses url recipes outside the shipped catalog' {
        $u = [ordered]@{ id = 'urlish'; name = 'U'; commands = @('urlish'); verify = @{ type = 'exists' }; recipes = @(@{ mechanism = 'url'; package = 'https://example.invalid/x.zip'; sha256 = ('0' * 64); arch = @('any'); scopes = @('CurrentUser') }) }
        Set-DemoLearnedCatalog -BinDir 'C:\nowhere' -ExtraTools @($u)
        (Resolve-TI -Name urlish).CanProceed | Should -BeFalse
    }
}

Describe 'Consent' {
    BeforeAll {
        $script:plan = [pscustomobject]@{
            RequestedCommands = @('tfdemo'); EffectiveScope = 'CurrentUser'; NativeArch = 'arm64'; IsAmbiguous = $false
            ScopeFallback = $null; CanProceed = $true; Warnings = @()
            Steps = @([pscustomobject]@{ Order = 1; ToolName = 'TF Demo'; Mechanism = 'winget'; Package = 'Test.TfDemo'; Commands = @('tfdemo'); Scope = 'CurrentUser'; Arch = 'arm64'; Trust = 'Catalog'; ResolverSource = 'Learned'; Untested = $true; Resume = $true; DisplayCommand = 'winget install --id Test.TfDemo' })
        }
        $script:cfgOff = [pscustomobject]@{ AutoConsent = 'Off'; AutoConsentDelaySeconds = 10; AutoConsentTrust = 'Catalog'; Unattended = $false; UnattendedAllowList = @() }
        $script:cfgAuto = [pscustomobject]@{ AutoConsent = 'CurrentUser'; AutoConsentDelaySeconds = 10; AutoConsentTrust = 'Catalog'; Unattended = $false; UnattendedAllowList = @() }
    }
    AfterEach { InModuleScope ToolInstall { $script:ConsoleAdapter = $null } }

    It 'maps <Answer> to <Decision>' -ForEach @(
        @{ Answer = 'y'; Decision = 'Approved' }, @{ Answer = 'n'; Decision = 'Declined' },
        @{ Answer = 'v'; Decision = 'Never' }, @{ Answer = 's'; Decision = 'ChangeScope' }
    ) {
        $c = New-FakeConsole -Answers @($Answer)
        InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfgOff; D = $Decision } {
            $script:ConsoleAdapter = $C
            (Request-TIConsent -Plan $P -Config $Cfg).Decision | Should -Be $D
        }
    }
    It 'shows the exact commands under Details, then asks again' {
        $c = New-FakeConsole -Answers @('d', 'y')
        InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfgOff } {
            $script:ConsoleAdapter = $C
            (Request-TIConsent -Plan $P -Config $Cfg).Approved | Should -BeTrue
            ($C.State.Output -join "`n") | Should -Match 'cmd: winget install --id Test.TfDemo'
            ($C.State.Output -join "`n") | Should -Match 'untested'
        }
    }
    It 'auto-consent proceeds after the window when no key is pressed' {
        $c = New-FakeConsole
        InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            $r = Request-TIConsent -Plan $P -Config $Cfg
            $r.Approved | Should -BeTrue
            $r.ConsentMode | Should -Be 'AutoConsent'
            $C.State.Slept | Should -BeGreaterOrEqual 10000
            $C.State.Flushes | Should -BeGreaterOrEqual 1
            ($C.State.Output -join "`n") | Should -Match 'in 10s'
        }
    }
    It 'a key during the window opens the standard prompt and is never read as an answer' {
        $c = New-FakeConsole -Keys @((New-Key Y 'y')) -Answers @('n')
        InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            $r = Request-TIConsent -Plan $P -Config $Cfg
            $r.Approved | Should -BeFalse
            $r.ConsentMode | Should -Be 'AutoConsentInterrupted'
            $C.State.Prompts.Count | Should -Be 1
        }
    }
    It 'Enter during the window approves at once, as explicit consent' {
        $c = New-FakeConsole -Keys @((New-Key Enter ([char]13)))
        InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            $r = Request-TIConsent -Plan $P -Config $Cfg
            $r.Approved | Should -BeTrue
            $r.ConsentMode | Should -Be 'Explicit'
            $C.State.Slept | Should -BeLessThan 10000
            $C.State.Prompts.Count | Should -Be 0
        }
    }
    It 'Ctrl+C during the window cancels' {
        $c = New-FakeConsole -Keys @((New-Key C ([char]3) $true))
        InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            (Request-TIConsent -Plan $P -Config $Cfg).Decision | Should -Be 'Cancelled'
        }
    }
    It 'an LLM-proposed recipe never proceeds on the timer under Catalog trust' {
        $llmPlan = $plan | ConvertTo-Json -Depth 5 | ConvertFrom-Json
        $llmPlan.Steps[0].Trust = 'Llm'
        $c = New-FakeConsole -Answers @('n')
        InModuleScope ToolInstall -Parameters @{ C = $c; P = $llmPlan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            (Request-TIConsent -Plan $P -Config $Cfg).ConsentMode | Should -Be 'Explicit'
        }
    }
    It 'falls back to the prompt when the host cannot poll for keys' {
        $c = New-FakeConsole -CanPoll $false -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            (Request-TIConsent -Plan $P -Config $Cfg).ConsentMode | Should -Be 'Explicit'
        }
    }
    It 'blocks non-interactive sessions unless unattended allows the command' {
        $c = New-FakeConsole -Interactive $false
        $un = [pscustomobject]@{ AutoConsent = 'Off'; Unattended = $true; UnattendedAllowList = @('tfdemo') }
        InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfgOff; Un = $un } {
            $script:ConsoleAdapter = $C
            (Request-TIConsent -Plan $P -Config $Cfg).Decision | Should -Be 'NonInteractive'
            (Request-TIConsent -Plan $P -Config $Un).ConsentMode | Should -Be 'Unattended'
        }
    }
}

Describe 'Fault path end to end' {
    BeforeEach {
        $script:bin = Join-Path $env:TOOLINSTALL_DATA_DIR ('bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        Set-DemoLearnedCatalog -BinDir $bin
        $script:fake = New-FakeRunner -BinDir $bin
        $script:pathBefore = $env:PATH
        InModuleScope ToolInstall -Parameters @{ R = $fake.Runner } {
            $script:ProcessRunnerOverride = $R
            $script:InstalledCommandOverride = { param($c, $t) $null }
        }
    }
    AfterEach {
        $env:PATH = $pathBefore
        Disable-TI -Confirm:$false
        InModuleScope ToolInstall { $script:ProcessRunnerOverride = $null; $script:InstalledCommandOverride = $null; $script:ConsoleAdapter = $null }
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'config.json') -ErrorAction SilentlyContinue
        InModuleScope ToolInstall { Initialize-TICatalogIndex -Force; $null = Get-TIEffectiveConfig -Refresh }
    }

    It 'installs, verifies, refreshes PATH, records an observation and an audit line' {
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        $r = Invoke-TI -Name tfdemo
        $r.Path | Should -BeLike '*tfdemo.cmd'
        $r.BinArch | Should -Be 'script'
        $r.ToolVersion | Should -Be '1.2.3'
        ($env:PATH -split [IO.Path]::PathSeparator) | Should -Contain $bin
        ($fake.Log | Where-Object { $_.Arguments -contains 'Test.TfDemo' }) | Should -Not -BeNullOrEmpty
        $learned = Get-Content (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json') -Raw | ConvertFrom-Json
        $obs = ($learned.tools | Where-Object id -eq 'tfdemo').observations
        @($obs).Count | Should -Be 1
        $obs[0].result | Should -Be 'ok'
        $obs[0].toolVersion | Should -Be '1.2.3'
        $h = @(Get-TIHistory) | Select-Object -Last 1
        $h.command | Should -Be 'tfdemo'
        $h.result | Should -Be 'Ok'
    }

    It 'blames neither the recipe nor a tool called "the" when the package manager cannot start' {
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c } {
            $script:ConsoleAdapter = $C
            $script:ProcessRunnerOverride = $null
            $real = Invoke-TIProcess -FilePath 'tf-no-such-program.exe'
            $real.NotStarted | Should -BeTrue
            $script:ProcessRunnerOverride = { $real }.GetNewClosure()
        }
        { Invoke-TI -Name tfdemo -WarningVariable w -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        (@(Get-TIHistory) | Select-Object -Last 1).error | Should -Match 'winget could not be started'
        ($c.State.Output -join "`n") | Should -Not -Match 'Did you mean'
        (Resolve-TI -Name tfdemo).CanProceed | Should -BeTrue
    }
    It 'reads a missing tool from an error only when the error names one' {
        InModuleScope ToolInstall {
            Find-TIMissingDependencyFromStderr -StdErr 'The system cannot find the file specified.' | Should -BeNullOrEmpty
            Find-TIMissingDependencyFromStderr -StdErr "could not find 'cmake'" | Should -Be 'cmake'
            Find-TIMissingDependencyFromStderr -StdErr 'unable to find git in PATH' | Should -Be 'git'
        }
    }

    It 'throws CommandNotFoundException when the user declines' {
        $c = New-FakeConsole -Answers @('n')
        InModuleScope ToolInstall -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        { Invoke-TI -Name tfdemo } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        $fake.Log.Count | Should -Be 0
    }

    It 'records a failed install and does not offer the recipe again on this platform' {
        Set-DemoLearnedCatalog -BinDir $bin -Scopes @('CurrentUser')
        $failing = New-FakeRunner -BinDir $bin -InstallExit 1603
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c; R = $failing.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-TI -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        (Resolve-TI -Name tfdemo).CanProceed | Should -BeFalse

        $again = New-FakeConsole
        InModuleScope ToolInstall -Parameters @{ C = $again } { $script:ConsoleAdapter = $C }
        $said = $null
        try { Invoke-TI -Name tfdemo } catch [System.Management.Automation.CommandNotFoundException] { $said = $_.Exception.Message }
        $said | Should -Match "The term 'tfdemo' is not recognized"
        $said | Should -Match '(?s)failed here on .*exit code 1603.*Next steps:.*Install-Tool'
    }

    It 'treats a winget abort as success when the tool was installed and passes its check' {
        $aborted = New-FakeRunner -BinDir $bin -InstallExit -2147467260 -InstallsBeforeExit
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c; R = $aborted.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        $r = Invoke-TI -Name tfdemo -WarningAction SilentlyContinue
        $r.Path | Should -BeLike '*tfdemo.cmd'
        ($env:PATH -split [IO.Path]::PathSeparator) | Should -Contain $bin
        (@(Get-TIHistory) | Select-Object -Last 1).result | Should -Be 'Ok'
    }

    It 'uses a tool winget says is already installed (<Code>), and adds it to PATH' -ForEach @(@{ Code = -1978335189 }, @{ Code = -1978335135 }) {
        $there = New-FakeRunner -BinDir $bin -InstallExit $Code -InstallsBeforeExit
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c; R = $there.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        $r = Invoke-TI -Name tfdemo -WarningVariable w
        $r.Path | Should -BeLike '*tfdemo.cmd'
        $w | Should -BeNullOrEmpty
        ($env:PATH -split [IO.Path]::PathSeparator) | Should -Contain $bin
    }

    It 'still fails a winget abort when the tool is not there' {
        $aborted = New-FakeRunner -BinDir $bin -InstallExit -2147467260
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c; R = $aborted.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-TI -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
    }

    It 'asks winget for a machine install of a portable package in AllUsers scope' {
        InModuleScope ToolInstall {
            $recipe = [pscustomobject]@{ mechanism = 'winget'; package = 'Test.Portable'; source = 'winget'; scopes = @(); installerTypes = @('zip/portable') }
            ((Get-TIInstallCommandSpec -Recipe $recipe -Scope AllUsers -Arch arm64).Arguments -join ' ') | Should -Match '--scope machine'
            ((Get-TIInstallCommandSpec -Recipe $recipe -Scope CurrentUser -Arch arm64).Arguments -join ' ') | Should -Not -Match '--scope'
            $recipe.installerTypes = @('wix', 'zip/portable')
            ((Get-TIInstallCommandSpec -Recipe $recipe -Scope AllUsers -Arch arm64).Arguments -join ' ') | Should -Not -Match '--scope'
        }
    }

    It 'asks for a machine install of every Sysinternals package in the shipped catalog' {
        $catalog = Get-Content (Join-Path $RepoRoot 'ToolInstall/Catalog/windows.json') -Raw | ConvertFrom-Json
        $recipes = @($catalog.tools.recipes | Where-Object { $_.package -like 'Microsoft.Sysinternals.*' })
        $recipes.Count | Should -BeGreaterThan 0
        foreach ($recipe in $recipes) {
            $argLine = InModuleScope ToolInstall -Parameters @{ R = $recipe } { (Get-TIInstallCommandSpec -Recipe $R -Scope AllUsers -Arch x64).Arguments -join ' ' }
            $argLine | Should -Match '--scope machine' -Because $recipe.package
        }
    }

    It 'does not hold winget refusing a per-user install from an administrator terminal against the recipe' {
        $refused = New-FakeRunner -BinDir $bin -InstallExit -1978335107
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c; R = $refused.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-TI -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        (Resolve-TI -Name tfdemo).CanProceed | Should -BeTrue
    }

    It 'says that this PC may be unsuitable when winget has no installer for it (exit <Exit>)' -ForEach @(@{ Exit = -1978335216 }, @{ Exit = -1978334957 }) {
        $none = New-FakeRunner -BinDir $bin -InstallExit $Exit
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c; R = $none.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-TI -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        (Resolve-TI -Name tfdemo).CanProceed | Should -BeTrue   # winget may have one tomorrow
        (@(Get-TIHistory) | Select-Object -Last 1).error | Should -Match 'no installer for .* newer version of Windows'
    }

    It 'does not hold a stale winget checksum against the recipe, and says what happened' {
        $stale = New-FakeRunner -BinDir $bin -InstallExit -1978335215
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c; R = $stale.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-TI -Name tfdemo -WarningVariable w -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        (Resolve-TI -Name tfdemo).CanProceed | Should -BeTrue
        (@(Get-TIHistory) | Select-Object -Last 1).error | Should -Match 'checksum'
    }

    It 'tries a failed winget download a second time, then gives steps' {
        $down = New-FakeRunner -BinDir $bin -InstallExit -1978335224
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c; R = $down.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        $w = $said = $null
        try { Invoke-TI -Name tfdemo -WarningVariable w -WarningAction SilentlyContinue } catch [System.Management.Automation.CommandNotFoundException] { $said = $_.Exception.Message }
        $said | Should -Match 'warning above says why'
        @($down.Log | Where-Object { $_.Arguments -contains 'install' }).Count | Should -Be 2
        "$w" | Should -Match '(?s)failed twice.*Test-NetConnection'
        $c.State.Prompts.Count | Should -Be 1
        (Resolve-TI -Name tfdemo).CanProceed | Should -BeTrue
    }

    It 'remembers a provider choice only when its install succeeds' {
        $alt = [ordered]@{
            id = 'tfalt'; name = 'TF Alt'; category = 'test'; commands = @('tfdemo'); commandsSource = 'curated'
            verify = @{ type = 'exists' }
            recipes = @(@{ mechanism = 'winget'; package = 'Test.TfAlt'; source = 'winget'; requires = @(); arch = @('any'); scopes = @('CurrentUser', 'AllUsers'); minOS = $null; path = @{ hints = @($bin); persist = 'installer' } })
            observations = @()
        }
        Set-DemoLearnedCatalog -BinDir $bin -ExtraTools @($alt)
        $stale = New-FakeRunner -BinDir $bin -InstallExit -1978335215
        $c = New-FakeConsole -Answers @('1', 'y')
        InModuleScope ToolInstall -Parameters @{ C = $c; R = $stale.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-TI -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw
        (Resolve-TI -Name tfdemo).IsAmbiguous | Should -BeTrue

        $c = New-FakeConsole -Answers @('1', 'y')
        InModuleScope ToolInstall -Parameters @{ C = $c; R = $fake.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        $null = Invoke-TI -Name tfdemo
        (Resolve-TI -Name tfdemo).IsAmbiguous | Should -BeFalse
    }

    It '"Never" adds the command to NeverFault' {
        $c = New-FakeConsole -Answers @('v')
        InModuleScope ToolInstall -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        { Invoke-TI -Name tfdemo } | Should -Throw
        (Get-TIConfig).NeverFault | Should -Contain 'tfdemo'
    }

    It 'supports -WhatIf without installing' {
        $r = Invoke-TI -Name tfdemo -WhatIf
        $r.WhatIf | Should -BeTrue
        $fake.Log.Count | Should -Be 0
    }

    It 'resumes a typed command through the shim with its arguments' {
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        Set-TIConfig -FaultOrigin Any -Confirm:$false
        Enable-TI
        $out = & ([scriptblock]::Create('tfdemo alpha beta')) 2>&1
        ($out -join "`n") | Should -Match 'tfdemo-ran alpha beta'
        $LASTEXITCODE | Should -Be 0
    }

    It 'streams pipeline input through the steppable path' {
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        Set-TIConfig -FaultOrigin Any -Confirm:$false
        Enable-TI
        $out = & ([scriptblock]::Create("'x' | tfdemo piped"))
        ($out -join "`n") | Should -Match 'tfdemo-ran piped'
    }

    It 'chains and restores a previous CommandNotFoundAction' {
        $ExecutionContext.InvokeCommand.CommandNotFoundAction = { param($n, $e) }
        $prev = $ExecutionContext.InvokeCommand.CommandNotFoundAction
        Enable-TI
        [object]::ReferenceEquals($ExecutionContext.InvokeCommand.CommandNotFoundAction, $prev) | Should -BeFalse
        InModuleScope ToolInstall { $script:PreviousCommandNotFoundAction } | Should -Not -BeNullOrEmpty
        Disable-TI -Confirm:$false
        [object]::ReferenceEquals($ExecutionContext.InvokeCommand.CommandNotFoundAction, $prev) | Should -BeTrue
        $ExecutionContext.InvokeCommand.CommandNotFoundAction = $null
    }
}

Describe 'Settings saved by an older version' {
    BeforeEach {
        $script:settingsDir = $env:TOOLINSTALL_DATA_DIR
        $env:TOOLINSTALL_DATA_DIR = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $env:TOOLINSTALL_DATA_DIR
        $script:settingsFile = Join-Path $env:TOOLINSTALL_DATA_DIR 'config.json'
    }
    AfterEach {
        $env:TOOLINSTALL_DATA_DIR = $script:settingsDir
        InModuleScope ToolInstall { $null = Get-TIEffectiveConfig -Refresh }
    }
    It 'does not keep the old default FaultOrigin, but keeps the other settings' {
        Set-Content $script:settingsFile '{ "FaultOrigin": "Runspace", "MaxDepth": 3 }'
        InModuleScope ToolInstall { $null = Get-TIEffectiveConfig -Refresh }
        (Get-TIConfig).FaultOrigin | Should -Be 'Script'
        (Get-TIConfig).MaxDepth | Should -Be 3
    }
    It 'keeps FaultOrigin Any' {
        Set-Content $script:settingsFile '{ "FaultOrigin": "Any" }'
        InModuleScope ToolInstall { $null = Get-TIEffectiveConfig -Refresh }
        (Get-TIConfig).FaultOrigin | Should -Be 'Any'
    }
    It 'keeps Runspace when it is chosen now, also after another setting is changed' {
        Set-Content $script:settingsFile '{ "FaultOrigin": "Runspace" }'
        $null = Set-TIConfig -FaultOrigin Runspace -Confirm:$false
        $null = Set-TIConfig -MaxDepth 4 -Confirm:$false
        InModuleScope ToolInstall { $null = Get-TIEffectiveConfig -Refresh }
        (Get-TIConfig).FaultOrigin | Should -Be 'Runspace'
    }
}

Describe 'Processor type' {
    It 'uses the value of Windows when .NET gives none' {
        InModuleScope ToolInstall {
            $before = $env:PROCESSOR_ARCHITECTURE
            try {
                foreach ($case in @('AMD64', 'x64'), @('ARM64', 'arm64'), @('x86', 'x86')) { $env:PROCESSOR_ARCHITECTURE = $case[0]; ConvertFrom-TIArchitectureEnum $null | Should -Be $case[1] }
            } finally { $env:PROCESSOR_ARCHITECTURE = $before }
            ConvertFrom-TIArchitectureEnum ([System.Runtime.InteropServices.Architecture]::X64) | Should -Be 'x64'
        }
    }
}

Describe 'Missing commands in scripts' {
    BeforeAll {
        # A real session in a child PowerShell, fed line by line as if typed. Only the install itself is replaced.
        $script:dir = Join-Path $TestDrive 'scripts'; $null = New-Item -ItemType Directory $dir
        Set-Content (Join-Path $dir 'main.ps1') @(
            'zzscript one two', 'function inner { zzfunction }; inner', '1 | ForEach-Object { zzforeach }', '& { zzblock }', '. $PSScriptRoot\dot.ps1'
            '$null = Get-Command zzprobe -ErrorAction Ignore', 'Import-Module $PSScriptRoot\mod.psm1', 'Get-ModThing', 'Get-ModBlock { zzmodblock }'
            '$null = Register-EngineEvent zzev -Action { zzevent }; $null = New-Event zzev; Start-Sleep -Milliseconds 200', '"script went on"')
        Set-Content (Join-Path $dir 'dot.ps1') 'zzdotted'
        Set-Content (Join-Path $dir 'mod.psm1') 'try { zzmodbody } catch { "" }; function Get-ModThing { try { zzmodule } catch { "" } }; function Get-ModBlock([scriptblock]$b) { try { & $b } catch { "" } }'
        Set-Content (Join-Path $dir 'profile.ps1') 'try { zzprofile } catch { "" }', 'function helper { zzhelper }'
        function Invoke-TypedSession([string]$Origin, [string]$CommandLine = '$false', [string]$Main = 'main.ps1') {
            $start = Join-Path $dir "start-$Origin.ps1"
            Set-Content $start @"
`$env:TOOLINSTALL_DATA_DIR = '$dir\data-$Origin'
Import-Module '$RepoRoot\ToolInstall\ToolInstall.psd1'
Set-TIConfig -FaultOrigin $Origin -CatalogUpdates Off -Confirm:`$false
Enable-TI
& (Get-Module ToolInstall) { `$script:CommandLineSession = $CommandLine; `$script:FaultCall = { param(`$Name, `$Peers) [Console]::WriteLine("ASKED `$Name"); if (`$Name -like 'zzno*') { Invoke-TI -Name `$Name }; [pscustomobject]@{ Path = '$dir\tool.ps1'; Resume = `$true } } }
`$global:PROFILE = '$dir\profile.ps1'
"@
            $lines = ". '$start'", 'zztyped', "& '$dir\$Main'", ". '$dir\profile.ps1'", 'helper', 'function prompt { try { zzprompt } catch { "" }; "> " }', '$null = prompt',
                'function sess { param($a) }; Register-ArgumentCompleter -CommandName sess -ParameterName a -ScriptBlock { try { zzcomplete } catch { "" } }', '$null = TabExpansion2 "sess -a " 8', 'exit'
            $exe = InModuleScope ToolInstall { Get-TIHostPath }
            # These sessions write errors on purpose, and 5.1 would end the test at the first one if errors are set to stop.
            $ErrorActionPreference = 'Continue'
            $out = @($lines | & $exe -NoProfile -NoLogo -ExecutionPolicy Bypass -Command - 2>&1 | ForEach-Object { "$_" })
            [pscustomobject]@{ Asked = @($out -match '^ASKED ' -replace '^ASKED ' | Select-Object -Unique); Text = $out -join "`n" }
        }
        Set-Content (Join-Path $dir 'tool.ps1') '"tool ran: $args"'
    }
    It 'reacts in scripts and functions that the user runs, and not in code that only tries a command' {
        $r = Invoke-TypedSession Script
        $r.Asked -join ' ' | Should -Be 'zztyped zzscript zzfunction zzforeach zzblock zzdotted zzhelper' -Because $r.Text
        $r.Text | Should -Match 'tool ran: one two'
        $r.Text | Should -Match 'script went on'
    }
    It 'lets a script go on after a command that was not installed, as PowerShell does' {
        # Nobody can answer in these sessions, so nothing is installed.
        Set-Content (Join-Path $dir 'no.ps1') 'zzno1', '"after plain"', 'try { zzno2; "not here" } catch { "caught" }', '"after try"', '& { $ErrorActionPreference = "Stop"; zzno3; "not here" }', '"not here"'
        $r = Invoke-TypedSession Script -Main no.ps1
        $r.Text | Should -Match '(?s)after plain.*caught.*after try' -Because $r.Text
        $r.Text | Should -Not -Match '(?m)^not here'
        # The rest of a pipeline does not run without it.
        $kept = Join-Path $dir 'kept.txt'; Set-Content $kept 'text'
        Set-Content (Join-Path $dir 'no.ps1') "zzno4 | Out-File '$kept'"
        (Invoke-TypedSession Script -Main no.ps1).Asked | Should -Contain 'zzno4'
        Get-Content $kept | Should -Be 'text'
    }
    It 'reacts everywhere with FaultOrigin Any, which also shows that these sessions reach every place' {
        $r = Invoke-TypedSession Any
        foreach ($n in 'zztyped', 'zzscript', 'zzmodbody', 'zzmodule', 'zzmodblock', 'zzevent', 'zzprofile', 'zzprompt', 'zzcomplete') { $r.Asked | Should -Contain $n -Because $r.Text }
    }
    It 'reacts only to typed commands with FaultOrigin Runspace' {
        (Invoke-TypedSession Runspace).Asked -join ' ' | Should -Be 'zztyped'
    }
    It 'does not ask in scripts when PowerShell was started just to run something' {
        (Invoke-TypedSession Script '$true').Asked -join ' ' | Should -Be 'zztyped'
    }
}

Describe 'Configuration and policy' {
    AfterEach {
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'config.json'), $env:TOOLINSTALL_POLICY_PATH -ErrorAction SilentlyContinue
        InModuleScope ToolInstall { $null = Get-TIEffectiveConfig -Refresh }
    }
    It 'has the spec defaults' {
        $c = Get-TIConfig
        $c.Scope | Should -Be 'CurrentUser'
        $c.AutoConsent | Should -Be 'Off'
        $c.AutoConsentDelaySeconds | Should -Be 10
        $c.AutoConsentTrust | Should -Be 'Catalog'
        $c.FaultOrigin | Should -Be 'Script'
        $c.Resolvers | Should -Be @('Shipped', 'Learned', 'Index', 'Llm')
        $c.LlmArguments | Should -BeFalse
        $c.Unattended | Should -BeFalse
        $c.MaxDepth | Should -Be 5
    }
    It 'rejects AutoConsentDelaySeconds 0' {
        { Set-TIConfig -AutoConsentDelaySeconds 0 -Confirm:$false } | Should -Throw
    }
    It 'round-trips AutoConsent' {
        Set-TIConfig -AutoConsent AllUsers -Confirm:$false
        (Get-TIConfig).AutoConsent | Should -Be 'AllUsers'
    }
    It 'lets machine policy cap auto-consent and force catalog-only' {
        Set-TIConfig -AutoConsent AllUsers -Confirm:$false
        @{ MaxAutoConsentScope = 'CurrentUser'; CatalogOnly = $true; DenyCommands = @('curl') } | ConvertTo-Json | Set-Content $env:TOOLINSTALL_POLICY_PATH
        InModuleScope ToolInstall {
            $c = Get-TIEffectiveConfig -Refresh
            $c.AutoConsent | Should -Be 'CurrentUser'
            $c.Resolvers | Should -Be @('Shipped', 'Learned')
            Test-TICandidate -Name 'curl' | Should -BeFalse
        }
    }
}

Describe 'LLM resolver rules' {
    BeforeAll {
        Mock -ModuleName ToolInstall Confirm-TIPackageInIndex {
            if ($Package -eq 'Real.Pkg') { [pscustomobject]@{ Confirmed = $true; Name = 'Real'; Publisher = 'Real Co'; Source = 'winget'; ClaimsCommand = $true } }
            else { [pscustomobject]@{ Confirmed = $false; Reason = 'not in index' } }
        }
    }
    AfterAll { InModuleScope ToolInstall { $script:CustomResolvers.Remove('Llm') } }
    It 'sends only the command name and platform facts, and keeps only index-confirmed candidates' {
        InModuleScope ToolInstall {
            $script:seenRequest = $null
            $adapter = { param($req) $script:seenRequest = $req; '[{"mechanism":"winget","package":"Nope.Fake","reason":"x"},{"mechanism":"winget","package":"Real.Pkg","reason":"y"},{"mechanism":"url","package":"https://evil.invalid/x.ps1","reason":"z"}]' }
            Register-TIResolver -Name Llm -ScriptBlock $adapter -Trust Llm -Force -Confirm:$false
            $cands = @(Invoke-TILlmResolver -CommandName 'zzunknowntool' -Platform (Get-TIPlatformInfo) -Config (Get-TIEffectiveConfig))
            $cands.Count | Should -Be 1
            $cands[0].Trust | Should -Be 'Llm'
            $cands[0].Publisher | Should -Be 'Real Co'
            $script:seenRequest.PSObject.Properties.Name | Sort-Object | Should -Be @('AllowedMechanisms', 'Arch', 'Command', 'OS', 'OSVersion')
        }
    }
}

Describe 'Export-TIRecipe' {
    It 'rewrites paths to environment-variable form and removes the user name' {
        InModuleScope ToolInstall {
            $p = Join-Path $env:LOCALAPPDATA 'Programs\X\x.exe'
            ConvertTo-TIPortablePath -Path $p | Should -Be '%LOCALAPPDATA%\Programs\X\x.exe'
        }
        $bin = Join-Path $env:LOCALAPPDATA 'Programs\TfDemo'
        Set-DemoLearnedCatalog -BinDir $bin
        InModuleScope ToolInstall -Parameters @{ B = $bin } {
            $t = $script:ToolIdIndex['tfdemo']
            $null = Add-TIObservation -Tool $t -Recipe $t.recipes[0] -Result ok -Scope CurrentUser -BinArch script -Location (Join-Path $B 'tfdemo.cmd') -PathAdded @($B)
        }
        $json = Export-TIRecipe -Id tfdemo | Out-String
        $json | Should -Match '%LOCALAPPDATA%'
        $json | Should -Not -Match ([regex]::Escape($env:USERNAME))
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json')
    }
}

BeforeDiscovery {
    # -Skip conditions are evaluated at discovery, before any BeforeAll runs.
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $hostPath = (Get-Process -Id $PID).Path
    $hostProtected = @($env:windir, $env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ -and $hostPath.StartsWith($_.TrimEnd('') + '', [StringComparison]::OrdinalIgnoreCase) }
    $hostProtected = [bool]$hostProtected
    $hasWingetPackage = [bool](Get-AppxPackage -Name Microsoft.DesktopAppInstaller -ErrorAction Ignore)
}

Describe 'Elevation' {
    AfterEach { InModuleScope ToolInstall { $script:ElevatedStartOverride = $null } }

    It 'treats system folders as protected and user folders as not' {
        InModuleScope ToolInstall {
            Test-TIProtectedPath -Path (Join-Path $env:windir 'System32\cmd.exe') | Should -BeTrue
            Test-TIProtectedPath -Path (Join-Path $env:ProgramFiles 'Git\cmd\git.exe') | Should -BeTrue
            Test-TIProtectedPath -Path (Join-Path $env:LOCALAPPDATA 'Programs\x\x.exe') | Should -BeFalse
            Test-TIProtectedPath -Path (Join-Path $env:TEMP 'x.exe') | Should -BeFalse
            Test-TIProtectedPath -Path ($env:ProgramFiles + 'Evil\x.exe') | Should -BeFalse   # prefix, not a subfolder
        }
    }

    It 'resolves the winget app alias to the binary inside its package' -Skip:(-not $hasWingetPackage) {
        InModuleScope ToolInstall {
            $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
            $real = Resolve-TIElevationTarget -FilePath $alias
            $real | Should -BeLike '*\WindowsApps\Microsoft.DesktopAppInstaller_*\winget.exe'
            Test-TIProtectedPath -Path $real | Should -BeTrue
        }
    }

    It 'refuses to elevate a binary in a user-writable folder and starts nothing' -Skip:$isAdmin {
        InModuleScope ToolInstall {
            $script:started = 0
            $script:ElevatedStartOverride = { param($f, $a, $h) $script:started++ }
            $r = Invoke-TIProcess -FilePath (Join-Path $env:TEMP 'planted.exe') -Arguments @('install') -Elevate -ElevationMethod RunAs
            $r.Refused | Should -BeTrue
            $r.StdErr | Should -Match 'will not run'
            $script:started | Should -Be 0
        }
    }

    It 'reports a declined UAC prompt as cancelled, not as a failure' -Skip:$isAdmin {
        InModuleScope ToolInstall {
            $script:ElevatedStartOverride = { param($f, $a, $h) throw [System.ComponentModel.Win32Exception]::new(1223) }
            $r = Invoke-TIProcess -FilePath (Join-Path $env:windir 'System32\cmd.exe') -Arguments @('/c', 'exit 0') -Elevate -ElevationMethod RunAs
            $r.Cancelled | Should -BeTrue
            $r.ExitCode | Should -Be 1223
        }
    }

    It 'returns exit code, stdout and stderr from the elevated child over the pipe' -Skip:(-not $hostProtected) {
        InModuleScope ToolInstall {
            # Same child and pipe as production, started without the UAC verb.
            $script:ElevatedStartOverride = { param($f, $a, $h) Start-Process -FilePath $f -ArgumentList $a -WindowStyle Hidden -PassThru }
            $cmd = Join-Path $env:windir 'System32\cmd.exe'
            $r = Invoke-TIElevatedCaptured -FilePath $cmd -Arguments @('/c', 'echo to-out & echo to-err 1>&2 & exit 7')
            $r.ExitCode | Should -Be 7
            $r.StdOut | Should -Match 'to-out'
            $r.StdErr | Should -Match 'to-err'
            $r.Elevated | Should -BeTrue
        }
    }

    It 'a declined UAC prompt during a fault records no failed observation' {
        $bin = Join-Path $env:TOOLINSTALL_DATA_DIR 'bin-uac'
        Set-DemoLearnedCatalog -BinDir $bin
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolInstall -Parameters @{ C = $c } {
            $script:ConsoleAdapter = $C
            $script:InstalledCommandOverride = { param($cm, $t) $null }
            $script:ProcessRunnerOverride = { param($f, $a, $e, $m) [pscustomobject]@{ ExitCode = 1223; StdOut = ''; StdErr = 'declined'; Elevated = $false; Cancelled = $true } }
        }
        try {
            { Invoke-TI -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
            (@(Get-TIHistory) | Select-Object -Last 1).result | Should -Be 'Cancelled'
            $learned = Get-Content (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json') -Raw | ConvertFrom-Json
            @(($learned.tools | Where-Object id -eq 'tfdemo').observations | Where-Object { $_ }).Count | Should -Be 0
            (Resolve-TI -Name tfdemo).CanProceed | Should -BeTrue
        } finally {
            InModuleScope ToolInstall { $script:ConsoleAdapter = $null; $script:InstalledCommandOverride = $null; $script:ProcessRunnerOverride = $null }
            Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
            InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
        }
    }
}

Describe 'Post-install setup' {
    BeforeAll {
        # A fake world for setup commands: a git config store, a sign-in flag, and a call log.
        $script:world = @{ Git = @{}; SignedIn = $false; Ready = 0; Calls = [System.Collections.Generic.List[string]]::new() }
        $world = $script:world
        $script:fakeSetup = {
            param($cmd, $a, $interactive, $elevate, $detach)
            $w = $world
            $w.Calls.Add("$cmd $($a -join ' ')")
            $ok = { param($o) [pscustomobject]@{ ExitCode = 0; StdOut = $o; StdErr = '' } }
            $no = [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' }
            switch ($cmd) {
                'git' {
                    if ($a[0] -eq 'config' -and $a.Count -eq 3) { if ($w.Git.ContainsKey($a[2])) { return (& $ok $w.Git[$a[2]]) } else { return $no } }
                    if ($a[0] -eq 'config' -and $a.Count -eq 4) { $w.Git[$a[2]] = $a[3]; return (& $ok '') }
                }
                'tfauth' { if ($a[0] -eq 'status') { if ($w.SignedIn) { return (& $ok 'ok') } else { return $no } } ; if ($a[0] -eq 'login') { $w.SignedIn = $true; return (& $ok '') } }
                'tfsvc' { if ($a[0] -eq 'ping') { $w.Ready++; if ($w.Ready -ge 3) { return (& $ok 'up') } else { return $no } } ; return (& $ok '') }
            }
            return $no
        }.GetNewClosure()
        $env:TOOLINSTALL_PROFILE_PATH = Join-Path $env:TOOLINSTALL_DATA_DIR 'profile.ps1'
        InModuleScope ToolInstall -Parameters @{ F = $fakeSetup } {
            $script:SetupCommandOverride = $F
            $script:OSDisplayNameOverride = { 'Ada Lovelace' }
            $script:SessionInitOverride = { param($l) $true }
        }
        $script:authTool = [pscustomobject]@{
            id = 'tfauth'; name = 'TF Auth'; commands = @('tfauth')
            setup = @([pscustomobject]@{
                id = 'tfauth.auth'; kind = 'auth'; when = 'onFailure'; interactive = $true; description = 'sign in to TF'
                check = @([pscustomobject]@{ command = 'tfauth'; args = @('status') })
                run = @([pscustomobject]@{ command = 'tfauth'; args = @('login') })
                failurePatterns = @('run tfauth login'); retrySafe = $false
            })
        }
    }
    BeforeEach {
        $world.Git.Clear(); $world.SignedIn = $false; $world.Ready = 0; $world.Calls.Clear()
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'setup-profile.json'), (Join-Path $env:TOOLINSTALL_DATA_DIR 'setup-state.json'), $env:TOOLINSTALL_PROFILE_PATH -ErrorAction SilentlyContinue
    }
    AfterEach { InModuleScope ToolInstall { $script:ConsoleAdapter = $null } }
    AfterAll {
        InModuleScope ToolInstall { $script:SetupCommandOverride = $null; $script:OSDisplayNameOverride = $null; $script:SessionInitOverride = $null; $script:ResumeCaptureOriginOverride = $null }
        Remove-Item Env:TOOLINSTALL_PROFILE_PATH -ErrorAction SilentlyContinue
    }

    Context 'Shipped declarations' {
        It 'every declared step is well formed' {
            $doc = Get-Content (Join-Path $RepoRoot 'ToolInstall/Catalog/windows.setup.json') -Raw | ConvertFrom-Json
            $ids = (Get-Content (Join-Path $RepoRoot 'ToolInstall/Catalog/windows.json') -Raw | ConvertFrom-Json).tools.id
            foreach ($p in $doc.setup.PSObject.Properties) {
                $ids | Should -Contain $p.Name
                foreach ($s in $p.Value) {
                    $s.kind | Should -BeIn @('identity', 'auth', 'shellInit', 'service', 'firstRun', 'config') -Because $s.id
                    $s.when | Should -BeIn @('install', 'beforeResume', 'onFailure') -Because $s.id
                    if ($s.kind -eq 'shellInit') { $s.sessionInit | Should -Not -BeNullOrEmpty } else { @($s.run).Count | Should -BeGreaterThan 0 -Because $s.id }
                    if ($s.when -eq 'onFailure') { @($s.failurePatterns).Count | Should -BeGreaterThan 0 -Because $s.id }
                    foreach ($pat in @($s.failurePatterns)) { { [regex]::new($pat) } | Should -Not -Throw }
                    if ($s.kind -eq 'auth') { $s.interactive | Should -BeTrue -Because "$($s.id): sign-in always happens in the tool's own flow" }
                    foreach ($r in @($s.run)) { (@($r.args) -join ' ') | Should -Not -Match '(?i)token|password|secret' -Because "$($s.id) must not pass a secret as an argument" }
                }
            }
            foreach ($p in $doc.notCovered.PSObject.Properties) {
                $ids | Should -Contain $p.Name
                $p.Value | Should -Not -BeNullOrEmpty
            }
        }
        It 'covers every sign-in tool in the seed, or says why not' {
            $doc = Get-Content (Join-Path $RepoRoot 'ToolInstall/Catalog/windows.setup.json') -Raw | ConvertFrom-Json
            $signIn = '1password-cli', 'aws-cli', 'azd', 'azure-cli', 'bitwarden-cli', 'claude-code', 'cloudflared', 'codex', 'copilot-cli',
                'docker-cli', 'docker-desktop', 'gcloud', 'gemini-cli', 'gh', 'glab', 'helm', 'huggingface-cli', 'kubectl', 'ngrok',
                'pulumi', 'tailscale', 'terraform', 'vault'
            foreach ($id in $signIn) {
                $hasAuth = $doc.setup.PSObject.Properties[$id] -and @($doc.setup.$id | Where-Object kind -eq 'auth').Count -gt 0
                ($hasAuth -or [bool]$doc.notCovered.PSObject.Properties[$id]) | Should -BeTrue -Because $id
            }
        }
        It 'merges into the catalog at load' {
            (Get-TIRecipe -Command git).setup[0].id | Should -Be 'git.identity'
            (Get-TIRecipe -Command gh).setup[0].failurePatterns | Should -Contain 'gh auth login'
        }
    }

    Context 'Inputs and suggestions' {
        It 'suggests the OS display name first when git has no name' {
            InModuleScope ToolInstall {
                $t = $script:ToolIdIndex['git']
                $in = Resolve-TISetupInputs -Tool $t -Step $t.setup[0]
                ($in | Where-Object Name -eq 'userName').Value | Should -Be 'Ada Lovelace'
                ($in | Where-Object Name -eq 'userEmail').Value | Should -BeNullOrEmpty
                ($in | Where-Object Name -eq 'userEmail').Public | Should -BeTrue
            }
        }
        It 'keeps what git already has' {
            $world.Git['user.name'] = 'Existing Name'
            InModuleScope ToolInstall {
                $t = $script:ToolIdIndex['git']
                (Resolve-TISetupInputs -Tool $t -Step $t.setup[0] | Where-Object Name -eq 'userName').Value | Should -Be 'Existing Name'
            }
        }
        It 'a saved answer wins, and is shared between git and jj' {
            Set-TISetupProfile -Value @{ 'identity.name' = 'Saved Name'; 'identity.email' = '1+me@users.noreply.github.com' } -Confirm:$false
            InModuleScope ToolInstall {
                foreach ($id in 'git', 'jj') {
                    $t = $script:ToolIdIndex[$id]
                    $in = Resolve-TISetupInputs -Tool $t -Step $t.setup[0]
                    ($in | Where-Object Name -eq 'userName').Value | Should -Be 'Saved Name'
                    ($in | Where-Object Name -eq 'userName').Saved | Should -BeTrue
                }
            }
        }
        It 'refuses to store anything that looks like a secret' {
            { Set-TISetupProfile -Value @{ 'gh.token' = 'x' } -Confirm:$false } | Should -Throw '*no secrets*'
        }
        It 'exports and imports the profile' {
            Set-TISetupProfile -Value @{ 'identity.name' = 'Roundtrip' } -Confirm:$false
            $f = Join-Path $env:TOOLINSTALL_DATA_DIR 'export.json'
            Export-TISetupProfile -Path $f -Confirm:$false
            Set-TISetupProfile -Remove 'identity.name' -Confirm:$false
            Import-TISetupProfile -Path $f -Confirm:$false
            (Get-TISetupProfile)['identity.name'] | Should -Be 'Roundtrip'
        }
    }

    Context 'Running steps' {
        It 'skips a step whose check already passes, changing nothing' {
            $world.Git['user.name'] = 'A'; $world.Git['user.email'] = 'a@example.com'
            InModuleScope ToolInstall {
                $t = $script:ToolIdIndex['git']
                (Invoke-TISetupStep -Tool $t -Step $t.setup[0]).Result | Should -Be 'alreadyDone'
            }
            $world.Calls | Where-Object { $_ -match 'config --global user\.\w+ \S' } | Should -BeNullOrEmpty
        }
        It 'sets identity, remembers the answers and records the state' {
            Set-TISetupProfile -Value @{ 'identity.email' = '9+ada@users.noreply.github.com' } -Confirm:$false
            InModuleScope ToolInstall {
                $t = $script:ToolIdIndex['git']
                (Invoke-TISetupStep -Tool $t -Step $t.setup[0]).Result | Should -Be 'ok'
            }
            $world.Git['user.name'] | Should -Be 'Ada Lovelace'
            $world.Git['user.email'] | Should -Be '9+ada@users.noreply.github.com'
            (Get-TISetupProfile)['identity.name'] | Should -Be 'Ada Lovelace'
            (Get-TISetup -Name git).Status | Should -Be 'done'
        }
        It 'asks for a missing answer, and leaves the step pending when it is left blank' {
            $c = New-FakeConsole -Answers @('')
            InModuleScope ToolInstall -Parameters @{ C = $c } {
                $script:ConsoleAdapter = $C
                $t = $script:ToolIdIndex['git']
                (Invoke-TISetupStep -Tool $t -Step $t.setup[0]).Result | Should -Be 'pending'
                $C.State.Prompts[0] | Should -Match 'Commit email'
                ($C.State.Output -join "`n") | Should -Match 'visible to others'
            }
            $world.Git.ContainsKey('user.email') | Should -BeFalse
        }
        It 'never runs an interactive step without a person' {
            $c = New-FakeConsole -Interactive $false
            InModuleScope ToolInstall -Parameters @{ C = $c; T = $authTool } {
                $script:ConsoleAdapter = $C
                (Invoke-TISetupStep -Tool $T -Step $T.setup[0]).Result | Should -Be 'pending'
            }
            $world.SignedIn | Should -BeFalse
        }
        It 'waits for a service to become ready' {
            $c = New-FakeConsole
            $svc = [pscustomobject]@{ id = 'tfsvc'; name = 'Svc'; commands = @('tfsvc'); setup = @([pscustomobject]@{
                id = 'tfsvc.engine'; kind = 'service'; when = 'onFailure'; description = 'start the engine'
                run = @([pscustomobject]@{ command = 'tfsvc'; args = @('start'); detach = $true })
                ready = [pscustomobject]@{ check = @([pscustomobject]@{ command = 'tfsvc'; args = @('ping') }); timeoutSec = 30 } }) }
            InModuleScope ToolInstall -Parameters @{ C = $c; T = $svc } {
                $script:ConsoleAdapter = $C
                (Invoke-TISetupStep -Tool $T -Step $T.setup[0] -Force).Result | Should -Be 'ok'
                ($C.State.Output -join "`n") | Should -Match 'waiting up to 30s'
            }
            $world.Ready | Should -Be 3
        }
        It 'turning setup off skips everything' {
            Set-TIConfig -Setup Skip -Confirm:$false
            try {
                InModuleScope ToolInstall {
                    $t = $script:ToolIdIndex['git']
                    @(New-TISetupPlanItems -Tool $t -Config (Get-TIEffectiveConfig)).Count | Should -Be 0
                    @(Get-TICaptureSteps -Tool $script:ToolIdIndex['gh'] -Config (Get-TIEffectiveConfig)).Count | Should -Be 0
                }
            } finally { Set-TIConfig -Setup Prompt -Confirm:$false }
        }
    }

    Context 'Shell init' {
        It 'adds one managed block to the profile, idempotently, and Disable-TI -Persist removes it' {
            Set-Content -LiteralPath $env:TOOLINSTALL_PROFILE_PATH -Value '# my own line'
            InModuleScope ToolInstall {
                $t = $script:ToolIdIndex['starship']
                (Invoke-TISetupStep -Tool $t -Step $t.setup[0]).Result | Should -Be 'ok'
                (Invoke-TISetupStep -Tool $t -Step $t.setup[0]).Result | Should -Be 'alreadyDone'
                $z = $script:ToolIdIndex['zoxide']
                (Invoke-TISetupStep -Tool $z -Step $z.setup[0]).Result | Should -Be 'ok'
            }
            $text = Get-Content $env:TOOLINSTALL_PROFILE_PATH -Raw
            ([regex]::Matches($text, 'ToolInstall managed: do not edit')).Count | Should -Be 1
            ([regex]::Matches($text, 'starship init')).Count | Should -Be 1
            $text | Should -Match 'zoxide init'
            $text | Should -Match '# my own line'
            Disable-TI -Persist -Confirm:$false
            $after = Get-Content $env:TOOLINSTALL_PROFILE_PATH -Raw
            $after | Should -Match '# my own line'
            $after | Should -Not -Match 'starship|ToolInstall managed'
        }
    }

    Context 'Consent prompt' {
        BeforeAll {
            $script:gitPlan = {
                InModuleScope ToolInstall {
                    $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { 'C:\fake\winget.exe' } }
                    try { New-TIPlan -Commands git -Scope AllUsers } finally { $script:InstalledCommandOverride = $null }
                }
            }
        }
        It 'shows setup inside the one plan, and sign-in as later' {
            $plan = & $gitPlan
            $item = $plan.Steps[-1].Setup | Where-Object Id -eq 'git.identity'
            $item.When | Should -Be 'install'
            $text = InModuleScope ToolInstall -Parameters @{ P = $plan } { Format-TIPlanSummary -Plan $P }
            $text | Should -Match 'then: set your commit identity'
            $text | Should -Match 'Ada Lovelace'
            $text | Should -Match 'visible to others'
            $ghPlan = InModuleScope ToolInstall { $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { 'C:\fake\winget.exe' } }; try { New-TIPlan -Commands gh -Scope AllUsers } finally { $script:InstalledCommandOverride = $null } }
            (InModuleScope ToolInstall -Parameters @{ P = $ghPlan } { Format-TIPlanSummary -Plan $P }) | Should -Match 'later: sign in to GitHub'
        }
        It '[E] edits the answers and [K] skips setup' {
            $plan = & $gitPlan
            $c = New-FakeConsole -Answers @('e', 'Grace Hopper', 'grace@example.com', 'k', 'y')
            InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan } {
                $script:ConsoleAdapter = $C
                $r = Invoke-TIStandardConsentPrompt -Plan $P
                $r.Approved | Should -BeTrue
                $r.SkipSetup | Should -BeTrue
                $in = ($P.Steps[-1].Setup | Where-Object Id -eq 'git.identity').Inputs
                ($in | Where-Object Name -eq 'userName').Value | Should -Be 'Grace Hopper'
                $C.State.Prompts[0] | Should -Match '\[E\] Edit setup  \[K\] Skip setup'
            }
        }
        It 'auto-consent needs saved answers for setup' {
            $cfg = [pscustomobject]@{ AutoConsent = 'AllUsers'; AutoConsentDelaySeconds = 10; AutoConsentTrust = 'Catalog' }
            $c = New-FakeConsole
            $plan = & $gitPlan
            InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfg } {
                $script:ConsoleAdapter = $C
                Test-TIAutoConsentEligible -Plan $P -Config $Cfg | Should -BeFalse
            }
            Set-TISetupProfile -Value @{ 'identity.name' = 'S'; 'identity.email' = 's@example.com' } -Confirm:$false
            $plan = & $gitPlan
            InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfg } {
                $script:ConsoleAdapter = $C
                Test-TIAutoConsentEligible -Plan $P -Config $Cfg | Should -BeTrue
            }
        }
    }

    Context 'Resume with stderr capture' {
        It 'only captures a command that is a whole statement: <Line>' -ForEach @(
            @{ Line = 'tfauth repo list'; Offset = 1; Safe = $true }
            @{ Line = 'cd x; tfauth go'; Offset = 7; Safe = $true }
            @{ Line = 'foreach ($i in 1..2) { tfauth go }'; Offset = 24; Safe = $true }
            @{ Line = '$x = tfauth go'; Offset = 6; Safe = $false }
            @{ Line = 'tfauth go > out.txt'; Offset = 1; Safe = $false }
            @{ Line = 'tfauth go 2>&1'; Offset = 1; Safe = $false }
            @{ Line = 'if (tfauth go) { 1 }'; Offset = 5; Safe = $false }
            @{ Line = '"$(tfauth go)"'; Offset = 4; Safe = $false }
            @{ Line = '$r = foreach ($i in 1) { tfauth go }'; Offset = 26; Safe = $false }
        ) {
            InModuleScope ToolInstall -Parameters @{ L = $Line; O = $Offset; S = $Safe } {
                Test-TIStatementCaptureSafe -Line $L -OffsetInLine $O | Should -Be $S
            }
        }

        It 'tees stderr, fixes a matching failure, retries after asking, and stores no stderr' {
            $dir = Join-Path $env:TOOLINSTALL_DATA_DIR 'tfauth-bin'
            New-Item -ItemType Directory $dir -Force | Out-Null
            $marker = Join-Path $dir 'signed-in'
            $log = Join-Path $dir 'runs.log'
            Remove-Item $marker, $log -ErrorAction SilentlyContinue
            $cmdFile = Join-Path $dir 'tfauth.cmd'
            Set-Content $cmdFile -Value @(
                '@echo off'
                "if exist `"$marker`" ( echo ok %*>>`"$log`" & exit /b 0 )"
                "echo fail %*>>`"$log`""
                'echo SECRET-ish detail; please run tfauth login 1>&2'
                'exit /b 4'
            )
            # Signing in (the fake 'tfauth login') creates the marker the .cmd looks for.
            InModuleScope ToolInstall -Parameters @{ M = $marker } {
                $script:prevSetup = $script:SetupCommandOverride
                $script:SetupCommandOverride = [scriptblock]::Create(@"
                    param(`$cmd, `$a, `$i, `$e, `$d)
                    if (`$a[0] -eq 'status') { return [pscustomobject]@{ ExitCode = [int](-not (Test-Path '$M')); StdOut = ''; StdErr = '' } }
                    if (`$a[0] -eq 'login') { Set-Content '$M' 'x'; return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
"@)
            }
            $c = New-FakeConsole -Answers @('y', 'y')
            try {
                InModuleScope ToolInstall -Parameters @{ C = $c; T = $authTool; F = $cmdFile } {
                    $script:ConsoleAdapter = $C
                    Invoke-TICapturedResume -FilePath $F -Arguments @('repo', 'list') -Tool $T -Steps @($T.setup) -CommandLine 'tfauth repo list' 2>$null
                    $global:LASTEXITCODE | Should -Be 0
                    $C.State.Prompts[0] | Should -Match 'Do it now\?'
                    $C.State.Prompts[1] | Should -Match "Retry 'tfauth repo list'"
                }
                (Get-Content $log | ForEach-Object Trim) | Should -Be @('fail repo list', 'ok repo list')
                $audit = Get-Content (Join-Path $env:TOOLINSTALL_DATA_DIR 'audit.jsonl') -Raw
                $audit | Should -Match 'Setup:tfauth.auth'
                $audit | Should -Not -Match 'SECRET-ish'
            } finally {
                InModuleScope ToolInstall { $script:SetupCommandOverride = $script:prevSetup }
            }
        }

        It 'offers nothing when the message matches but the check says setup is already done' {
            $dir = Join-Path $env:TOOLINSTALL_DATA_DIR 'tfauth-bin3'
            New-Item -ItemType Directory $dir -Force | Out-Null
            $cmdFile = Join-Path $dir 'tfauth.cmd'
            Set-Content $cmdFile -Value @('@echo off', 'echo please run tfauth login 1>&2', 'exit /b 4')
            $world.SignedIn = $true
            $c = New-FakeConsole
            InModuleScope ToolInstall -Parameters @{ C = $c; T = $authTool; F = $cmdFile } {
                $script:ConsoleAdapter = $C
                Invoke-TICapturedResume -FilePath $F -Tool $T -Steps @($T.setup) 2>$null
                $global:LASTEXITCODE | Should -Be 4
                $C.State.Prompts.Count | Should -Be 0
            }
        }

        It 'leaves the failure alone and marks it pending when the user says later' {
            $dir = Join-Path $env:TOOLINSTALL_DATA_DIR 'tfauth-bin2'
            New-Item -ItemType Directory $dir -Force | Out-Null
            $cmdFile = Join-Path $dir 'tfauth.cmd'
            Set-Content $cmdFile -Value @('@echo off', 'echo please run tfauth login 1>&2', 'exit /b 4')
            $c = New-FakeConsole -Answers @('l')
            InModuleScope ToolInstall -Parameters @{ C = $c; T = $authTool; F = $cmdFile } {
                $script:ConsoleAdapter = $C
                Invoke-TICapturedResume -FilePath $F -Tool $T -Steps @($T.setup) 2>$null
                $global:LASTEXITCODE | Should -Be 4
                (Get-TISetupState)['tfauth']['tfauth.auth']['status'] | Should -Be 'pending'
            }
            $world.SignedIn | Should -BeFalse
        }
    }

    Context 'Fault path' {
        It 'runs install-time setup after verify and records it in the observation' {
            $bin = Join-Path $env:TOOLINSTALL_DATA_DIR 'bin-setup'
            $ident = [ordered]@{ id = 'tfdemo.identity'; kind = 'identity'; when = 'install'; description = 'set the demo identity'
                check = @(@{ command = 'git'; args = @('config', '--global', 'user.name'); expect = 'nonEmpty' })
                inputs = @(@{ name = 'userName'; prompt = 'Name'; profileKey = 'identity.name'; suggest = @('os:displayName') })
                run = @(@{ command = 'git'; args = @('config', '--global', 'user.name', '{userName}') }) }
            Set-DemoLearnedCatalog -BinDir $bin
            $learnedPath = Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json'
            $doc = Get-Content $learnedPath -Raw | ConvertFrom-Json
            $doc.tools[0] | Add-Member -NotePropertyName setup -NotePropertyValue @($ident)
            $doc | ConvertTo-Json -Depth 15 | Set-Content $learnedPath
            InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
            $fake = New-FakeRunner -BinDir $bin
            $c = New-FakeConsole -Answers @('y')
            InModuleScope ToolInstall -Parameters @{ C = $c; R = $fake.Runner } {
                $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R; $script:InstalledCommandOverride = { param($cm, $t) if ($cm -eq 'winget') { 'C:\fake\winget.exe' } }
            }
            try {
                $r = Invoke-TI -Name tfdemo
                $r.StepResults[0].Setup[0].Result | Should -Be 'ok'
                $world.Git['user.name'] | Should -Be 'Ada Lovelace'
                $obs = ((Get-Content $learnedPath -Raw | ConvertFrom-Json).tools | Where-Object id -eq 'tfdemo').observations[-1]
                $obs.setup[0].id | Should -Be 'tfdemo.identity'
                $obs.setup[0].result | Should -Be 'ok'
                (Get-Content $learnedPath -Raw) | Should -Not -Match 'Ada Lovelace'
            } finally {
                InModuleScope ToolInstall { $script:ProcessRunnerOverride = $null; $script:InstalledCommandOverride = $null }
                Remove-Item $learnedPath -ErrorAction SilentlyContinue
                InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
            }
        }
    }
}

Describe 'Setup hints on later runs' {
    BeforeAll {
        $script:hintDir = Join-Path $env:TOOLINSTALL_DATA_DIR 'hint-bin'
        New-Item -ItemType Directory $hintDir -Force | Out-Null
        Set-Content (Join-Path $hintDir 'tfhint.cmd') -Value @('@echo off', 'if "%1"=="ok" (echo hint-ok %* & exit /b 0)', 'if "%1"=="pipe" (more & exit /b 0)', 'echo hint-fail %*', 'exit /b 5')
        $script:pathBefore = $env:PATH
        $env:PATH = "$hintDir;$env:PATH"
        $script:signedIn = @{ Value = $false }
        $state = $script:signedIn
        $tool = [ordered]@{ id = 'tfhint'; name = 'TF Hint'; commands = @('tfhint'); verify = @{ type = 'exists' }
            recipes = @(@{ mechanism = 'winget'; package = 'Test.TfHint'; arch = @('any'); scopes = @('CurrentUser') })
            setup = @(@{ id = 'tfhint.auth'; kind = 'auth'; when = 'onFailure'; interactive = $true; description = 'sign in to TF Hint'
                check = @(@{ command = 'tfhint-status'; args = @() }); run = @(@{ command = 'tfhint-login'; args = @() })
                failurePatterns = @('please sign in') }) }
        @{ schema = 1; os = 'windows'; generated = '2026-12-23'; preferences = @{}; tools = @($tool) } | ConvertTo-Json -Depth 10 |
            Set-Content (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json')
        InModuleScope ToolInstall -Parameters @{ S = $state } {
            Initialize-TICatalogIndex -Force
            $script:TestSignedIn = $false
            $script:SetupCommandOverride = { param($c, $a) [pscustomobject]@{ ExitCode = [int](-not $script:TestSignedIn); StdOut = ''; StdErr = '' } }
            $script:HintOriginOverride = [System.Management.Automation.CommandOrigin]::Runspace
            $script:HintShownAt = @{}
        }
    }
    BeforeEach {
        InModuleScope ToolInstall { $script:TestSignedIn = $false }
        $script:hintConsole = New-FakeConsole
        InModuleScope ToolInstall -Parameters @{ C = $hintConsole } { $script:ConsoleAdapter = $C; $script:HintShownAt = @{} }
        Enable-TI
    }
    AfterEach {
        Disable-TI -Confirm:$false
        InModuleScope ToolInstall { $script:ConsoleAdapter = $null }
    }
    AfterAll {
        $env:PATH = $pathBefore
        InModuleScope ToolInstall { $script:SetupCommandOverride = $null; $script:HintOriginOverride = $null }
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
    }

    It 'hints once when a wrapped command fails and its check says setup is missing' {
        $null = & ([scriptblock]::Create('tfhint go'))
        $LASTEXITCODE | Should -Be 5
        ($hintConsole.State.Output -join "`n") | Should -Match "tfhint may have failed because this isn't done yet: sign in to TF Hint\. Run 'Invoke-TISetup tfhint'"
        $null = & ([scriptblock]::Create('tfhint go'))
        @($hintConsole.State.Output | Where-Object { $_ -match 'may have failed' }).Count | Should -Be 1
        (InModuleScope ToolInstall { (Get-TISetupState)['tfhint']['tfhint.auth']['status'] }) | Should -Be 'pending'
    }
    It 'says nothing when the check passes, or when the command succeeds' {
        InModuleScope ToolInstall { $script:TestSignedIn = $true }
        $null = & ([scriptblock]::Create('tfhint go'))
        $LASTEXITCODE | Should -Be 5
        InModuleScope ToolInstall { $script:TestSignedIn = $false }
        $out = & ([scriptblock]::Create('tfhint ok now'))
        $LASTEXITCODE | Should -Be 0
        ($out -join ' ') | Should -Match 'hint-ok ok now'
        $hintConsole.State.Output | Should -BeNullOrEmpty
    }
    It 'runs the real command unchanged: output, pipeline input, Get-Command' {
        $x = & ([scriptblock]::Create('tfhint ok captured'))
        ($x -join ' ') | Should -Match 'hint-ok ok captured'
        $piped = & ([scriptblock]::Create("'line-a','line-b' | tfhint pipe"))
        ($piped -join ' ') | Should -Match 'line-a.*line-b'
        (Get-Command tfhint).CommandType | Should -Be 'Application'
    }
    It 'can be turned off, and Disable-TI removes the handler' {
        InModuleScope ToolInstall { $script:HintHandlerEnabled } | Should -BeTrue
        Disable-TI -Confirm:$false
        $ExecutionContext.InvokeCommand.PostCommandLookupAction | Should -BeNullOrEmpty
        Set-TIConfig -SetupHints $false -Confirm:$false
        try {
            Enable-TI
            InModuleScope ToolInstall { $script:HintHandlerEnabled } | Should -BeFalse
        } finally { Set-TIConfig -SetupHints $true -Confirm:$false }
    }
}

Describe 'Standard users and elevation' {
    BeforeAll {
        $script:planFor = {
            param($Type, $Cmd, $Scope)
            InModuleScope ToolInstall -Parameters @{ T = $Type; C = $Cmd; S = $Scope } {
                $script:ElevationTypeOverride = $T
                $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { 'C:\fake\winget.exe' } }
                $script:SetupCommandOverride = { param($c, $a) [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } }
                try {
                    $plat = Get-TIPlatformInfo -Refresh
                    New-TIPlan -Commands $C -Scope $S -Platform $plat
                } finally {
                    $script:ElevationTypeOverride = $null; $script:InstalledCommandOverride = $null; $script:SetupCommandOverride = $null
                    $null = Get-TIPlatformInfo -Refresh
                }
            }
        }
    }
    It 'reports this session as Elevated, Limited, Standard or Unknown' {
        InModuleScope ToolInstall { Get-TIElevationType } | Should -BeIn @('Elevated', 'Limited', 'Standard', 'Unknown')
    }
    It 'warns a standard user up front that a machine-wide install needs an administrator' {
        $plan = & $planFor 'Standard' 'git' 'AllUsers'
        $plan.Steps[-1].NeedsAdministrator | Should -BeTrue
        ($plan.Warnings -join "`n") | Should -Match "Git needs an administrator\. You are signed in as a standard user"
        (InModuleScope ToolInstall -Parameters @{ P = $plan } { Format-TIPlanSummary -Plan $P }) | Should -Match 'needs an administrator'
    }
    It 'does not warn an administrator with a filtered token, or a per-user install' {
        $plan = & $planFor 'Limited' 'git' 'AllUsers'
        $plan.Steps[-1].NeedsAdministrator | Should -BeFalse
        ($plan.Warnings -join "`n") | Should -Not -Match 'needs an administrator'
        $plan = & $planFor 'Standard' 'git' 'CurrentUser'
        @($plan.Steps | Where-Object NeedsAdministrator).Count | Should -Be 0
    }
    It 'never lets the auto-consent timer or an unattended run lead into an administrator prompt' {
        $plan = & $planFor 'Standard' 'git' 'AllUsers'
        Set-TISetupProfile -Value @{ 'identity.name' = 'S'; 'identity.email' = 's@example.com' } -Confirm:$false
        $c = New-FakeConsole -Interactive $true
        $cfg = [pscustomobject]@{ AutoConsent = 'AllUsers'; AutoConsentDelaySeconds = 10; AutoConsentTrust = 'Catalog'; Unattended = $true; UnattendedAllowList = @('git') }
        InModuleScope ToolInstall -Parameters @{ C = $c; P = $plan; Cfg = $cfg } {
            $script:ConsoleAdapter = $C
            Test-TIAutoConsentEligible -Plan $P -Config $Cfg | Should -BeFalse
            $script:ConsoleAdapter = [pscustomobject]@{ IsInteractive = { $false }; CanPollKey = { $false }; FlushInput = {}; WriteLine = {}; ReadLine = {} }
            (Request-TIConsent -Plan $P -Config $Cfg).Decision | Should -Be 'NonInteractive'
            $script:ConsoleAdapter = $null
        }
        Set-TISetupProfile -Remove 'identity.name', 'identity.email' -Confirm:$false
    }
    It 'tells a standard user before machine-scope setup runs' {
        $svc = [pscustomobject]@{ id = 'tfm'; name = 'M'; commands = @('tfm'); setup = @([pscustomobject]@{
            id = 'tfm.feature'; kind = 'config'; when = 'install'; scope = 'machine'; description = 'turn on the feature'
            run = @([pscustomobject]@{ command = 'tfm'; args = @('on') }) }) }
        $c = New-FakeConsole
        InModuleScope ToolInstall -Parameters @{ C = $c; T = $svc } {
            $script:ConsoleAdapter = $C
            $script:ElevationTypeOverride = 'Standard'
            $script:SetupCommandOverride = { param($cm, $a, $i, $e) [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; Elevate = $e } }
            try {
                $null = Get-TIPlatformInfo -Refresh
                (Invoke-TISetupStep -Tool $T -Step $T.setup[0] -Force).Result | Should -Be 'ok'
                ($C.State.Output -join "`n") | Should -Match "'turn on the feature' needs an administrator"
            } finally {
                $script:ElevationTypeOverride = $null; $script:SetupCommandOverride = $null; $script:ConsoleAdapter = $null
                $null = Get-TIPlatformInfo -Refresh
            }
        }
    }
}

Describe 'Install progress' {
    BeforeAll {
        $script:progDir = Join-Path $env:TOOLINSTALL_DATA_DIR 'progress'
        New-Item -ItemType Directory $progDir -Force | Out-Null
        $script:slow = Join-Path $progDir 'slow.cmd'
        # Prints a line, waits about a second, prints more, writes to stderr, exits 3.
        Set-Content $slow -Value @('@echo off', 'echo Downloading https://example.invalid/pkg.zip', 'ping -n 2 127.0.0.1 >nul', 'echo Installing step two', 'echo careful 1>&2', 'exit /b 3')
    }

    It 'cleans a package manager line for the bar' {
        InModuleScope ToolInstall {
            Format-TIProgressLine -Line "$([char]27)[32m  Successfully verified installer hash$([char]27)[0m" | Should -Be 'Successfully verified installer hash'
            Format-TIProgressLine -Line ' - ' | Should -BeNullOrEmpty
            Format-TIProgressLine -Line '\' | Should -BeNullOrEmpty
            (Format-TIProgressLine -Line ('x' * 200)).Length | Should -Be 90
        }
    }

    It 'updates the bar with the latest line while the install runs, and keeps all output' {
        Mock -ModuleName ToolInstall Write-Progress { }
        InModuleScope ToolInstall -Parameters @{ F = $slow } {
            $r = Invoke-TIProcess -FilePath $F -Progress @{ Activity = 'ToolInstall: installing demo'; Status = '[1/2] Demo (winget Demo.Pkg)'; Percent = 0 }
            $r.ExitCode | Should -Be 3
            $r.StdOut | Should -Match 'Downloading https://example.invalid/pkg.zip'
            $r.StdOut | Should -Match 'Installing step two'
            $r.StdErr | Should -Match 'careful'
        }
        Should -Invoke -ModuleName ToolInstall Write-Progress -ParameterFilter { $Status -match '^\[1/2\] Demo \(winget Demo\.Pkg\) 0:0\d - Downloading https://example\.invalid/pkg\.zip' }
        Should -Invoke -ModuleName ToolInstall Write-Progress -ParameterFilter { $Completed }
    }

    It 'streams an elevated step''s output to the bar' -Skip:(-not $hostProtected) {
        Mock -ModuleName ToolInstall Write-Progress { }
        InModuleScope ToolInstall -Parameters @{ F = $slow } {
            $script:ElevatedStartOverride = { param($f, $a, $h) Start-Process -FilePath $f -ArgumentList $a -WindowStyle Hidden -PassThru }
            try {
                $r = Invoke-TIElevatedCaptured -FilePath (Join-Path $env:windir 'System32\cmd.exe') -Arguments @('/c', $F) -Progress @{ Activity = 'ToolInstall: installing demo'; Status = '[1/1] Demo'; Percent = 0 }
                $r.ExitCode | Should -Be 3
                $r.StdOut | Should -Match 'Installing step two'
                $r.StdErr | Should -Match 'careful'
            } finally { $script:ElevatedStartOverride = $null }
        }
        Should -Invoke -ModuleName ToolInstall Write-Progress -ParameterFilter { $Status -match 'Downloading https://example\.invalid' }
    }

    It 'passthrough leaves stdout on the terminal and still keeps stderr' {
        InModuleScope ToolInstall -Parameters @{ F = $slow } {
            $r = Invoke-TIProcess -FilePath $F -Passthrough 2>$null
            $r.ExitCode | Should -Be 3
            $r.StdOut | Should -BeNullOrEmpty
            $r.StdErr | Should -Match 'careful'
        }
    }

    It 'gives winget the terminal at an interactive console, with a step header, and captures otherwise' {
        $bin = Join-Path $env:TOOLINSTALL_DATA_DIR 'bin-progress'
        Set-DemoLearnedCatalog -BinDir $bin
        $fake = New-FakeRunner -BinDir $bin
        $seen = [System.Collections.Generic.List[bool]]::new()
        $runner = { param($f, $a, $e, $m, $p) if ("$a" -match 'install') { $seen.Add($p) }; & $fake.Runner $f $a $e $m }.GetNewClosure()
        foreach ($mode in $true, $false) {
            $c = New-FakeConsole -Answers @('y')
            InModuleScope ToolInstall -Parameters @{ C = $c; R = $runner; M = $mode } {
                $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R
                $script:InstalledCommandOverride = { param($cm, $t) $null }; $script:InstallPassthroughOverride = $M
            }
            try {
                $null = Invoke-TI -Name tfdemo
                $header = @($c.State.Output | Where-Object { $_ -match '^ToolInstall: \[1/1\] TF Demo \(winget Test\.TfDemo\)$' }).Count
                $header | Should -Be ([int]$mode)
            } finally {
                InModuleScope ToolInstall { $script:ProcessRunnerOverride = $null; $script:InstalledCommandOverride = $null; $script:InstallPassthroughOverride = $null; $script:ConsoleAdapter = $null }
            }
            Remove-Item (Join-Path $bin 'tfdemo.cmd') -ErrorAction SilentlyContinue
            Set-DemoLearnedCatalog -BinDir $bin
        }
        @($seen) | Should -Be @($true, $false)
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
    }
}

Describe 'Windows PowerShell and PowerShell 7 compatibility' {
    It 'keeps module files ASCII, because Windows PowerShell reads files without a BOM as ANSI' {
        Get-ChildItem (Join-Path $RepoRoot 'ToolInstall') -Recurse -Include *.ps1, *.psm1, *.psd1 | ForEach-Object {
            [regex]::IsMatch([Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($_.FullName)), '[^\x00-\x7F]') | Should -BeFalse -Because $_.Name
        }
    }
    It 'passes awkward arguments to a process unchanged, directly and as one command line' {
        $echo = Join-Path $env:TOOLINSTALL_DATA_DIR 'echo args.ps1'
        Set-Content -LiteralPath $echo -Value 'foreach ($a in $args) { "<$a>" }'
        InModuleScope ToolInstall -Parameters @{ Echo = $echo } {
            $values = @('plain', 'two words', 'q"uote', 'trail\', 'sp trail\', 'back\"slash', 'a\\b c')
            $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Echo) + $values
            $expected = @($values | ForEach-Object { "<$_>" })
            $r = Invoke-TIProcess -FilePath (Get-TIHostPath) -Arguments $all
            @($r.StdOut.Trim() -split '\r?\n') | Should -Be $expected
            $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-TIHostPath))
            $psi.Arguments = ConvertTo-TICommandLine -Arguments $all
            $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true
            $p = [System.Diagnostics.Process]::Start($psi)
            @($p.StandardOutput.ReadToEnd().Trim() -split '\r?\n') | Should -Be $expected
        }
    }
    It 'lets only the current user open the elevation pipe' {
        InModuleScope ToolInstall {
            $server = New-TIPipeServer -Name ('tf-test-' + [guid]::NewGuid().ToString('N'))
            try {
                $acl = if ($PSVersionTable.PSVersion.Major -lt 6) { $server.GetAccessControl() } else { [System.IO.Pipes.PipesAclExtensions]::GetAccessControl($server) }
                $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
                $rules.Count | Should -Be 1
                $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
                $rules[0].IdentityReference.Value | Should -BeIn @($id.User.Value, $id.Owner.Value)
            } finally { $server.Dispose() }
        }
    }
    It 'reads JSON into nested hashtables and round-trips non-ASCII setup answers' {
        $name = 'Jos' + [char]0xE9
        InModuleScope ToolInstall -Parameters @{ N = $name } {
            $h = ConvertFrom-TIJsonHashtable -Json '{"a":{"b":[1]},"e":[],"n":null}'
            $h['a'] | Should -BeOfType [System.Collections.IDictionary]
            , $h['a']['b'] | Should -BeOfType [array]
            , $h['e'] | Should -BeOfType [array]
            $h.ContainsKey('n') | Should -BeTrue
        }
        $out = Join-Path $env:TOOLINSTALL_DATA_DIR 'exported.json'
        try {
            Set-TISetupProfile -Value @{ 'test.name' = $name }
            (Get-TISetupProfile | Out-String) | Should -Match $name
            Export-TISetupProfile -Path $out
            [IO.File]::ReadAllBytes($out)[0] | Should -Be 0x7B   # no BOM
            Set-TISetupProfile -Remove 'test.name'
            Import-TISetupProfile -Path $out
            InModuleScope ToolInstall { (Get-TISetupProfileData)['test.name'] } | Should -Be $name
        } finally { Set-TISetupProfile -Remove 'test.name' }
    }
    It 'keeps a profile''s encoding and bytes when it edits the managed block' {
        $old = $env:TOOLINSTALL_PROFILE_PATH
        $env:TOOLINSTALL_PROFILE_PATH = Join-Path $env:TOOLINSTALL_DATA_DIR 'enc-profile.ps1'
        try {
            $text = '# caf' + [char]0xE9 + "`r`n"
            $latin = [Text.Encoding]::GetEncoding(28591)
            foreach ($enc in [Text.UTF8Encoding]::new($false), [Text.UTF8Encoding]::new($true), [Text.UnicodeEncoding]::new($false, $true), $latin) {
                [IO.File]::WriteAllText($env:TOOLINSTALL_PROFILE_PATH, $text, $enc)
                $before = [IO.File]::ReadAllBytes($env:TOOLINSTALL_PROFILE_PATH)
                InModuleScope ToolInstall {
                    Set-TIProfileBlock -Lines @('Get-Date') | Should -BeTrue
                    Test-TIProfileBlockLine -Line 'Get-Date' | Should -BeTrue
                    Set-TIProfileBlock -Lines @() | Should -BeTrue
                }
                [IO.File]::ReadAllBytes($env:TOOLINSTALL_PROFILE_PATH) | Should -Be $before
            }
        } finally { $env:TOOLINSTALL_PROFILE_PATH = $old }
    }
    It 'says -SuggestOnly is unavailable before PowerShell 7.4 and changes nothing' -Skip:($PSVersionTable.PSVersion -ge [version]'7.4') {
        Enable-TI -SuggestOnly -ErrorAction SilentlyContinue -ErrorVariable err
        "$err" | Should -Match 'needs PowerShell 7\.4'
        InModuleScope ToolInstall { $script:HandlerEnabled | Should -BeFalse }
    }
}

Describe 'Install-Tool' {
    BeforeEach {
        $script:bin = Join-Path $env:TOOLINSTALL_DATA_DIR ('bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $script:extra = @(foreach ($n in 'one', 'two') {
            [ordered]@{
                id = "tf$n"; name = "TF $n"; category = 'test'; commands = @('tfdemo', 'tfshared'); commandsSource = 'curated'
                verify = @{ type = 'exists'; command = 'tfdemo' }
                recipes = @(@{ mechanism = 'winget'; package = "Test.$n"; source = 'winget'; requires = @(); arch = @('any'); scopes = @('AllUsers'); minOS = $null
                    path = @{ hints = @($bin); persist = 'installer' } })
                observations = @()
            }
        })
        Set-DemoLearnedCatalog -BinDir $bin -ExtraTools $extra
        $script:fake = New-FakeRunner -BinDir $bin
        $script:con = New-FakeConsole   # no answers: any prompt would decline
        $script:pathBefore = $env:PATH
        InModuleScope ToolInstall -Parameters @{ R = $fake.Runner; C = $con } {
            $script:ProcessRunnerOverride = $R; $script:ConsoleAdapter = $C
            $script:InstalledCommandOverride = { param($c, $t) $null }
        }
    }
    AfterEach {
        $env:PATH = $pathBefore
        InModuleScope ToolInstall { $script:ProcessRunnerOverride = $null; $script:InstalledCommandOverride = $null; $script:ConsoleAdapter = $null }
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR '*') -Include learned.json, config.json, no-policy.json -ErrorAction SilentlyContinue
        InModuleScope ToolInstall { Initialize-TICatalogIndex -Force; $null = Get-TIEffectiveConfig -Refresh }
    }

    It 'installs exactly the named tools without a prompt, although they share a command' {
        $r = @(Install-Tool -ID tfdemo, tfone, tftwo -WarningAction SilentlyContinue)
        $r.Id | Should -Be @('tfdemo', 'tfone', 'tftwo')
        $r.Status | Should -Be @('Installed', 'Installed', 'Installed')
        $con.State.Prompts.Count | Should -Be 0
        $pk = @($fake.Log | ForEach-Object { $_.Arguments } | Where-Object { $_ -like 'Test.*' })
        $pk | Should -Be @('Test.TfDemo', 'Test.one', 'Test.two')
        $h = @(Get-TIHistory -Last 1)
        $h[0].consentMode | Should -Be 'Explicit'
        InModuleScope ToolInstall { Get-TILearnedPreference -Command tfdemo } | Should -BeNullOrEmpty
    }
    It 'works in a non-interactive session' {
        $quiet = New-FakeConsole -Interactive $false
        InModuleScope ToolInstall -Parameters @{ C = $quiet } { $script:ConsoleAdapter = $C }
        (Install-Tool tfdemo).Status | Should -Be 'Installed'
    }
    It 'uses the other scope with a warning, unless -Scope was given' {
        $r = Install-Tool tfone -WarningVariable w -WarningAction SilentlyContinue
        $r.Scope | Should -Be 'AllUsers'
        "$w" | Should -Match 'does not support CurrentUser scope\. Using instead: AllUsers'
        $fake.Log.Clear()
        Install-Tool tftwo -Scope CurrentUser -ErrorAction SilentlyContinue -ErrorVariable e | Should -BeNullOrEmpty
        "$e" | Should -Match "Available in 'AllUsers' scope"
        $fake.Log.Count | Should -Be 0
    }
    It 'reports an unknown id and still installs the rest' {
        $r = @('nosuchtool', 'tfshared', 'tfdemo' | Install-Tool -ErrorAction SilentlyContinue -ErrorVariable e)
        $r.Id | Should -Be @('tfdemo')
        "$e" | Should -Match "no catalog tool with the id 'nosuchtool'"
        "$e" | Should -Match "'tfshared'; use one of these ids: tfone, tftwo"
    }
    It 'accepts a command name that only one tool provides' {
        (Install-Tool tfdemo2).Id | Should -Be 'tfdemo'
    }
    It 'tries again after an earlier failure' {
        $failing = New-FakeRunner -BinDir $bin -InstallExit 1603
        InModuleScope ToolInstall -Parameters @{ R = $failing.Runner } { $script:ProcessRunnerOverride = $R }
        Install-Tool tfdemo -Scope CurrentUser -ErrorAction SilentlyContinue -WarningAction SilentlyContinue | Should -BeNullOrEmpty
        (Resolve-TI -Name tfdemo2 -Scope CurrentUser).CanProceed | Should -BeFalse
        InModuleScope ToolInstall -Parameters @{ R = $fake.Runner } { $script:ProcessRunnerOverride = $R }
        (Install-Tool tfdemo -Scope CurrentUser).Status | Should -Be 'Installed'
    }
    It 'gets past the start failure 0.2.0 recorded for wt, and reports the missing winget' {
        InModuleScope ToolInstall {
            $script:CachedPlatformInfo.IsElevated = $false
            $t = $script:ToolIdIndex['windows-terminal']
            $msg = "Install of 'Windows Terminal' (winget Microsoft.WindowsTerminal) failed with exit code -1. Exception calling `"Start`" with `"1`" argument(s): `"An error occurred trying to start process 'winget' with working directory 'C:\x'. The system cannot find the file specified.`""
            $null = Add-TIObservation -Tool $t -Recipe $t.recipes[0] -Result failed -Scope CurrentUser -ErrorMessage $msg
        }
        (Resolve-TI -Name wt -Scope CurrentUser).Reason | Should -Match 'needs winget'
        Install-Tool wt -ErrorAction SilentlyContinue -ErrorVariable e | Should -BeNullOrEmpty
        "$e" | Should -Match "(?m)^  Problem:  Installing 'wt' needs winget .*`r?`n +In an administrator PowerShell, run:`r?`n +Install-Module .*`r?`n +Repair-WinGetPackageManager -AllUsers`r?`n"
        "$e" | Should -Match "1\. Open PowerShell as administrator and run: Install-Tool 'wt'"
    }
    It 'adds winget without a prompt in an administrator session, then installs the tool' {
        Set-DemoLearnedCatalog -BinDir $bin -Requires winget
        $apps = Join-Path $env:TOOLINSTALL_DATA_DIR 'fakeapps'
        New-Item -ItemType Directory (Join-Path $apps 'Microsoft\WindowsApps') -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $apps 'Microsoft\WindowsApps\winget.exe'), [byte[]]@())   # like an app alias: nothing to read
        $oldLocal = $env:LOCALAPPDATA; $env:LOCALAPPDATA = $apps
        $was = InModuleScope ToolInstall { $script:CachedPlatformInfo.IsElevated; $script:CachedPlatformInfo.IsElevated = $true }
        try {
            $r = Install-Tool tfdemo -Scope CurrentUser
            $r.Status | Should -Be 'Installed'
            $con.State.Prompts.Count | Should -Be 0
            $fake.Log[0].Arguments | Should -Contain '-EncodedCommand'
            @($fake.Log | Where-Object { $_.Arguments -contains 'Test.TfDemo' }).Count | Should -Be 1
            (Get-Content (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json') -Raw) | Should -Not -Match 'winget-bootstrap'
        } finally {
            $env:LOCALAPPDATA = $oldLocal
            InModuleScope ToolInstall -Parameters @{ W = $was } { $script:CachedPlatformInfo.IsElevated = $W }
        }
    }
    It 'skips a tool that is already installed' {
        InModuleScope ToolInstall { $script:InstalledCommandOverride = { param($c, $t) 'C:\x\tfdemo.exe' } }
        (Install-Tool tfdemo).Status | Should -Be 'AlreadyInstalled'
        $fake.Log.Count | Should -Be 0
    }
    It 'installs nothing with -WhatIf' {
        Install-Tool tfdemo -WhatIf | Should -BeNullOrEmpty
        $fake.Log.Count | Should -Be 0
    }
    It 'overrides the user''s NeverFault list but not policy, for any command of the tool' {
        $null = Set-TIConfig -NeverFault @('tfdemo')
        (Install-Tool tfdemo).Status | Should -Be 'Installed'
        $fake.Log.Clear()
        '{"DenyCommands":["tfdemo2"]}' | Set-Content -LiteralPath $env:TOOLINSTALL_POLICY_PATH
        Install-Tool tfdemo -ErrorAction SilentlyContinue -ErrorVariable e | Should -BeNullOrEmpty
        "$e" | Should -Match 'DenyCommands'
        $fake.Log.Count | Should -Be 0
    }
    It 'reports why an install failed' {
        $failing = New-FakeRunner -BinDir $bin -InstallExit 1603
        InModuleScope ToolInstall -Parameters @{ R = $failing.Runner } { $script:ProcessRunnerOverride = $R }
        Install-Tool tfdemo -ErrorAction SilentlyContinue -ErrorVariable e -WarningAction SilentlyContinue | Should -BeNullOrEmpty
        "$e" | Should -Match 'exit code 1603'
    }
}

Describe 'Notepad++ in place of a missing Notepad' {
    BeforeEach {
        $env:TOOLINSTALL_PROFILE_PATH = Join-Path $env:TOOLINSTALL_DATA_DIR 'np-profile.ps1'
        Set-Content -LiteralPath $env:TOOLINSTALL_PROFILE_PATH -Value '# mine'
        $script:pathBefore = $env:PATH
        $script:npDir = Join-Path $env:TOOLINSTALL_DATA_DIR 'Notepad++'
        New-Item -ItemType Directory $npDir -Force | Out-Null
        $script:world = @{ Notepad = $null; Npp = $null; Installs = 0; Inits = [System.Collections.Generic.List[string]]::new() }
        $con = New-FakeConsole -Answers @('y'); $script:npCon = $con
        InModuleScope ToolInstall -Parameters @{ W = $world; D = $npDir; C = $con } {
            $world = $W; $dir = $D; $exe = Join-Path $D 'notepad++.exe'   # GetNewClosure captures locals only
            $script:ConsoleAdapter = $C
            $script:InstalledCommandOverride = { param($c, $t) switch ($c) { 'winget' { 'winget' } 'notepad' { $world.Notepad } 'notepad++' { $world.Npp } } }.GetNewClosure()
            $script:ProcessRunnerOverride = { param($f, $a) if ("$a" -match 'Notepad\+\+\.Notepad\+\+') { $world.Installs++; $world.Npp = $exe }; [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; Elevated = $false } }.GetNewClosure()
            $script:SessionInitOverride = { param($l) $world.Inits.Add($l); $true }.GetNewClosure()
            Mock Find-TIBinary { [pscustomobject]@{ Path = $exe; Source = 'hints'; Directories = @($dir) } }.GetNewClosure()
            Mock Invoke-TIVerifyCommand { [pscustomobject]@{ Passed = $true; BinArch = 'x64'; Runtime = $null; ToolVersion = '8'; Error = $null } }
            Mock Add-TIPersistentPath { @() }
        }
        $script:profileText = { Get-Content -LiteralPath $env:TOOLINSTALL_PROFILE_PATH -Raw }
    }
    AfterEach {
        $env:PATH = $pathBefore
        InModuleScope ToolInstall { $script:ConsoleAdapter = $null; $script:InstalledCommandOverride = $null; $script:ProcessRunnerOverride = $null; $script:SessionInitOverride = $null }
        Remove-Item $env:TOOLINSTALL_PROFILE_PATH, (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        Remove-Item Env:TOOLINSTALL_PROFILE_PATH -ErrorAction SilentlyContinue
        InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
    }
    It 'typed: says what it will do before asking, installs, and adds the alias' {
        $r = Invoke-TI -Name notepad -Scope AllUsers
        $r.Path | Should -BeLike '*notepad++.exe'
        $world.Installs | Should -Be 1
        $out = $npCon.State.Output -join "`n"
        $out | Should -Match 'notepad is not on this machine.*Notepad\+\+ will be installed in its place'
        $out | Should -Match 'then: make notepad start Notepad\+\+'
        $out | Should -Match "'notepad' now starts Notepad\+\+"
        & $profileText | Should -Match '(?s)# mine.*Set-Alias -Name notepad -Value notepad\+\+'
        $world.Inits.Count | Should -Be 1
    }
    It 'declined: installs nothing and leaves the profile alone' {
        $c = New-FakeConsole -Answers @('n')
        InModuleScope ToolInstall -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        { Invoke-TI -Name notepad -Scope AllUsers } | Should -Throw
        $world.Installs | Should -Be 0
        & $profileText | Should -Not -Match 'Set-Alias'
    }
    It 'Install-Tool notepad tells the user and does the same without a prompt' {
        $r = Install-Tool notepad -WarningVariable w -WarningAction SilentlyContinue
        $r.Id | Should -Be 'notepadplusplus'
        $r.Status | Should -Be 'Installed'
        "$w" | Should -Match 'notepad is not on this machine.*Using instead: Notepad\+\+'
        $npCon.State.Prompts.Count | Should -Be 0
        & $profileText | Should -Match 'Set-Alias -Name notepad'
    }
    It 'uses a Notepad++ that is already installed, and only adds the alias' {
        $world.Npp = Join-Path $npDir 'notepad++.exe'
        (Invoke-TI -Name notepad).Path | Should -BeLike '*notepad++.exe'
        $world.Installs | Should -Be 0
        $npCon.State.Prompts.Count | Should -Be 0
        ($npCon.State.Output -join "`n") | Should -Match 'Using Notepad\+\+ instead'
        & $profileText | Should -Match 'Set-Alias -Name notepad'
        ($env:PATH -split ';') | Should -Contain $npDir
    }
    It 'makes no alias and installs nothing for notepad where Notepad exists' {
        $world.Notepad = 'C:\Windows\System32\notepad.exe'
        $r = Install-Tool notepad
        $r.Status | Should -Be 'AlreadyInstalled'
        $r.Path | Should -Be 'C:\Windows\System32\notepad.exe'
        $world.Installs | Should -Be 0
        (Resolve-TI -Name notepad).Reason | Should -Match 'already on this machine'
        $null = Install-Tool notepadplusplus -WarningAction SilentlyContinue
        $world.Installs | Should -Be 1
        & $profileText | Should -Not -Match 'Set-Alias'
    }
    It 'changes nothing with -WhatIf' {
        $world.Npp = Join-Path $npDir 'notepad++.exe'
        $null = Install-Tool notepad -WhatIf -WarningAction SilentlyContinue
        & $profileText | Should -Not -Match 'Set-Alias'
    }
    It 'the profile line makes the alias only when Notepad is missing' {
        $line = InModuleScope ToolInstall { ($script:ToolIdIndex['notepadplusplus'].setup | Where-Object unlessCommand).sessionInit }
        $hostExe = InModuleScope ToolInstall { Get-TIHostPath }
        $show = "; $line; if (Test-Path Alias:notepad) { (Get-Alias notepad).Definition } else { 'none' }"
        & $hostExe -NoProfile -Command ("`$env:PATH = 'C:\nowhere'" + $show) | Should -Be 'notepad++'
        New-Item -ItemType File (Join-Path $npDir 'notepad.exe') -Force | Out-Null
        & $hostExe -NoProfile -Command ("`$env:PATH = '$npDir'" + $show) | Should -Be 'none'
        Remove-Item (Join-Path $npDir 'notepad.exe')
    }
}

Describe 'Search results saved after an attempt' {
    BeforeAll {
        function Set-SavedSearchResult([string]$Command, [string]$Result, [hashtable]$Preferences = @{}) {
            $arch = InModuleScope ToolInstall { (Get-TIPlatformInfo).NativeArch }   # results from another architecture do not count
            $tool = @{
                id = 'dichromate-browser'; name = 'Dichromate'; category = 'discovered'; commands = @($Command); commandsSource = 'manifest'
                verify = @{ type = 'exists'; command = $Command }
                recipes = @(@{ mechanism = 'winget'; package = 'Dichromate.Browser'; source = 'winget'; requires = @('winget'); arch = @($arch); scopes = @(); minOS = $null
                        path = @{ hints = @(); persist = 'manager' }; provenance = @{ source = 'index'; publisher = 'The Dichromate Authors'; checked = '2026-12-26' } })
                observations = @(@{ date = '2026-12-26'; osVersion = '10.0.28000.0'; arch = $arch; scope = 'AllUsers'; mechanism = 'winget'; package = 'Dichromate.Browser'; result = $Result; catalogVersion = '2026.12.26' })
            }
            @{ schema = 1; os = 'windows'; generated = '2026-12-26'; preferences = $Preferences; tools = @($tool) } | ConvertTo-Json -Depth 10 |
                Set-Content (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json')
            InModuleScope ToolInstall { Initialize-TICatalogIndex -Force; $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { 'winget' } } }
        }
    }
    AfterAll {
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        InModuleScope ToolInstall { $script:InstalledCommandOverride = $null; Initialize-TICatalogIndex -Force }
    }
    It 'do not compete with the catalog for a command (scope <_>)' -ForEach 'CurrentUser', 'AllUsers' {
        Set-SavedSearchResult -Command chrome -Result failed
        $p = Resolve-TI -Name chrome -Scope $_
        $p.IsAmbiguous | Should -BeFalse
        @($p.Steps.Package) | Should -Not -Contain 'Dichromate.Browser'
        if ($_ -eq 'AllUsers') { $p.Steps.Package | Should -Be 'Google.Chrome' } else { $p.ScopeFallback.AlternateScope | Should -Be 'AllUsers' }
    }
    It 'stay available when the user chose them' {
        Set-SavedSearchResult -Command chrome -Result ok -Preferences @{ chrome = 'dichromate-browser' }
        (Resolve-TI -Name chrome -Scope AllUsers).Steps[0].Package | Should -Be 'Dichromate.Browser'
    }
    It 'keep the trust of a search until they have worked, and let winget choose the architecture' {
        Set-SavedSearchResult -Command tfunlisted -Result failed
        $s = (Resolve-TI -Name tfunlisted -Scope CurrentUser).Steps[0]
        $s.Trust | Should -Be 'Index'
        $s.Arch | Should -Be 'any'
        Set-SavedSearchResult -Command tfunlisted -Result ok
        (Resolve-TI -Name tfunlisted -Scope CurrentUser).Steps[0].Trust | Should -Be 'Catalog'
    }
    It 'are not recorded with an architecture nobody checked' {
        InModuleScope ToolInstall {
            $c = New-TISyntheticCandidate -CommandName x -Mechanism winget -Package A.B -DisplayName B -Source winget -Publisher P -ResolverSource Index -Trust Index -Platform (Get-TIPlatformInfo)
            $c.Tool.recipes[0].arch | Should -Be 'any'
            (Get-TIInstallCommandSpec -Recipe $c.Tool.recipes[0] -Scope CurrentUser -Arch any).Arguments | Should -Not -Contain '--architecture'
        }
    }
}

Describe 'Failure reports' {
    BeforeEach {
        $script:bin = Join-Path $env:TOOLINSTALL_DATA_DIR ('bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        Set-DemoLearnedCatalog -BinDir $bin
        $script:pathBefore = $env:PATH
        $script:opened = [System.Collections.Generic.List[string]]::new()
        $list = $opened   # GetNewClosure captures local variables only
        $open = { param($u) $list.Add($u) }.GetNewClosure()
        # Fails like an installer that prints things that must not be published.
        $runner = {
            param($f, $a)
            if ("$a" -match '^install') {
                return [pscustomobject]@{ ExitCode = -1978335212; StdOut = "Downloading https://cdn.example/x.zip?sig=SUPERSIG`nfrom $env:USERPROFILE\Downloads"; StdErr = "failed for $env:USERNAME on $env:COMPUTERNAME, mail a.b@example.com, token=abc123secret ghp_abcdefghijklmnop1234"; Elevated = $false }
            }
            [pscustomobject]@{ ExitCode = 0; StdOut = "https://github.com/jpsnover/ToolInstall/issues/42`n"; StdErr = ''; Elevated = $false }
        }
        InModuleScope ToolInstall -Parameters @{ O = $open; R = $runner } {
            $script:OpenUrlOverride = $O; $script:ProcessRunnerOverride = $R
            $script:InstalledCommandOverride = { param($c, $t) $null }
        }
        function Invoke-Failing([string[]]$Answers) {
            $c = New-FakeConsole -Answers (@('y') + $Answers)   # the first yes is consent to install
            InModuleScope ToolInstall -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
            try { Invoke-TI -Name tfdemo -Scope CurrentUser -WarningAction SilentlyContinue } catch { $c.State | Add-Member Thrown $_ }
            $c.State
        }
    }
    AfterEach {
        $env:PATH = $pathBefore
        InModuleScope ToolInstall { $script:ProcessRunnerOverride = $null; $script:InstalledCommandOverride = $null; $script:ConsoleAdapter = $null }
        Block-TIIssueTraffic
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'failures') -Recurse -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR '*') -Include learned.json, config.json, no-policy.json -ErrorAction SilentlyContinue
        InModuleScope ToolInstall { Initialize-TICatalogIndex -Force; $null = Get-TIEffectiveConfig -Refresh }
    }

    It 'gives every data file a version' {
        foreach ($f in Get-ChildItem (Join-Path $RepoRoot 'ToolInstall/Catalog') -Filter *.json) {
            ((Get-Content $f.FullName -Raw | ConvertFrom-Json).version -as [version]) | Should -Not -BeNullOrEmpty -Because $f.Name
        }
    }
    It 'saves the versions, platform, command and error, without personal data' {
        $s = Invoke-Failing @('y', 'n')
        $s.Thrown.Exception | Should -BeOfType [System.Management.Automation.CommandNotFoundException]
        $f = @(Get-TIFailure)
        $f.Count | Should -Be 1
        $f[0].Title | Should -Match '^Install failed: tfdemo \(winget Test\.TfDemo\), exit -1978335212 \(0x8A150014\) on (x64|arm64)$'
        $r = $f[0].Report
        $catalog = (Get-Content (Join-Path $RepoRoot 'ToolInstall/Catalog/windows.json') -Raw | ConvertFrom-Json).version
        $module = (Get-Module ToolInstall).Version
        foreach ($want in "| ToolInstall | ``$module``", "| Catalog | ``$catalog (bundled, sha256 ", '| OS | `Windows ', 'build ', '| Architecture | `', '| PowerShell | `', 'install --id Test.TfDemo --exact', '-> exit -1978335212', '"package":"Test.TfDemo"', $f[0].Fingerprint, 'https://cdn.example/x.zip?<query>') {
            $r.Contains($want) | Should -BeTrue -Because "the report should hold: $want"
        }
        foreach ($no in 'SUPERSIG', 'a.b@example.com', 'abc123secret', 'ghp_', "\$env:USERNAME\", "for $env:USERNAME", "on $env:COMPUTERNAME") {
            $r.Contains($no) | Should -BeFalse -Because "the report must not hold: $no"
        }
    }
    It 'sends nothing until the shown report is approved' {
        foreach ($answers in @('n'), @('y', 'n'), @()) {
            $s = Invoke-Failing $answers
            $opened.Count | Should -Be 0
            Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'failures') -Recurse
            Set-DemoLearnedCatalog -BinDir $bin
        }
        $s = Invoke-Failing @('y', 'y')
        $opened.Count | Should -Be 1
        $opened[0] | Should -Match '^https://github\.com/jpsnover/ToolInstall/issues/new\?title='
        $opened[0].Length | Should -BeLessOrEqual 7500
        ($s.Output -join "`n").Contains((Get-TIFailure)[0].Report) | Should -BeTrue
    }
    It 'asks once for the same failure, and never again after X' {
        (Invoke-Failing @('n')).Prompts | Should -HaveCount 2
        Set-DemoLearnedCatalog -BinDir $bin
        (Invoke-Failing @('n')).Prompts | Should -HaveCount 1
        Remove-Item (Join-Path $env:TOOLINSTALL_DATA_DIR 'failures') -Recurse
        Set-DemoLearnedCatalog -BinDir $bin
        $null = Invoke-Failing @('x')
        (Get-TIConfig).IssueReports | Should -Be 'Off'
    }
    It 'files through gh when it is signed in, and stops at an existing issue' {
        $null = Invoke-Failing @('n')
        InModuleScope ToolInstall { $script:GhSignedInOverride = $true }
        $r = Submit-TIIssue -Force
        $r.Status | Should -Be 'reported'
        $r.Url | Should -Be 'https://github.com/jpsnover/ToolInstall/issues/42'
        InModuleScope ToolInstall { $script:IssueSearchOverride = { param($fp) if ($fp -match '^ti[0-9a-f]{12}$') { 'https://github.com/jpsnover/ToolInstall/issues/7' } } }
        (Submit-TIIssue -Force).Url | Should -Be 'https://github.com/jpsnover/ToolInstall/issues/7'
        $opened.Count | Should -Be 0
    }
    It 'Submit-TIIssue needs approval, and policy can forbid it' {
        $null = Invoke-Failing @('n')
        $q = New-FakeConsole -Interactive $false
        InModuleScope ToolInstall -Parameters @{ C = $q } { $script:ConsoleAdapter = $C }
        Submit-TIIssue -ErrorAction SilentlyContinue -ErrorVariable e | Should -BeNullOrEmpty
        "$e" | Should -Match 'nobody is here'
        '{"ForbidIssueReports":true}' | Set-Content -LiteralPath $env:TOOLINSTALL_POLICY_PATH
        Submit-TIIssue -Force -ErrorAction SilentlyContinue -ErrorVariable e | Should -BeNullOrEmpty
        "$e" | Should -Match 'policy'
        $opened.Count | Should -Be 0
    }
    It 'Install-Tool does not ask, and says how to report' {
        $c = New-FakeConsole -Answers @('y', 'y')
        InModuleScope ToolInstall -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        Install-Tool tfdemo -Scope CurrentUser -ErrorAction SilentlyContinue -ErrorVariable e -WarningAction SilentlyContinue
        $c.State.Prompts.Count | Should -Be 0
        "$e" | Should -Match "Submit-TIIssue $((Get-TIFailure)[0].Id)"
    }
    It 'does not offer to report what the project cannot fix' {
        InModuleScope ToolInstall {
            Test-TITransientExit -Mechanism winget -ExitCode 0x8A15010C | Should -BeTrue   # cancelled
            Test-TITransientExit -Mechanism winget -ExitCode 0x8A150107 | Should -BeTrue   # no network
            Test-TITransientExit -Mechanism winget -ExitCode 0x8A150014 | Should -BeFalse  # package not found
            Test-TITransientExit -Mechanism npm -ExitCode 1 | Should -BeFalse
        }
    }
    It 'reports an unexpected ToolInstall error with its stack' {
        InModuleScope ToolInstall { $script:ProcessRunnerOverride = { throw [System.InvalidOperationException]::new('kaboom') } }
        $s = Invoke-Failing @('n')
        $s.Thrown.Exception.Message | Should -Match 'kaboom'
        $f = (Get-TIFailure)[0]
        $f.Title | Should -Match '^ToolInstall error: tfdemo'
        $f.Report | Should -Match '(?s)kaboom.*\*\*Stack\*\*.*Invoke-TI'
    }
    It 'keeps the top and the fingerprint when a report is too long for a link' {
        InModuleScope ToolInstall {
            $f = [pscustomobject]@{ title = 'T'; body = 'TOPLINE ' + ('x y ' * 5000) + ' tfabcdef123456'; detail = 'z' * 9000 }
            $l = Get-TIIssueUrl -Failure $f
            $l.Complete | Should -BeFalse
            $l.Url.Length | Should -BeLessOrEqual 7500
            $l.Url | Should -Match 'TOPLINE.*tfabcdef123456'
        }
    }
    It 'takes errors from a UTF-16 installer log written during the install' {
        $dir = Join-Path $env:TOOLINSTALL_DATA_DIR 'logs'
        New-Item -ItemType Directory $dir -Force | Out-Null
        $lines = @('Error 1722. There is a problem') + (1..100 | ForEach-Object { "Property $_" })
        [IO.File]::WriteAllLines((Join-Path $dir 'Pkg-1.log'), [string[]]$lines, [Text.Encoding]::Unicode)
        InModuleScope ToolInstall -Parameters @{ D = $dir } {
            $t = Get-TIInstallerLogs -SinceUtc ([DateTime]::UtcNow.AddMinutes(-1)) -Directory $D
            $t | Should -Match 'Error 1722'
            $t | Should -Match 'Property 100'
            Get-TIInstallerLogs -SinceUtc ([DateTime]::UtcNow.AddMinutes(5)) -Directory $D | Should -BeNullOrEmpty
        }
    }
    It 'prefers the higher catalog version, and retries a recipe that failed with another one' {
        InModuleScope ToolInstall {
            $a = [pscustomobject]@{ version = '2026.12.26.1'; generated = '2026-12-26' }
            $b = [pscustomobject]@{ version = '2026.12.26'; generated = '2026-12-26' }
            Test-TINewerCatalog -A $a -B $b | Should -BeTrue
            Test-TINewerCatalog -A $b -B $a | Should -BeFalse
            Test-TINewerCatalog -A ([pscustomobject]@{ generated = '2027-01-01' }) -B $b | Should -BeTrue
        }
        $null = Invoke-Failing @('n')
        (Resolve-TI -Name tfdemo -Scope CurrentUser).CanProceed | Should -BeFalse
        $p = Join-Path $env:TOOLINSTALL_DATA_DIR 'learned.json'
        $j = Get-Content $p -Raw | ConvertFrom-Json
        ($j.tools | Where-Object id -eq 'tfdemo').observations[0].catalogVersion = '2020.1.1'
        $j | ConvertTo-Json -Depth 15 | Set-Content $p
        InModuleScope ToolInstall { Initialize-TICatalogIndex -Force }
        (Resolve-TI -Name tfdemo -Scope CurrentUser).CanProceed | Should -BeTrue
    }
}
Describe 'Release build' {
    It 'inlines every script into one module that exports the same commands' -Skip:(-not (Get-Command pwsh -CommandType Application -ErrorAction Ignore)) {
        $out = Join-Path $env:TOOLINSTALL_DATA_DIR 'build\ToolInstall'
        $null = pwsh -NoProfile -File (Join-Path $RepoRoot 'Scripts/Build-Module.ps1') -OutputPath $out   # the build needs PowerShell 7
        Test-Path (Join-Path $out 'Private') | Should -BeFalse
        Test-Path (Join-Path $out 'Catalog/windows.setup.json') | Should -BeTrue
        $built = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -NonInteractive -Command "`$env:TOOLINSTALL_DATA_DIR = '$($env:TOOLINSTALL_DATA_DIR)\build-data'; Import-Module '$out\ToolInstall.psd1'; (Get-Command -Module ToolInstall).Name | Sort-Object; (Get-TIRecipe -Command git).setup[0].id"
        $expected = @((Get-Command -Module ToolInstall).Name | Sort-Object) + 'git.identity'
        $built | Should -Be $expected
    }
}
