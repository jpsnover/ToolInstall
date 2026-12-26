#Requires -Version 5.1
# Pester 5+ tests for the ToolFault module. Nothing here touches a real package manager:
# installs go through $script:ProcessRunnerOverride, prompts through $script:ConsoleAdapter,
# and all user state lives under TestDrive via TOOLFAULT_DATA_DIR / TOOLFAULT_POLICY_PATH.

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:ModulePath = Join-Path $RepoRoot 'ToolFault/ToolFault.psd1'
    $env:TOOLFAULT_DATA_DIR = Join-Path ([IO.Path]::GetTempPath()) ("tf-tests-" + [guid]::NewGuid().ToString('N'))
    $env:TOOLFAULT_POLICY_PATH = Join-Path $env:TOOLFAULT_DATA_DIR 'no-policy.json'
    New-Item -ItemType Directory -Path $env:TOOLFAULT_DATA_DIR -Force | Out-Null
    Import-Module $ModulePath -Force
    # No test may search GitHub, sign in or open a browser.
    function Block-ToolFaultIssueTraffic {
        InModuleScope ToolFault {
            $script:IssueSearchOverride = { $null }; $script:GhSignedInOverride = $false; $script:OpenUrlOverride = { throw 'a test opened a browser' }
        }
    }
    Block-ToolFaultIssueTraffic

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
        $obj | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json')
        InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force }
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
    Remove-Module ToolFault -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $env:TOOLFAULT_DATA_DIR -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Env:TOOLFAULT_DATA_DIR, Env:TOOLFAULT_POLICY_PATH -ErrorAction SilentlyContinue
}

Describe 'Module surface' {
    It 'exports exactly the commands in the spec and the setup proposal' {
        $expected = 'Enable-ToolFault', 'Disable-ToolFault', 'Invoke-ToolFault', 'Resolve-ToolFault', 'Get-ToolFaultRecipe',
            'Find-ToolFaultRecipe', 'Test-ToolFaultRecipe', 'Export-ToolFaultRecipe', 'Update-ToolFaultCatalog',
            'Get-ToolFaultHistory', 'Get-ToolFaultConfig', 'Set-ToolFaultConfig', 'Register-ToolFaultResolver',
            'Get-ToolFaultSetup', 'Invoke-ToolFaultSetup', 'Get-ToolFaultSetupProfile', 'Set-ToolFaultSetupProfile',
            'Export-ToolFaultSetupProfile', 'Import-ToolFaultSetupProfile', 'Install-Tool', 'Get-ToolFaultFailure', 'Submit-ToolFaultIssue'
        (Get-Command -Module ToolFault).Name | Sort-Object | Should -Be ($expected | Sort-Object)
    }
    It 'does not hook CommandNotFoundAction on import' {
        Import-Module $ModulePath -Force
        Block-ToolFaultIssueTraffic
        InModuleScope ToolFault { $script:HandlerEnabled | Should -BeFalse }
    }
    It 'parses every script file without errors' {
        Get-ChildItem (Join-Path $RepoRoot 'ToolFault') -Recurse -Include *.ps1, *.psm1 | ForEach-Object {
            $errs = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$errs)
            $errs | Should -BeNullOrEmpty -Because $_.Name
        }
    }
}

Describe 'Shipped Windows catalog' {
    BeforeAll {
        $script:cat = Get-Content (Join-Path $RepoRoot 'ToolFault/Catalog/windows.json') -Raw | ConvertFrom-Json
        $script:data = Get-Content (Join-Path $RepoRoot 'Data/toolfault-catalog-windows.json') -Raw | ConvertFrom-Json
    }
    It 'is the data file' {
        ($cat | ConvertTo-Json -Depth 20) | Should -BeExactly ($data | ConvertTo-Json -Depth 20)
    }
    It 'holds 291 tools and 390 commands' {
        $cat.tools.Count | Should -Be 291
        ($cat.tools.commands | Sort-Object -Unique).Count | Should -Be 390
    }
    It 'has the mechanism mix the spec states' {
        $mech = $cat.tools.recipes | Group-Object mechanism -AsHashTable
        $mech['winget'].Count | Should -Be 232
        $mech['uv'].Count | Should -Be 32
        $mech['npm'].Count | Should -Be 26
        $mech['preinstalled'].Count | Should -Be 1
    }
    It 'has unique tool ids and a well-formed recipe for every tool' {
        ($cat.tools.id | Sort-Object -Unique).Count | Should -Be 291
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
        InModuleScope ToolFault {
            Initialize-ToolFaultCatalogIndex -Force
            $script:CommandIndex['npm'][0].id | Should -Be 'node'
            $script:CommandIndex['node'][0].commands | Should -Contain 'npx'
        }
        (Get-ToolFaultRecipe -Command git).recipes[0].package | Should -Be 'Git.Git'
        Find-ToolFaultRecipe -Query python | Should -Not -BeNullOrEmpty
    }
    It 'CATALOG.md is generated from the JSON' {
        $out = Join-Path $env:TOOLFAULT_DATA_DIR 'CATALOG.md'
        & (Join-Path $RepoRoot 'Scripts/Build-CatalogDoc.ps1') -OutputPath $out
        $md = Get-Content $out -Raw
        $md | Should -Match 'Git\.Git'
        $md | Should -Match 'typescript'
    }
}

Describe 'Handler candidate filter' {
    It 'rejects <Name>' -ForEach @(
        @{ Name = 'get-git' }, @{ Name = './tool' }, @{ Name = 'C:\x\tool' }, @{ Name = '/usr/bin/tool' },
        @{ Name = 'Get-Thing' }, @{ Name = 'Invoke-Widget' }, @{ Name = '' }
    ) {
        InModuleScope ToolFault -Parameters @{ N = $Name } { Test-ToolFaultCandidate -Name $N | Should -BeFalse }
    }
    It 'accepts plain names and strips .exe' {
        InModuleScope ToolFault {
            Test-ToolFaultCandidate -Name 'rg' | Should -BeTrue
            Test-ToolFaultCandidate -Name 'rg.exe' | Should -BeTrue
            Normalize-ToolFaultCommandName 'rg.exe' | Should -Be 'rg'
        }
    }
    It 'faults on Runspace origin only by default' {
        InModuleScope ToolFault {
            Test-ToolFaultCandidate -Name 'rg' -Origin Internal | Should -BeFalse
            Test-ToolFaultCandidate -Name 'rg' -Origin Runspace | Should -BeTrue
        }
    }
    It 'honours NeverFault' {
        Set-ToolFaultConfig -AddNeverFault 'zzneverme' -Confirm:$false
        InModuleScope ToolFault { Test-ToolFaultCandidate -Name 'zzneverme' | Should -BeFalse }
        Set-ToolFaultConfig -RemoveNeverFault 'zzneverme' -Confirm:$false
    }
    It 'rejects a name already in flight (loop protection)' {
        InModuleScope ToolFault {
            $script:InFlightStack.Push('loopy')
            try { Test-ToolFaultCandidate -Name 'loopy' | Should -BeFalse } finally { $null = $script:InFlightStack.Pop() }
        }
    }
}

Describe 'Typo detection' {
    It 'treats <In> as a typo of <Want>' -ForEach @(@{ In = 'gti'; Want = 'git' }, @{ In = 'pythno'; Want = 'python' }) {
        InModuleScope ToolFault -Parameters @{ I = $In; W = $Want } {
            (Find-ToolFaultTypoMatch -Name $I -ExistingCommands @($W, 'ls')).Suggestion | Should -Be $W
        }
    }
    It 'never treats a catalog command as a typo' {
        InModuleScope ToolFault { Find-ToolFaultTypoMatch -Name 'tsc' -ExistingCommands @('sc') | Should -BeNullOrEmpty }
    }
}

Describe 'Platform fit' {
    It 'prefers arm64, then x64 emulated, then x86 on Windows ARM64' {
        InModuleScope ToolFault {
            $p = [pscustomobject]@{ OS = 'windows'; NativeArch = 'arm64'; RosettaInstalled = $false }
            $prefs = @(Get-ToolFaultArchPreference -Platform $p)
            $prefs.Arch | Should -Be @('arm64', 'x64', 'x86')
            $prefs[1].Emulated | Should -BeTrue
        }
    }
    It 'prefers x64 then x86 on Windows x64, exact on Linux' {
        InModuleScope ToolFault {
            @(Get-ToolFaultArchPreference -Platform ([pscustomobject]@{ OS = 'windows'; NativeArch = 'x64' })).Arch | Should -Be @('x64', 'x86')
            @(Get-ToolFaultArchPreference -Platform ([pscustomobject]@{ OS = 'linux'; NativeArch = 'x64' })).Arch | Should -Be @('x64')
        }
    }
    It 'reads the PE machine of the running pwsh' {
        InModuleScope ToolFault {
            $exe = (Get-Process -Id $PID).Path
            (Get-ToolFaultBinaryArchitecture -Path $exe).Architecture | Should -BeIn @('x64', 'arm64', 'x86')
        }
    }
    It 'reports the OS architecture, not the process architecture' {
        InModuleScope ToolFault {
            (Get-ToolFaultPlatformInfo).NativeArch | Should -Be (Confirm-ToolFaultNativeArch).NativeArch
            $machine = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment').PROCESSOR_ARCHITECTURE
            (Get-ToolFaultPlatformInfo -Refresh).NativeArch | Should -Be @{ AMD64 = 'x64'; ARM64 = 'arm64'; x86 = 'x86' }[$machine]
        }
    }
    It 'filters out recipes whose minOS is above this build' {
        InModuleScope ToolFault {
            $plat = [pscustomobject]@{ OS = 'windows'; OSVersion = '10.0.19045'; NativeArch = 'x64' }
            Test-ToolFaultMinOS -MinOS '10.0.22000' -Platform $plat | Should -BeFalse
            Test-ToolFaultMinOS -MinOS '10.0.17763' -Platform $plat | Should -BeTrue
        }
    }
}

Describe 'Planning' {
    BeforeEach {
        # A clean machine: nothing but winget, which comes with Windows.
        InModuleScope ToolFault { $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { 'C:\fake\winget.exe' } } }
    }
    AfterEach {
        InModuleScope ToolFault { $script:InstalledCommandOverride = $null }
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force }
    }
    It 'plans tsc on a clean machine as Node.js LTS then TypeScript' {
        $plan = Resolve-ToolFault -Name tsc
        $plan.CanProceed | Should -BeTrue
        $plan.Steps.Package | Should -Be @('OpenJS.NodeJS.LTS', 'typescript')
        $plan.Steps[0].IsDependency | Should -BeTrue
        $plan.Steps[1].DisplayCommand | Should -Match 'install -g typescript'
        ,$plan.RequestedCommands | Should -BeOfType [string[]]
        $plan.RequestedCommands[0] | Should -Be 'tsc'
    }
    It 'skips dependencies that are already installed' {
        InModuleScope ToolFault { $script:InstalledCommandOverride = { param($c, $t) if ($c -in 'node', 'npm', 'npx', 'winget') { "C:\fake\$c.exe" } } }
        (Resolve-ToolFault -Name tsc).Steps.Package | Should -Be @('typescript')
    }
    It 'adds winget first in an administrator session, unless policy leaves out its source' {
        InModuleScope ToolFault {
            $script:InstalledCommandOverride = { param($c, $t) $null }
            $was = $script:CachedPlatformInfo.IsElevated
            $script:CachedPlatformInfo.IsElevated = $true
            try {
                (Resolve-ToolFault -Name wt -Scope CurrentUser).Steps.Mechanism | Should -Be @('winget-bootstrap', 'winget')
                (Resolve-ToolFault -Name tsc).Steps.Mechanism | Should -Be @('winget-bootstrap', 'winget', 'npm')
                (Resolve-ToolFault -Name winget).Steps.Mechanism | Should -Be 'winget-bootstrap'
                $cfg = Get-ToolFaultEffectiveConfig -Refresh
                $cfg.PolicyAllowedSources = @('winget')
                $plan = New-ToolFaultPlan -Commands wt -Scope CurrentUser -Config $cfg
                $plan.CanProceed | Should -BeFalse
                $plan.Reason | Should -Match 'needs winget'
            } finally { $script:CachedPlatformInfo.IsElevated = $was; $null = Get-ToolFaultEffectiveConfig -Refresh }
        }
    }
    It 'the script that adds winget parses' {
        InModuleScope ToolFault {
            $errs = $null
            $null = [System.Management.Automation.Language.Parser]::ParseInput((Get-ToolFaultWingetBootstrapScript), [ref]$null, [ref]$errs)
            $errs | Should -BeNullOrEmpty
        }
    }
    It 'stops with a way forward when winget itself is missing' {
        InModuleScope ToolFault { $script:CachedPlatformInfo.IsElevated = $false; $script:InstalledCommandOverride = { param($c, $t) $null } }
        foreach ($cmd in 'wt', 'tsc', 'winget') {
            $plan = Resolve-ToolFault -Name $cmd
            $plan.CanProceed | Should -BeFalse -Because $cmd
            $plan.FailureNote | Should -Match 'Repair-WinGetPackageManager' -Because $cmd
        }
        (Resolve-ToolFault -Name wt).Reason | Should -Match "^Installing 'wt' needs winget"
    }
    It 'detects dependency cycles' {
        $a = [ordered]@{ id = 'cyc-a'; name = 'A'; commands = @('cyca'); verify = @{ type = 'exists' }; recipes = @(@{ mechanism = 'winget'; package = 'Test.A'; requires = @('cyc-b'); arch = @('any'); scopes = @('CurrentUser') }) }
        $b = [ordered]@{ id = 'cyc-b'; name = 'B'; commands = @('cycb'); verify = @{ type = 'exists' }; recipes = @(@{ mechanism = 'winget'; package = 'Test.B'; requires = @('cyc-a'); arch = @('any'); scopes = @('CurrentUser') }) }
        Set-DemoLearnedCatalog -BinDir 'C:\nowhere' -ExtraTools @($a, $b)
        $plan = Resolve-ToolFault -Name cyca
        $plan.CanProceed | Should -BeFalse
        $plan.Reason | Should -Match 'cycle'
    }
    It 'never widens scope silently' {
        Set-DemoLearnedCatalog -BinDir 'C:\nowhere' -Scopes @('AllUsers')
        $plan = Resolve-ToolFault -Name tfdemo -Scope CurrentUser
        $plan.CanProceed | Should -BeFalse
        $plan.ScopeFallback.AlternateScope | Should -Be 'AllUsers'
    }
    It 'asks the user when several providers fit' {
        $plan = Resolve-ToolFault -Name java -Scope AllUsers
        $plan.IsAmbiguous | Should -BeTrue
        @($plan.AmbiguousChoices['java']).Tool.id | Should -Contain 'temurin'
    }
    It 'filters providers by scope: docker under CurrentUser is only the CLI' {
        $plan = Resolve-ToolFault -Name docker -Scope CurrentUser
        $plan.IsAmbiguous | Should -BeFalse
        $plan.Steps[-1].Package | Should -Be 'Docker.DockerCLI'
    }
    It 'drops a recipe that failed on this platform before' {
        InModuleScope ToolFault {
            $plat = Get-ToolFaultPlatformInfo
            $tool = [pscustomobject]@{ id = 'x'; observations = @([pscustomobject]@{ mechanism = 'winget'; package = 'P'; arch = $plat.NativeArch; osVersion = $plat.OSVersion; scope = 'CurrentUser'; result = 'failed' }); recipes = @() }
            $r = [pscustomobject]@{ mechanism = 'winget'; package = 'P' }
            (Get-ToolFaultRecipeObservationStatus -Tool $tool -Recipe $r -Scope CurrentUser -Platform $plat).FailedBefore | Should -BeTrue
        }
    }
    It 'refuses url recipes outside the shipped catalog' {
        $u = [ordered]@{ id = 'urlish'; name = 'U'; commands = @('urlish'); verify = @{ type = 'exists' }; recipes = @(@{ mechanism = 'url'; package = 'https://example.invalid/x.zip'; sha256 = ('0' * 64); arch = @('any'); scopes = @('CurrentUser') }) }
        Set-DemoLearnedCatalog -BinDir 'C:\nowhere' -ExtraTools @($u)
        (Resolve-ToolFault -Name urlish).CanProceed | Should -BeFalse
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
    AfterEach { InModuleScope ToolFault { $script:ConsoleAdapter = $null } }

    It 'maps <Answer> to <Decision>' -ForEach @(
        @{ Answer = 'y'; Decision = 'Approved' }, @{ Answer = 'n'; Decision = 'Declined' },
        @{ Answer = 'v'; Decision = 'Never' }, @{ Answer = 's'; Decision = 'ChangeScope' }
    ) {
        $c = New-FakeConsole -Answers @($Answer)
        InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfgOff; D = $Decision } {
            $script:ConsoleAdapter = $C
            (Request-ToolFaultConsent -Plan $P -Config $Cfg).Decision | Should -Be $D
        }
    }
    It 'shows the exact commands under Details, then asks again' {
        $c = New-FakeConsole -Answers @('d', 'y')
        InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfgOff } {
            $script:ConsoleAdapter = $C
            (Request-ToolFaultConsent -Plan $P -Config $Cfg).Approved | Should -BeTrue
            ($C.State.Output -join "`n") | Should -Match 'cmd: winget install --id Test.TfDemo'
            ($C.State.Output -join "`n") | Should -Match 'untested'
        }
    }
    It 'auto-consent proceeds after the window when no key is pressed' {
        $c = New-FakeConsole
        InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            $r = Request-ToolFaultConsent -Plan $P -Config $Cfg
            $r.Approved | Should -BeTrue
            $r.ConsentMode | Should -Be 'AutoConsent'
            $C.State.Slept | Should -BeGreaterOrEqual 10000
            $C.State.Flushes | Should -BeGreaterOrEqual 1
            ($C.State.Output -join "`n") | Should -Match 'in 10s'
        }
    }
    It 'a key during the window opens the standard prompt and is never read as an answer' {
        $c = New-FakeConsole -Keys @((New-Key Y 'y')) -Answers @('n')
        InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            $r = Request-ToolFaultConsent -Plan $P -Config $Cfg
            $r.Approved | Should -BeFalse
            $r.ConsentMode | Should -Be 'AutoConsentInterrupted'
            $C.State.Prompts.Count | Should -Be 1
        }
    }
    It 'Enter during the window approves at once, as explicit consent' {
        $c = New-FakeConsole -Keys @((New-Key Enter ([char]13)))
        InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            $r = Request-ToolFaultConsent -Plan $P -Config $Cfg
            $r.Approved | Should -BeTrue
            $r.ConsentMode | Should -Be 'Explicit'
            $C.State.Slept | Should -BeLessThan 10000
            $C.State.Prompts.Count | Should -Be 0
        }
    }
    It 'Ctrl+C during the window cancels' {
        $c = New-FakeConsole -Keys @((New-Key C ([char]3) $true))
        InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            (Request-ToolFaultConsent -Plan $P -Config $Cfg).Decision | Should -Be 'Cancelled'
        }
    }
    It 'an LLM-proposed recipe never proceeds on the timer under Catalog trust' {
        $llmPlan = $plan | ConvertTo-Json -Depth 5 | ConvertFrom-Json
        $llmPlan.Steps[0].Trust = 'Llm'
        $c = New-FakeConsole -Answers @('n')
        InModuleScope ToolFault -Parameters @{ C = $c; P = $llmPlan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            (Request-ToolFaultConsent -Plan $P -Config $Cfg).ConsentMode | Should -Be 'Explicit'
        }
    }
    It 'falls back to the prompt when the host cannot poll for keys' {
        $c = New-FakeConsole -CanPoll $false -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfgAuto } {
            $script:ConsoleAdapter = $C
            (Request-ToolFaultConsent -Plan $P -Config $Cfg).ConsentMode | Should -Be 'Explicit'
        }
    }
    It 'blocks non-interactive sessions unless unattended allows the command' {
        $c = New-FakeConsole -Interactive $false
        $un = [pscustomobject]@{ AutoConsent = 'Off'; Unattended = $true; UnattendedAllowList = @('tfdemo') }
        InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfgOff; Un = $un } {
            $script:ConsoleAdapter = $C
            (Request-ToolFaultConsent -Plan $P -Config $Cfg).Decision | Should -Be 'NonInteractive'
            (Request-ToolFaultConsent -Plan $P -Config $Un).ConsentMode | Should -Be 'Unattended'
        }
    }
}

Describe 'Fault path end to end' {
    BeforeEach {
        $script:bin = Join-Path $env:TOOLFAULT_DATA_DIR ('bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        Set-DemoLearnedCatalog -BinDir $bin
        $script:fake = New-FakeRunner -BinDir $bin
        $script:pathBefore = $env:PATH
        InModuleScope ToolFault -Parameters @{ R = $fake.Runner } {
            $script:ProcessRunnerOverride = $R
            $script:InstalledCommandOverride = { param($c, $t) $null }
        }
    }
    AfterEach {
        $env:PATH = $pathBefore
        Disable-ToolFault -Confirm:$false
        InModuleScope ToolFault { $script:ProcessRunnerOverride = $null; $script:InstalledCommandOverride = $null; $script:ConsoleAdapter = $null }
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'config.json') -ErrorAction SilentlyContinue
        InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force; $null = Get-ToolFaultEffectiveConfig -Refresh }
    }

    It 'installs, verifies, refreshes PATH, records an observation and an audit line' {
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        $r = Invoke-ToolFault -Name tfdemo
        $r.Path | Should -BeLike '*tfdemo.cmd'
        $r.BinArch | Should -Be 'script'
        $r.ToolVersion | Should -Be '1.2.3'
        ($env:PATH -split [IO.Path]::PathSeparator) | Should -Contain $bin
        ($fake.Log | Where-Object { $_.Arguments -contains 'Test.TfDemo' }) | Should -Not -BeNullOrEmpty
        $learned = Get-Content (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json') -Raw | ConvertFrom-Json
        $obs = ($learned.tools | Where-Object id -eq 'tfdemo').observations
        @($obs).Count | Should -Be 1
        $obs[0].result | Should -Be 'ok'
        $obs[0].toolVersion | Should -Be '1.2.3'
        $h = @(Get-ToolFaultHistory) | Select-Object -Last 1
        $h.command | Should -Be 'tfdemo'
        $h.result | Should -Be 'Ok'
    }

    It 'blames neither the recipe nor a tool called "the" when the package manager cannot start' {
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c } {
            $script:ConsoleAdapter = $C
            $script:ProcessRunnerOverride = $null
            $real = Invoke-ToolFaultProcess -FilePath 'tf-no-such-program.exe'
            $real.NotStarted | Should -BeTrue
            $script:ProcessRunnerOverride = { $real }.GetNewClosure()
        }
        { Invoke-ToolFault -Name tfdemo -WarningVariable w -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        (@(Get-ToolFaultHistory) | Select-Object -Last 1).error | Should -Match 'winget could not be started'
        ($c.State.Output -join "`n") | Should -Not -Match 'Did you mean'
        (Resolve-ToolFault -Name tfdemo).CanProceed | Should -BeTrue
    }
    It 'reads a missing tool from an error only when the error names one' {
        InModuleScope ToolFault {
            Find-ToolFaultMissingDependencyFromStderr -StdErr 'The system cannot find the file specified.' | Should -BeNullOrEmpty
            Find-ToolFaultMissingDependencyFromStderr -StdErr "could not find 'cmake'" | Should -Be 'cmake'
            Find-ToolFaultMissingDependencyFromStderr -StdErr 'unable to find git in PATH' | Should -Be 'git'
        }
    }

    It 'throws CommandNotFoundException when the user declines' {
        $c = New-FakeConsole -Answers @('n')
        InModuleScope ToolFault -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        { Invoke-ToolFault -Name tfdemo } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        $fake.Log.Count | Should -Be 0
    }

    It 'records a failed install and does not offer the recipe again on this platform' {
        Set-DemoLearnedCatalog -BinDir $bin -Scopes @('CurrentUser')
        $failing = New-FakeRunner -BinDir $bin -InstallExit 1603
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c; R = $failing.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-ToolFault -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        (Resolve-ToolFault -Name tfdemo).CanProceed | Should -BeFalse

        $again = New-FakeConsole
        InModuleScope ToolFault -Parameters @{ C = $again } { $script:ConsoleAdapter = $C }
        { Invoke-ToolFault -Name tfdemo } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        ($again.State.Output -join "`n") | Should -Match 'failed here on .*exit code 1603'
    }

    It 'treats a winget abort as success when the tool was installed and passes its check' {
        $aborted = New-FakeRunner -BinDir $bin -InstallExit -2147467260 -InstallsBeforeExit
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c; R = $aborted.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        $r = Invoke-ToolFault -Name tfdemo -WarningAction SilentlyContinue
        $r.Path | Should -BeLike '*tfdemo.cmd'
        ($env:PATH -split [IO.Path]::PathSeparator) | Should -Contain $bin
        (@(Get-ToolFaultHistory) | Select-Object -Last 1).result | Should -Be 'Ok'
    }

    It 'uses a tool winget says is already installed (<Code>), and adds it to PATH' -ForEach @(@{ Code = -1978335189 }, @{ Code = -1978335135 }) {
        $there = New-FakeRunner -BinDir $bin -InstallExit $Code -InstallsBeforeExit
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c; R = $there.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        $r = Invoke-ToolFault -Name tfdemo -WarningVariable w
        $r.Path | Should -BeLike '*tfdemo.cmd'
        $w | Should -BeNullOrEmpty
        ($env:PATH -split [IO.Path]::PathSeparator) | Should -Contain $bin
    }

    It 'still fails a winget abort when the tool is not there' {
        $aborted = New-FakeRunner -BinDir $bin -InstallExit -2147467260
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c; R = $aborted.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-ToolFault -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
    }

    It 'asks winget for a machine install of a portable package in AllUsers scope' {
        InModuleScope ToolFault {
            $recipe = [pscustomobject]@{ mechanism = 'winget'; package = 'Test.Portable'; source = 'winget'; scopes = @(); installerTypes = @('zip/portable') }
            ((Get-ToolFaultInstallCommandSpec -Recipe $recipe -Scope AllUsers -Arch arm64).Arguments -join ' ') | Should -Match '--scope machine'
            ((Get-ToolFaultInstallCommandSpec -Recipe $recipe -Scope CurrentUser -Arch arm64).Arguments -join ' ') | Should -Not -Match '--scope'
            $recipe.installerTypes = @('wix', 'zip/portable')
            ((Get-ToolFaultInstallCommandSpec -Recipe $recipe -Scope AllUsers -Arch arm64).Arguments -join ' ') | Should -Not -Match '--scope'
        }
    }

    It 'asks for a machine install of every Sysinternals package in the shipped catalog' {
        $catalog = Get-Content (Join-Path $RepoRoot 'ToolFault/Catalog/windows.json') -Raw | ConvertFrom-Json
        $recipes = @($catalog.tools.recipes | Where-Object { $_.package -like 'Microsoft.Sysinternals.*' })
        $recipes.Count | Should -BeGreaterThan 0
        foreach ($recipe in $recipes) {
            $argLine = InModuleScope ToolFault -Parameters @{ R = $recipe } { (Get-ToolFaultInstallCommandSpec -Recipe $R -Scope AllUsers -Arch x64).Arguments -join ' ' }
            $argLine | Should -Match '--scope machine' -Because $recipe.package
        }
    }

    It 'does not hold winget refusing a per-user install from an administrator terminal against the recipe' {
        $refused = New-FakeRunner -BinDir $bin -InstallExit -1978335107
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c; R = $refused.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-ToolFault -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        (Resolve-ToolFault -Name tfdemo).CanProceed | Should -BeTrue
    }

    It 'does not hold a stale winget checksum against the recipe, and says what happened' {
        $stale = New-FakeRunner -BinDir $bin -InstallExit -1978335215
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c; R = $stale.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-ToolFault -Name tfdemo -WarningVariable w -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
        (Resolve-ToolFault -Name tfdemo).CanProceed | Should -BeTrue
        (@(Get-ToolFaultHistory) | Select-Object -Last 1).error | Should -Match 'checksum'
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
        InModuleScope ToolFault -Parameters @{ C = $c; R = $stale.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        { Invoke-ToolFault -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw
        (Resolve-ToolFault -Name tfdemo).IsAmbiguous | Should -BeTrue

        $c = New-FakeConsole -Answers @('1', 'y')
        InModuleScope ToolFault -Parameters @{ C = $c; R = $fake.Runner } { $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R }
        $null = Invoke-ToolFault -Name tfdemo
        (Resolve-ToolFault -Name tfdemo).IsAmbiguous | Should -BeFalse
    }

    It '"Never" adds the command to NeverFault' {
        $c = New-FakeConsole -Answers @('v')
        InModuleScope ToolFault -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        { Invoke-ToolFault -Name tfdemo } | Should -Throw
        (Get-ToolFaultConfig).NeverFault | Should -Contain 'tfdemo'
    }

    It 'supports -WhatIf without installing' {
        $r = Invoke-ToolFault -Name tfdemo -WhatIf
        $r.WhatIf | Should -BeTrue
        $fake.Log.Count | Should -Be 0
    }

    It 'resumes a typed command through the shim with its arguments' {
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        Set-ToolFaultConfig -FaultOrigin Any -Confirm:$false
        Enable-ToolFault
        $out = & ([scriptblock]::Create('tfdemo alpha beta')) 2>&1
        ($out -join "`n") | Should -Match 'tfdemo-ran alpha beta'
        $LASTEXITCODE | Should -Be 0
    }

    It 'streams pipeline input through the steppable path' {
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        Set-ToolFaultConfig -FaultOrigin Any -Confirm:$false
        Enable-ToolFault
        $out = & ([scriptblock]::Create("'x' | tfdemo piped"))
        ($out -join "`n") | Should -Match 'tfdemo-ran piped'
    }

    It 'chains and restores a previous CommandNotFoundAction' {
        $ExecutionContext.InvokeCommand.CommandNotFoundAction = { param($n, $e) }
        $prev = $ExecutionContext.InvokeCommand.CommandNotFoundAction
        Enable-ToolFault
        [object]::ReferenceEquals($ExecutionContext.InvokeCommand.CommandNotFoundAction, $prev) | Should -BeFalse
        InModuleScope ToolFault { $script:PreviousCommandNotFoundAction } | Should -Not -BeNullOrEmpty
        Disable-ToolFault -Confirm:$false
        [object]::ReferenceEquals($ExecutionContext.InvokeCommand.CommandNotFoundAction, $prev) | Should -BeTrue
        $ExecutionContext.InvokeCommand.CommandNotFoundAction = $null
    }
}

Describe 'Configuration and policy' {
    AfterEach {
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'config.json'), $env:TOOLFAULT_POLICY_PATH -ErrorAction SilentlyContinue
        InModuleScope ToolFault { $null = Get-ToolFaultEffectiveConfig -Refresh }
    }
    It 'has the spec defaults' {
        $c = Get-ToolFaultConfig
        $c.Scope | Should -Be 'CurrentUser'
        $c.AutoConsent | Should -Be 'Off'
        $c.AutoConsentDelaySeconds | Should -Be 10
        $c.AutoConsentTrust | Should -Be 'Catalog'
        $c.FaultOrigin | Should -Be 'Runspace'
        $c.Resolvers | Should -Be @('Shipped', 'Learned', 'Index', 'Llm')
        $c.LlmArguments | Should -BeFalse
        $c.Unattended | Should -BeFalse
        $c.MaxDepth | Should -Be 5
    }
    It 'rejects AutoConsentDelaySeconds 0' {
        { Set-ToolFaultConfig -AutoConsentDelaySeconds 0 -Confirm:$false } | Should -Throw
    }
    It 'round-trips AutoConsent' {
        Set-ToolFaultConfig -AutoConsent AllUsers -Confirm:$false
        (Get-ToolFaultConfig).AutoConsent | Should -Be 'AllUsers'
    }
    It 'lets machine policy cap auto-consent and force catalog-only' {
        Set-ToolFaultConfig -AutoConsent AllUsers -Confirm:$false
        @{ MaxAutoConsentScope = 'CurrentUser'; CatalogOnly = $true; DenyCommands = @('curl') } | ConvertTo-Json | Set-Content $env:TOOLFAULT_POLICY_PATH
        InModuleScope ToolFault {
            $c = Get-ToolFaultEffectiveConfig -Refresh
            $c.AutoConsent | Should -Be 'CurrentUser'
            $c.Resolvers | Should -Be @('Shipped', 'Learned')
            Test-ToolFaultCandidate -Name 'curl' | Should -BeFalse
        }
    }
}

Describe 'LLM resolver rules' {
    BeforeAll {
        Mock -ModuleName ToolFault Confirm-ToolFaultPackageInIndex {
            if ($Package -eq 'Real.Pkg') { [pscustomobject]@{ Confirmed = $true; Name = 'Real'; Publisher = 'Real Co'; Source = 'winget'; ClaimsCommand = $true } }
            else { [pscustomobject]@{ Confirmed = $false; Reason = 'not in index' } }
        }
    }
    AfterAll { InModuleScope ToolFault { $script:CustomResolvers.Remove('Llm') } }
    It 'sends only the command name and platform facts, and keeps only index-confirmed candidates' {
        InModuleScope ToolFault {
            $script:seenRequest = $null
            $adapter = { param($req) $script:seenRequest = $req; '[{"mechanism":"winget","package":"Nope.Fake","reason":"x"},{"mechanism":"winget","package":"Real.Pkg","reason":"y"},{"mechanism":"url","package":"https://evil.invalid/x.ps1","reason":"z"}]' }
            Register-ToolFaultResolver -Name Llm -ScriptBlock $adapter -Trust Llm -Force -Confirm:$false
            $cands = @(Invoke-ToolFaultLlmResolver -CommandName 'zzunknowntool' -Platform (Get-ToolFaultPlatformInfo) -Config (Get-ToolFaultEffectiveConfig))
            $cands.Count | Should -Be 1
            $cands[0].Trust | Should -Be 'Llm'
            $cands[0].Publisher | Should -Be 'Real Co'
            $script:seenRequest.PSObject.Properties.Name | Sort-Object | Should -Be @('AllowedMechanisms', 'Arch', 'Command', 'OS', 'OSVersion')
        }
    }
}

Describe 'Export-ToolFaultRecipe' {
    It 'rewrites paths to environment-variable form and removes the user name' {
        InModuleScope ToolFault {
            $p = Join-Path $env:LOCALAPPDATA 'Programs\X\x.exe'
            ConvertTo-ToolFaultPortablePath -Path $p | Should -Be '%LOCALAPPDATA%\Programs\X\x.exe'
        }
        $bin = Join-Path $env:LOCALAPPDATA 'Programs\TfDemo'
        Set-DemoLearnedCatalog -BinDir $bin
        InModuleScope ToolFault -Parameters @{ B = $bin } {
            $t = $script:ToolIdIndex['tfdemo']
            $null = Add-ToolFaultObservation -Tool $t -Recipe $t.recipes[0] -Result ok -Scope CurrentUser -BinArch script -Location (Join-Path $B 'tfdemo.cmd') -PathAdded @($B)
        }
        $json = Export-ToolFaultRecipe -Id tfdemo | Out-String
        $json | Should -Match '%LOCALAPPDATA%'
        $json | Should -Not -Match ([regex]::Escape($env:USERNAME))
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json')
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
    AfterEach { InModuleScope ToolFault { $script:ElevatedStartOverride = $null } }

    It 'treats system folders as protected and user folders as not' {
        InModuleScope ToolFault {
            Test-ToolFaultProtectedPath -Path (Join-Path $env:windir 'System32\cmd.exe') | Should -BeTrue
            Test-ToolFaultProtectedPath -Path (Join-Path $env:ProgramFiles 'Git\cmd\git.exe') | Should -BeTrue
            Test-ToolFaultProtectedPath -Path (Join-Path $env:LOCALAPPDATA 'Programs\x\x.exe') | Should -BeFalse
            Test-ToolFaultProtectedPath -Path (Join-Path $env:TEMP 'x.exe') | Should -BeFalse
            Test-ToolFaultProtectedPath -Path ($env:ProgramFiles + 'Evil\x.exe') | Should -BeFalse   # prefix, not a subfolder
        }
    }

    It 'resolves the winget app alias to the binary inside its package' -Skip:(-not $hasWingetPackage) {
        InModuleScope ToolFault {
            $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
            $real = Resolve-ToolFaultElevationTarget -FilePath $alias
            $real | Should -BeLike '*\WindowsApps\Microsoft.DesktopAppInstaller_*\winget.exe'
            Test-ToolFaultProtectedPath -Path $real | Should -BeTrue
        }
    }

    It 'refuses to elevate a binary in a user-writable folder and starts nothing' -Skip:$isAdmin {
        InModuleScope ToolFault {
            $script:started = 0
            $script:ElevatedStartOverride = { param($f, $a, $h) $script:started++ }
            $r = Invoke-ToolFaultProcess -FilePath (Join-Path $env:TEMP 'planted.exe') -Arguments @('install') -Elevate -ElevationMethod RunAs
            $r.Refused | Should -BeTrue
            $r.StdErr | Should -Match 'will not run'
            $script:started | Should -Be 0
        }
    }

    It 'reports a declined UAC prompt as cancelled, not as a failure' -Skip:$isAdmin {
        InModuleScope ToolFault {
            $script:ElevatedStartOverride = { param($f, $a, $h) throw [System.ComponentModel.Win32Exception]::new(1223) }
            $r = Invoke-ToolFaultProcess -FilePath (Join-Path $env:windir 'System32\cmd.exe') -Arguments @('/c', 'exit 0') -Elevate -ElevationMethod RunAs
            $r.Cancelled | Should -BeTrue
            $r.ExitCode | Should -Be 1223
        }
    }

    It 'returns exit code, stdout and stderr from the elevated child over the pipe' -Skip:(-not $hostProtected) {
        InModuleScope ToolFault {
            # Same child and pipe as production, started without the UAC verb.
            $script:ElevatedStartOverride = { param($f, $a, $h) Start-Process -FilePath $f -ArgumentList $a -WindowStyle Hidden -PassThru }
            $cmd = Join-Path $env:windir 'System32\cmd.exe'
            $r = Invoke-ToolFaultElevatedCaptured -FilePath $cmd -Arguments @('/c', 'echo to-out & echo to-err 1>&2 & exit 7')
            $r.ExitCode | Should -Be 7
            $r.StdOut | Should -Match 'to-out'
            $r.StdErr | Should -Match 'to-err'
            $r.Elevated | Should -BeTrue
        }
    }

    It 'a declined UAC prompt during a fault records no failed observation' {
        $bin = Join-Path $env:TOOLFAULT_DATA_DIR 'bin-uac'
        Set-DemoLearnedCatalog -BinDir $bin
        $c = New-FakeConsole -Answers @('y')
        InModuleScope ToolFault -Parameters @{ C = $c } {
            $script:ConsoleAdapter = $C
            $script:InstalledCommandOverride = { param($cm, $t) $null }
            $script:ProcessRunnerOverride = { param($f, $a, $e, $m) [pscustomobject]@{ ExitCode = 1223; StdOut = ''; StdErr = 'declined'; Elevated = $false; Cancelled = $true } }
        }
        try {
            { Invoke-ToolFault -Name tfdemo -WarningAction SilentlyContinue } | Should -Throw -ExceptionType ([System.Management.Automation.CommandNotFoundException])
            (@(Get-ToolFaultHistory) | Select-Object -Last 1).result | Should -Be 'Cancelled'
            $learned = Get-Content (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json') -Raw | ConvertFrom-Json
            @(($learned.tools | Where-Object id -eq 'tfdemo').observations | Where-Object { $_ }).Count | Should -Be 0
            (Resolve-ToolFault -Name tfdemo).CanProceed | Should -BeTrue
        } finally {
            InModuleScope ToolFault { $script:ConsoleAdapter = $null; $script:InstalledCommandOverride = $null; $script:ProcessRunnerOverride = $null }
            Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
            InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force }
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
        $env:TOOLFAULT_PROFILE_PATH = Join-Path $env:TOOLFAULT_DATA_DIR 'profile.ps1'
        InModuleScope ToolFault -Parameters @{ F = $fakeSetup } {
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
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'setup-profile.json'), (Join-Path $env:TOOLFAULT_DATA_DIR 'setup-state.json'), $env:TOOLFAULT_PROFILE_PATH -ErrorAction SilentlyContinue
    }
    AfterEach { InModuleScope ToolFault { $script:ConsoleAdapter = $null } }
    AfterAll {
        InModuleScope ToolFault { $script:SetupCommandOverride = $null; $script:OSDisplayNameOverride = $null; $script:SessionInitOverride = $null; $script:ResumeCaptureOriginOverride = $null }
        Remove-Item Env:TOOLFAULT_PROFILE_PATH -ErrorAction SilentlyContinue
    }

    Context 'Shipped declarations' {
        It 'every declared step is well formed' {
            $doc = Get-Content (Join-Path $RepoRoot 'ToolFault/Catalog/windows.setup.json') -Raw | ConvertFrom-Json
            $ids = (Get-Content (Join-Path $RepoRoot 'ToolFault/Catalog/windows.json') -Raw | ConvertFrom-Json).tools.id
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
            $doc = Get-Content (Join-Path $RepoRoot 'ToolFault/Catalog/windows.setup.json') -Raw | ConvertFrom-Json
            $signIn = '1password-cli', 'aws-cli', 'azd', 'azure-cli', 'bitwarden-cli', 'claude-code', 'cloudflared', 'codex', 'copilot-cli',
                'docker-cli', 'docker-desktop', 'gcloud', 'gemini-cli', 'gh', 'glab', 'helm', 'huggingface-cli', 'kubectl', 'ngrok',
                'pulumi', 'tailscale', 'terraform', 'vault'
            foreach ($id in $signIn) {
                $hasAuth = $doc.setup.PSObject.Properties[$id] -and @($doc.setup.$id | Where-Object kind -eq 'auth').Count -gt 0
                ($hasAuth -or [bool]$doc.notCovered.PSObject.Properties[$id]) | Should -BeTrue -Because $id
            }
        }
        It 'merges into the catalog at load' {
            (Get-ToolFaultRecipe -Command git).setup[0].id | Should -Be 'git.identity'
            (Get-ToolFaultRecipe -Command gh).setup[0].failurePatterns | Should -Contain 'gh auth login'
        }
    }

    Context 'Inputs and suggestions' {
        It 'suggests the OS display name first when git has no name' {
            InModuleScope ToolFault {
                $t = $script:ToolIdIndex['git']
                $in = Resolve-ToolFaultSetupInputs -Tool $t -Step $t.setup[0]
                ($in | Where-Object Name -eq 'userName').Value | Should -Be 'Ada Lovelace'
                ($in | Where-Object Name -eq 'userEmail').Value | Should -BeNullOrEmpty
                ($in | Where-Object Name -eq 'userEmail').Public | Should -BeTrue
            }
        }
        It 'keeps what git already has' {
            $world.Git['user.name'] = 'Existing Name'
            InModuleScope ToolFault {
                $t = $script:ToolIdIndex['git']
                (Resolve-ToolFaultSetupInputs -Tool $t -Step $t.setup[0] | Where-Object Name -eq 'userName').Value | Should -Be 'Existing Name'
            }
        }
        It 'a saved answer wins, and is shared between git and jj' {
            Set-ToolFaultSetupProfile -Value @{ 'identity.name' = 'Saved Name'; 'identity.email' = '1+me@users.noreply.github.com' } -Confirm:$false
            InModuleScope ToolFault {
                foreach ($id in 'git', 'jj') {
                    $t = $script:ToolIdIndex[$id]
                    $in = Resolve-ToolFaultSetupInputs -Tool $t -Step $t.setup[0]
                    ($in | Where-Object Name -eq 'userName').Value | Should -Be 'Saved Name'
                    ($in | Where-Object Name -eq 'userName').Saved | Should -BeTrue
                }
            }
        }
        It 'refuses to store anything that looks like a secret' {
            { Set-ToolFaultSetupProfile -Value @{ 'gh.token' = 'x' } -Confirm:$false } | Should -Throw '*no secrets*'
        }
        It 'exports and imports the profile' {
            Set-ToolFaultSetupProfile -Value @{ 'identity.name' = 'Roundtrip' } -Confirm:$false
            $f = Join-Path $env:TOOLFAULT_DATA_DIR 'export.json'
            Export-ToolFaultSetupProfile -Path $f -Confirm:$false
            Set-ToolFaultSetupProfile -Remove 'identity.name' -Confirm:$false
            Import-ToolFaultSetupProfile -Path $f -Confirm:$false
            (Get-ToolFaultSetupProfile)['identity.name'] | Should -Be 'Roundtrip'
        }
    }

    Context 'Running steps' {
        It 'skips a step whose check already passes, changing nothing' {
            $world.Git['user.name'] = 'A'; $world.Git['user.email'] = 'a@example.com'
            InModuleScope ToolFault {
                $t = $script:ToolIdIndex['git']
                (Invoke-ToolFaultSetupStep -Tool $t -Step $t.setup[0]).Result | Should -Be 'alreadyDone'
            }
            $world.Calls | Where-Object { $_ -match 'config --global user\.\w+ \S' } | Should -BeNullOrEmpty
        }
        It 'sets identity, remembers the answers and records the state' {
            Set-ToolFaultSetupProfile -Value @{ 'identity.email' = '9+ada@users.noreply.github.com' } -Confirm:$false
            InModuleScope ToolFault {
                $t = $script:ToolIdIndex['git']
                (Invoke-ToolFaultSetupStep -Tool $t -Step $t.setup[0]).Result | Should -Be 'ok'
            }
            $world.Git['user.name'] | Should -Be 'Ada Lovelace'
            $world.Git['user.email'] | Should -Be '9+ada@users.noreply.github.com'
            (Get-ToolFaultSetupProfile)['identity.name'] | Should -Be 'Ada Lovelace'
            (Get-ToolFaultSetup -Name git).Status | Should -Be 'done'
        }
        It 'asks for a missing answer, and leaves the step pending when it is left blank' {
            $c = New-FakeConsole -Answers @('')
            InModuleScope ToolFault -Parameters @{ C = $c } {
                $script:ConsoleAdapter = $C
                $t = $script:ToolIdIndex['git']
                (Invoke-ToolFaultSetupStep -Tool $t -Step $t.setup[0]).Result | Should -Be 'pending'
                $C.State.Prompts[0] | Should -Match 'Commit email'
                ($C.State.Output -join "`n") | Should -Match 'visible to others'
            }
            $world.Git.ContainsKey('user.email') | Should -BeFalse
        }
        It 'never runs an interactive step without a person' {
            $c = New-FakeConsole -Interactive $false
            InModuleScope ToolFault -Parameters @{ C = $c; T = $authTool } {
                $script:ConsoleAdapter = $C
                (Invoke-ToolFaultSetupStep -Tool $T -Step $T.setup[0]).Result | Should -Be 'pending'
            }
            $world.SignedIn | Should -BeFalse
        }
        It 'waits for a service to become ready' {
            $c = New-FakeConsole
            $svc = [pscustomobject]@{ id = 'tfsvc'; name = 'Svc'; commands = @('tfsvc'); setup = @([pscustomobject]@{
                id = 'tfsvc.engine'; kind = 'service'; when = 'onFailure'; description = 'start the engine'
                run = @([pscustomobject]@{ command = 'tfsvc'; args = @('start'); detach = $true })
                ready = [pscustomobject]@{ check = @([pscustomobject]@{ command = 'tfsvc'; args = @('ping') }); timeoutSec = 30 } }) }
            InModuleScope ToolFault -Parameters @{ C = $c; T = $svc } {
                $script:ConsoleAdapter = $C
                (Invoke-ToolFaultSetupStep -Tool $T -Step $T.setup[0] -Force).Result | Should -Be 'ok'
                ($C.State.Output -join "`n") | Should -Match 'waiting up to 30s'
            }
            $world.Ready | Should -Be 3
        }
        It 'turning setup off skips everything' {
            Set-ToolFaultConfig -Setup Skip -Confirm:$false
            try {
                InModuleScope ToolFault {
                    $t = $script:ToolIdIndex['git']
                    @(New-ToolFaultSetupPlanItems -Tool $t -Config (Get-ToolFaultEffectiveConfig)).Count | Should -Be 0
                    @(Get-ToolFaultCaptureSteps -Tool $script:ToolIdIndex['gh'] -Config (Get-ToolFaultEffectiveConfig)).Count | Should -Be 0
                }
            } finally { Set-ToolFaultConfig -Setup Prompt -Confirm:$false }
        }
    }

    Context 'Shell init' {
        It 'adds one managed block to the profile, idempotently, and Disable-ToolFault -Persist removes it' {
            Set-Content -LiteralPath $env:TOOLFAULT_PROFILE_PATH -Value '# my own line'
            InModuleScope ToolFault {
                $t = $script:ToolIdIndex['starship']
                (Invoke-ToolFaultSetupStep -Tool $t -Step $t.setup[0]).Result | Should -Be 'ok'
                (Invoke-ToolFaultSetupStep -Tool $t -Step $t.setup[0]).Result | Should -Be 'alreadyDone'
                $z = $script:ToolIdIndex['zoxide']
                (Invoke-ToolFaultSetupStep -Tool $z -Step $z.setup[0]).Result | Should -Be 'ok'
            }
            $text = Get-Content $env:TOOLFAULT_PROFILE_PATH -Raw
            ([regex]::Matches($text, 'ToolFault managed: do not edit')).Count | Should -Be 1
            ([regex]::Matches($text, 'starship init')).Count | Should -Be 1
            $text | Should -Match 'zoxide init'
            $text | Should -Match '# my own line'
            Disable-ToolFault -Persist -Confirm:$false
            $after = Get-Content $env:TOOLFAULT_PROFILE_PATH -Raw
            $after | Should -Match '# my own line'
            $after | Should -Not -Match 'starship|ToolFault managed'
        }
    }

    Context 'Consent prompt' {
        BeforeAll {
            $script:gitPlan = {
                InModuleScope ToolFault {
                    $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { 'C:\fake\winget.exe' } }
                    try { New-ToolFaultPlan -Commands git -Scope AllUsers } finally { $script:InstalledCommandOverride = $null }
                }
            }
        }
        It 'shows setup inside the one plan, and sign-in as later' {
            $plan = & $gitPlan
            $item = $plan.Steps[-1].Setup | Where-Object Id -eq 'git.identity'
            $item.When | Should -Be 'install'
            $text = InModuleScope ToolFault -Parameters @{ P = $plan } { Format-ToolFaultPlanSummary -Plan $P }
            $text | Should -Match 'then: set your commit identity'
            $text | Should -Match 'Ada Lovelace'
            $text | Should -Match 'visible to others'
            $ghPlan = InModuleScope ToolFault { $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { 'C:\fake\winget.exe' } }; try { New-ToolFaultPlan -Commands gh -Scope AllUsers } finally { $script:InstalledCommandOverride = $null } }
            (InModuleScope ToolFault -Parameters @{ P = $ghPlan } { Format-ToolFaultPlanSummary -Plan $P }) | Should -Match 'later: sign in to GitHub'
        }
        It '[E] edits the answers and [K] skips setup' {
            $plan = & $gitPlan
            $c = New-FakeConsole -Answers @('e', 'Grace Hopper', 'grace@example.com', 'k', 'y')
            InModuleScope ToolFault -Parameters @{ C = $c; P = $plan } {
                $script:ConsoleAdapter = $C
                $r = Invoke-ToolFaultStandardConsentPrompt -Plan $P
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
            InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfg } {
                $script:ConsoleAdapter = $C
                Test-ToolFaultAutoConsentEligible -Plan $P -Config $Cfg | Should -BeFalse
            }
            Set-ToolFaultSetupProfile -Value @{ 'identity.name' = 'S'; 'identity.email' = 's@example.com' } -Confirm:$false
            $plan = & $gitPlan
            InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfg } {
                $script:ConsoleAdapter = $C
                Test-ToolFaultAutoConsentEligible -Plan $P -Config $Cfg | Should -BeTrue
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
            InModuleScope ToolFault -Parameters @{ L = $Line; O = $Offset; S = $Safe } {
                Test-ToolFaultStatementCaptureSafe -Line $L -OffsetInLine $O | Should -Be $S
            }
        }

        It 'tees stderr, fixes a matching failure, retries after asking, and stores no stderr' {
            $dir = Join-Path $env:TOOLFAULT_DATA_DIR 'tfauth-bin'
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
            InModuleScope ToolFault -Parameters @{ M = $marker } {
                $script:prevSetup = $script:SetupCommandOverride
                $script:SetupCommandOverride = [scriptblock]::Create(@"
                    param(`$cmd, `$a, `$i, `$e, `$d)
                    if (`$a[0] -eq 'status') { return [pscustomobject]@{ ExitCode = [int](-not (Test-Path '$M')); StdOut = ''; StdErr = '' } }
                    if (`$a[0] -eq 'login') { Set-Content '$M' 'x'; return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
"@)
            }
            $c = New-FakeConsole -Answers @('y', 'y')
            try {
                InModuleScope ToolFault -Parameters @{ C = $c; T = $authTool; F = $cmdFile } {
                    $script:ConsoleAdapter = $C
                    Invoke-ToolFaultCapturedResume -FilePath $F -Arguments @('repo', 'list') -Tool $T -Steps @($T.setup) -CommandLine 'tfauth repo list' 2>$null
                    $global:LASTEXITCODE | Should -Be 0
                    $C.State.Prompts[0] | Should -Match 'Do it now\?'
                    $C.State.Prompts[1] | Should -Match "Retry 'tfauth repo list'"
                }
                (Get-Content $log | ForEach-Object Trim) | Should -Be @('fail repo list', 'ok repo list')
                $audit = Get-Content (Join-Path $env:TOOLFAULT_DATA_DIR 'audit.jsonl') -Raw
                $audit | Should -Match 'Setup:tfauth.auth'
                $audit | Should -Not -Match 'SECRET-ish'
            } finally {
                InModuleScope ToolFault { $script:SetupCommandOverride = $script:prevSetup }
            }
        }

        It 'offers nothing when the message matches but the check says setup is already done' {
            $dir = Join-Path $env:TOOLFAULT_DATA_DIR 'tfauth-bin3'
            New-Item -ItemType Directory $dir -Force | Out-Null
            $cmdFile = Join-Path $dir 'tfauth.cmd'
            Set-Content $cmdFile -Value @('@echo off', 'echo please run tfauth login 1>&2', 'exit /b 4')
            $world.SignedIn = $true
            $c = New-FakeConsole
            InModuleScope ToolFault -Parameters @{ C = $c; T = $authTool; F = $cmdFile } {
                $script:ConsoleAdapter = $C
                Invoke-ToolFaultCapturedResume -FilePath $F -Tool $T -Steps @($T.setup) 2>$null
                $global:LASTEXITCODE | Should -Be 4
                $C.State.Prompts.Count | Should -Be 0
            }
        }

        It 'leaves the failure alone and marks it pending when the user says later' {
            $dir = Join-Path $env:TOOLFAULT_DATA_DIR 'tfauth-bin2'
            New-Item -ItemType Directory $dir -Force | Out-Null
            $cmdFile = Join-Path $dir 'tfauth.cmd'
            Set-Content $cmdFile -Value @('@echo off', 'echo please run tfauth login 1>&2', 'exit /b 4')
            $c = New-FakeConsole -Answers @('l')
            InModuleScope ToolFault -Parameters @{ C = $c; T = $authTool; F = $cmdFile } {
                $script:ConsoleAdapter = $C
                Invoke-ToolFaultCapturedResume -FilePath $F -Tool $T -Steps @($T.setup) 2>$null
                $global:LASTEXITCODE | Should -Be 4
                (Get-ToolFaultSetupState)['tfauth']['tfauth.auth']['status'] | Should -Be 'pending'
            }
            $world.SignedIn | Should -BeFalse
        }
    }

    Context 'Fault path' {
        It 'runs install-time setup after verify and records it in the observation' {
            $bin = Join-Path $env:TOOLFAULT_DATA_DIR 'bin-setup'
            $ident = [ordered]@{ id = 'tfdemo.identity'; kind = 'identity'; when = 'install'; description = 'set the demo identity'
                check = @(@{ command = 'git'; args = @('config', '--global', 'user.name'); expect = 'nonEmpty' })
                inputs = @(@{ name = 'userName'; prompt = 'Name'; profileKey = 'identity.name'; suggest = @('os:displayName') })
                run = @(@{ command = 'git'; args = @('config', '--global', 'user.name', '{userName}') }) }
            Set-DemoLearnedCatalog -BinDir $bin
            $learnedPath = Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json'
            $doc = Get-Content $learnedPath -Raw | ConvertFrom-Json
            $doc.tools[0] | Add-Member -NotePropertyName setup -NotePropertyValue @($ident)
            $doc | ConvertTo-Json -Depth 15 | Set-Content $learnedPath
            InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force }
            $fake = New-FakeRunner -BinDir $bin
            $c = New-FakeConsole -Answers @('y')
            InModuleScope ToolFault -Parameters @{ C = $c; R = $fake.Runner } {
                $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R; $script:InstalledCommandOverride = { param($cm, $t) if ($cm -eq 'winget') { 'C:\fake\winget.exe' } }
            }
            try {
                $r = Invoke-ToolFault -Name tfdemo
                $r.StepResults[0].Setup[0].Result | Should -Be 'ok'
                $world.Git['user.name'] | Should -Be 'Ada Lovelace'
                $obs = ((Get-Content $learnedPath -Raw | ConvertFrom-Json).tools | Where-Object id -eq 'tfdemo').observations[-1]
                $obs.setup[0].id | Should -Be 'tfdemo.identity'
                $obs.setup[0].result | Should -Be 'ok'
                (Get-Content $learnedPath -Raw) | Should -Not -Match 'Ada Lovelace'
            } finally {
                InModuleScope ToolFault { $script:ProcessRunnerOverride = $null; $script:InstalledCommandOverride = $null }
                Remove-Item $learnedPath -ErrorAction SilentlyContinue
                InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force }
            }
        }
    }
}

Describe 'Setup hints on later runs' {
    BeforeAll {
        $script:hintDir = Join-Path $env:TOOLFAULT_DATA_DIR 'hint-bin'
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
            Set-Content (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json')
        InModuleScope ToolFault -Parameters @{ S = $state } {
            Initialize-ToolFaultCatalogIndex -Force
            $script:TestSignedIn = $false
            $script:SetupCommandOverride = { param($c, $a) [pscustomobject]@{ ExitCode = [int](-not $script:TestSignedIn); StdOut = ''; StdErr = '' } }
            $script:HintOriginOverride = [System.Management.Automation.CommandOrigin]::Runspace
            $script:HintShownAt = @{}
        }
    }
    BeforeEach {
        InModuleScope ToolFault { $script:TestSignedIn = $false }
        $script:hintConsole = New-FakeConsole
        InModuleScope ToolFault -Parameters @{ C = $hintConsole } { $script:ConsoleAdapter = $C; $script:HintShownAt = @{} }
        Enable-ToolFault
    }
    AfterEach {
        Disable-ToolFault -Confirm:$false
        InModuleScope ToolFault { $script:ConsoleAdapter = $null }
    }
    AfterAll {
        $env:PATH = $pathBefore
        InModuleScope ToolFault { $script:SetupCommandOverride = $null; $script:HintOriginOverride = $null }
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force }
    }

    It 'hints once when a wrapped command fails and its check says setup is missing' {
        $null = & ([scriptblock]::Create('tfhint go'))
        $LASTEXITCODE | Should -Be 5
        ($hintConsole.State.Output -join "`n") | Should -Match "tfhint may have failed because this isn't done yet: sign in to TF Hint\. Run 'Invoke-ToolFaultSetup tfhint'"
        $null = & ([scriptblock]::Create('tfhint go'))
        @($hintConsole.State.Output | Where-Object { $_ -match 'may have failed' }).Count | Should -Be 1
        (InModuleScope ToolFault { (Get-ToolFaultSetupState)['tfhint']['tfhint.auth']['status'] }) | Should -Be 'pending'
    }
    It 'says nothing when the check passes, or when the command succeeds' {
        InModuleScope ToolFault { $script:TestSignedIn = $true }
        $null = & ([scriptblock]::Create('tfhint go'))
        $LASTEXITCODE | Should -Be 5
        InModuleScope ToolFault { $script:TestSignedIn = $false }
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
    It 'can be turned off, and Disable-ToolFault removes the handler' {
        InModuleScope ToolFault { $script:HintHandlerEnabled } | Should -BeTrue
        Disable-ToolFault -Confirm:$false
        $ExecutionContext.InvokeCommand.PostCommandLookupAction | Should -BeNullOrEmpty
        Set-ToolFaultConfig -SetupHints $false -Confirm:$false
        try {
            Enable-ToolFault
            InModuleScope ToolFault { $script:HintHandlerEnabled } | Should -BeFalse
        } finally { Set-ToolFaultConfig -SetupHints $true -Confirm:$false }
    }
}

Describe 'Standard users and elevation' {
    BeforeAll {
        $script:planFor = {
            param($Type, $Cmd, $Scope)
            InModuleScope ToolFault -Parameters @{ T = $Type; C = $Cmd; S = $Scope } {
                $script:ElevationTypeOverride = $T
                $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { 'C:\fake\winget.exe' } }
                $script:SetupCommandOverride = { param($c, $a) [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } }
                try {
                    $plat = Get-ToolFaultPlatformInfo -Refresh
                    New-ToolFaultPlan -Commands $C -Scope $S -Platform $plat
                } finally {
                    $script:ElevationTypeOverride = $null; $script:InstalledCommandOverride = $null; $script:SetupCommandOverride = $null
                    $null = Get-ToolFaultPlatformInfo -Refresh
                }
            }
        }
    }
    It 'reports this session as Elevated, Limited, Standard or Unknown' {
        InModuleScope ToolFault { Get-ToolFaultElevationType } | Should -BeIn @('Elevated', 'Limited', 'Standard', 'Unknown')
    }
    It 'warns a standard user up front that a machine-wide install needs an administrator' {
        $plan = & $planFor 'Standard' 'git' 'AllUsers'
        $plan.Steps[-1].NeedsAdministrator | Should -BeTrue
        ($plan.Warnings -join "`n") | Should -Match "Git needs an administrator\. You are signed in as a standard user"
        (InModuleScope ToolFault -Parameters @{ P = $plan } { Format-ToolFaultPlanSummary -Plan $P }) | Should -Match 'needs an administrator'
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
        Set-ToolFaultSetupProfile -Value @{ 'identity.name' = 'S'; 'identity.email' = 's@example.com' } -Confirm:$false
        $c = New-FakeConsole -Interactive $true
        $cfg = [pscustomobject]@{ AutoConsent = 'AllUsers'; AutoConsentDelaySeconds = 10; AutoConsentTrust = 'Catalog'; Unattended = $true; UnattendedAllowList = @('git') }
        InModuleScope ToolFault -Parameters @{ C = $c; P = $plan; Cfg = $cfg } {
            $script:ConsoleAdapter = $C
            Test-ToolFaultAutoConsentEligible -Plan $P -Config $Cfg | Should -BeFalse
            $script:ConsoleAdapter = [pscustomobject]@{ IsInteractive = { $false }; CanPollKey = { $false }; FlushInput = {}; WriteLine = {}; ReadLine = {} }
            (Request-ToolFaultConsent -Plan $P -Config $Cfg).Decision | Should -Be 'NonInteractive'
            $script:ConsoleAdapter = $null
        }
        Set-ToolFaultSetupProfile -Remove 'identity.name', 'identity.email' -Confirm:$false
    }
    It 'tells a standard user before machine-scope setup runs' {
        $svc = [pscustomobject]@{ id = 'tfm'; name = 'M'; commands = @('tfm'); setup = @([pscustomobject]@{
            id = 'tfm.feature'; kind = 'config'; when = 'install'; scope = 'machine'; description = 'turn on the feature'
            run = @([pscustomobject]@{ command = 'tfm'; args = @('on') }) }) }
        $c = New-FakeConsole
        InModuleScope ToolFault -Parameters @{ C = $c; T = $svc } {
            $script:ConsoleAdapter = $C
            $script:ElevationTypeOverride = 'Standard'
            $script:SetupCommandOverride = { param($cm, $a, $i, $e) [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; Elevate = $e } }
            try {
                $null = Get-ToolFaultPlatformInfo -Refresh
                (Invoke-ToolFaultSetupStep -Tool $T -Step $T.setup[0] -Force).Result | Should -Be 'ok'
                ($C.State.Output -join "`n") | Should -Match "'turn on the feature' needs an administrator"
            } finally {
                $script:ElevationTypeOverride = $null; $script:SetupCommandOverride = $null; $script:ConsoleAdapter = $null
                $null = Get-ToolFaultPlatformInfo -Refresh
            }
        }
    }
}

Describe 'Install progress' {
    BeforeAll {
        $script:progDir = Join-Path $env:TOOLFAULT_DATA_DIR 'progress'
        New-Item -ItemType Directory $progDir -Force | Out-Null
        $script:slow = Join-Path $progDir 'slow.cmd'
        # Prints a line, waits about a second, prints more, writes to stderr, exits 3.
        Set-Content $slow -Value @('@echo off', 'echo Downloading https://example.invalid/pkg.zip', 'ping -n 2 127.0.0.1 >nul', 'echo Installing step two', 'echo careful 1>&2', 'exit /b 3')
    }

    It 'cleans a package manager line for the bar' {
        InModuleScope ToolFault {
            Format-ToolFaultProgressLine -Line "$([char]27)[32m  Successfully verified installer hash$([char]27)[0m" | Should -Be 'Successfully verified installer hash'
            Format-ToolFaultProgressLine -Line ' - ' | Should -BeNullOrEmpty
            Format-ToolFaultProgressLine -Line '\' | Should -BeNullOrEmpty
            (Format-ToolFaultProgressLine -Line ('x' * 200)).Length | Should -Be 90
        }
    }

    It 'updates the bar with the latest line while the install runs, and keeps all output' {
        Mock -ModuleName ToolFault Write-Progress { }
        InModuleScope ToolFault -Parameters @{ F = $slow } {
            $r = Invoke-ToolFaultProcess -FilePath $F -Progress @{ Activity = 'ToolFault: installing demo'; Status = '[1/2] Demo (winget Demo.Pkg)'; Percent = 0 }
            $r.ExitCode | Should -Be 3
            $r.StdOut | Should -Match 'Downloading https://example.invalid/pkg.zip'
            $r.StdOut | Should -Match 'Installing step two'
            $r.StdErr | Should -Match 'careful'
        }
        Should -Invoke -ModuleName ToolFault Write-Progress -ParameterFilter { $Status -match '^\[1/2\] Demo \(winget Demo\.Pkg\) 0:0\d - Downloading https://example\.invalid/pkg\.zip' }
        Should -Invoke -ModuleName ToolFault Write-Progress -ParameterFilter { $Completed }
    }

    It 'streams an elevated step''s output to the bar' -Skip:(-not $hostProtected) {
        Mock -ModuleName ToolFault Write-Progress { }
        InModuleScope ToolFault -Parameters @{ F = $slow } {
            $script:ElevatedStartOverride = { param($f, $a, $h) Start-Process -FilePath $f -ArgumentList $a -WindowStyle Hidden -PassThru }
            try {
                $r = Invoke-ToolFaultElevatedCaptured -FilePath (Join-Path $env:windir 'System32\cmd.exe') -Arguments @('/c', $F) -Progress @{ Activity = 'ToolFault: installing demo'; Status = '[1/1] Demo'; Percent = 0 }
                $r.ExitCode | Should -Be 3
                $r.StdOut | Should -Match 'Installing step two'
                $r.StdErr | Should -Match 'careful'
            } finally { $script:ElevatedStartOverride = $null }
        }
        Should -Invoke -ModuleName ToolFault Write-Progress -ParameterFilter { $Status -match 'Downloading https://example\.invalid' }
    }

    It 'passthrough leaves stdout on the terminal and still keeps stderr' {
        InModuleScope ToolFault -Parameters @{ F = $slow } {
            $r = Invoke-ToolFaultProcess -FilePath $F -Passthrough 2>$null
            $r.ExitCode | Should -Be 3
            $r.StdOut | Should -BeNullOrEmpty
            $r.StdErr | Should -Match 'careful'
        }
    }

    It 'gives winget the terminal at an interactive console, with a step header, and captures otherwise' {
        $bin = Join-Path $env:TOOLFAULT_DATA_DIR 'bin-progress'
        Set-DemoLearnedCatalog -BinDir $bin
        $fake = New-FakeRunner -BinDir $bin
        $seen = [System.Collections.Generic.List[bool]]::new()
        $runner = { param($f, $a, $e, $m, $p) if ("$a" -match 'install') { $seen.Add($p) }; & $fake.Runner $f $a $e $m }.GetNewClosure()
        foreach ($mode in $true, $false) {
            $c = New-FakeConsole -Answers @('y')
            InModuleScope ToolFault -Parameters @{ C = $c; R = $runner; M = $mode } {
                $script:ConsoleAdapter = $C; $script:ProcessRunnerOverride = $R
                $script:InstalledCommandOverride = { param($cm, $t) $null }; $script:InstallPassthroughOverride = $M
            }
            try {
                $null = Invoke-ToolFault -Name tfdemo
                $header = @($c.State.Output | Where-Object { $_ -match '^ToolFault: \[1/1\] TF Demo \(winget Test\.TfDemo\)$' }).Count
                $header | Should -Be ([int]$mode)
            } finally {
                InModuleScope ToolFault { $script:ProcessRunnerOverride = $null; $script:InstalledCommandOverride = $null; $script:InstallPassthroughOverride = $null; $script:ConsoleAdapter = $null }
            }
            Remove-Item (Join-Path $bin 'tfdemo.cmd') -ErrorAction SilentlyContinue
            Set-DemoLearnedCatalog -BinDir $bin
        }
        @($seen) | Should -Be @($true, $false)
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force }
    }
}

Describe 'Windows PowerShell and PowerShell 7 compatibility' {
    It 'keeps module files ASCII, because Windows PowerShell reads files without a BOM as ANSI' {
        Get-ChildItem (Join-Path $RepoRoot 'ToolFault') -Recurse -Include *.ps1, *.psm1, *.psd1 | ForEach-Object {
            [regex]::IsMatch([Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($_.FullName)), '[^\x00-\x7F]') | Should -BeFalse -Because $_.Name
        }
    }
    It 'passes awkward arguments to a process unchanged, directly and as one command line' {
        $echo = Join-Path $env:TOOLFAULT_DATA_DIR 'echo args.ps1'
        Set-Content -LiteralPath $echo -Value 'foreach ($a in $args) { "<$a>" }'
        InModuleScope ToolFault -Parameters @{ Echo = $echo } {
            $values = @('plain', 'two words', 'q"uote', 'trail\', 'sp trail\', 'back\"slash', 'a\\b c')
            $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Echo) + $values
            $expected = @($values | ForEach-Object { "<$_>" })
            $r = Invoke-ToolFaultProcess -FilePath (Get-ToolFaultHostPath) -Arguments $all
            @($r.StdOut.Trim() -split '\r?\n') | Should -Be $expected
            $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-ToolFaultHostPath))
            $psi.Arguments = ConvertTo-ToolFaultCommandLine -Arguments $all
            $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true
            $p = [System.Diagnostics.Process]::Start($psi)
            @($p.StandardOutput.ReadToEnd().Trim() -split '\r?\n') | Should -Be $expected
        }
    }
    It 'lets only the current user open the elevation pipe' {
        InModuleScope ToolFault {
            $server = New-ToolFaultPipeServer -Name ('tf-test-' + [guid]::NewGuid().ToString('N'))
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
        InModuleScope ToolFault -Parameters @{ N = $name } {
            $h = ConvertFrom-ToolFaultJsonHashtable -Json '{"a":{"b":[1]},"e":[],"n":null}'
            $h['a'] | Should -BeOfType [System.Collections.IDictionary]
            , $h['a']['b'] | Should -BeOfType [array]
            , $h['e'] | Should -BeOfType [array]
            $h.ContainsKey('n') | Should -BeTrue
        }
        $out = Join-Path $env:TOOLFAULT_DATA_DIR 'exported.json'
        try {
            Set-ToolFaultSetupProfile -Value @{ 'test.name' = $name }
            (Get-ToolFaultSetupProfile | Out-String) | Should -Match $name
            Export-ToolFaultSetupProfile -Path $out
            [IO.File]::ReadAllBytes($out)[0] | Should -Be 0x7B   # no BOM
            Set-ToolFaultSetupProfile -Remove 'test.name'
            Import-ToolFaultSetupProfile -Path $out
            InModuleScope ToolFault { (Get-ToolFaultSetupProfileData)['test.name'] } | Should -Be $name
        } finally { Set-ToolFaultSetupProfile -Remove 'test.name' }
    }
    It 'keeps a profile''s encoding and bytes when it edits the managed block' {
        $old = $env:TOOLFAULT_PROFILE_PATH
        $env:TOOLFAULT_PROFILE_PATH = Join-Path $env:TOOLFAULT_DATA_DIR 'enc-profile.ps1'
        try {
            $text = '# caf' + [char]0xE9 + "`r`n"
            $latin = [Text.Encoding]::GetEncoding(28591)
            foreach ($enc in [Text.UTF8Encoding]::new($false), [Text.UTF8Encoding]::new($true), [Text.UnicodeEncoding]::new($false, $true), $latin) {
                [IO.File]::WriteAllText($env:TOOLFAULT_PROFILE_PATH, $text, $enc)
                $before = [IO.File]::ReadAllBytes($env:TOOLFAULT_PROFILE_PATH)
                InModuleScope ToolFault {
                    Set-ToolFaultProfileBlock -Lines @('Get-Date') | Should -BeTrue
                    Test-ToolFaultProfileBlockLine -Line 'Get-Date' | Should -BeTrue
                    Set-ToolFaultProfileBlock -Lines @() | Should -BeTrue
                }
                [IO.File]::ReadAllBytes($env:TOOLFAULT_PROFILE_PATH) | Should -Be $before
            }
        } finally { $env:TOOLFAULT_PROFILE_PATH = $old }
    }
    It 'says -SuggestOnly is unavailable in Windows PowerShell and changes nothing' -Skip:($PSVersionTable.PSVersion.Major -ge 6) {
        Enable-ToolFault -SuggestOnly -ErrorAction SilentlyContinue -ErrorVariable err
        "$err" | Should -Match 'needs PowerShell 7\.4'
        InModuleScope ToolFault { $script:HandlerEnabled | Should -BeFalse }
    }
}

Describe 'Install-Tool' {
    BeforeEach {
        $script:bin = Join-Path $env:TOOLFAULT_DATA_DIR ('bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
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
        InModuleScope ToolFault -Parameters @{ R = $fake.Runner; C = $con } {
            $script:ProcessRunnerOverride = $R; $script:ConsoleAdapter = $C
            $script:InstalledCommandOverride = { param($c, $t) $null }
        }
    }
    AfterEach {
        $env:PATH = $pathBefore
        InModuleScope ToolFault { $script:ProcessRunnerOverride = $null; $script:InstalledCommandOverride = $null; $script:ConsoleAdapter = $null }
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR '*') -Include learned.json, config.json, no-policy.json -ErrorAction SilentlyContinue
        InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force; $null = Get-ToolFaultEffectiveConfig -Refresh }
    }

    It 'installs exactly the named tools without a prompt, although they share a command' {
        $r = @(Install-Tool -ID tfdemo, tfone, tftwo -WarningAction SilentlyContinue)
        $r.Id | Should -Be @('tfdemo', 'tfone', 'tftwo')
        $r.Status | Should -Be @('Installed', 'Installed', 'Installed')
        $con.State.Prompts.Count | Should -Be 0
        $pk = @($fake.Log | ForEach-Object { $_.Arguments } | Where-Object { $_ -like 'Test.*' })
        $pk | Should -Be @('Test.TfDemo', 'Test.one', 'Test.two')
        $h = @(Get-ToolFaultHistory -Last 1)
        $h[0].consentMode | Should -Be 'Explicit'
        InModuleScope ToolFault { Get-ToolFaultLearnedPreference -Command tfdemo } | Should -BeNullOrEmpty
    }
    It 'works in a non-interactive session' {
        $quiet = New-FakeConsole -Interactive $false
        InModuleScope ToolFault -Parameters @{ C = $quiet } { $script:ConsoleAdapter = $C }
        (Install-Tool tfdemo).Status | Should -Be 'Installed'
    }
    It 'uses the other scope with a warning, unless -Scope was given' {
        $r = Install-Tool tfone -WarningVariable w -WarningAction SilentlyContinue
        $r.Scope | Should -Be 'AllUsers'
        "$w" | Should -Match 'does not support CurrentUser scope; using AllUsers'
        $fake.Log.Clear()
        Install-Tool tftwo -Scope CurrentUser -ErrorAction SilentlyContinue -ErrorVariable e | Should -BeNullOrEmpty
        "$e" | Should -Match "Available in 'AllUsers' scope"
        $fake.Log.Count | Should -Be 0
    }
    It 'reports an unknown id and still installs the rest' {
        $r = @('nosuchtool', 'tfshared', 'tfdemo' | Install-Tool -ErrorAction SilentlyContinue -ErrorVariable e)
        $r.Id | Should -Be @('tfdemo')
        "$e" | Should -Match "no catalog tool has the id 'nosuchtool'"
        "$e" | Should -Match "'tfshared'; use one of these ids: tfone, tftwo"
    }
    It 'accepts a command name that only one tool provides' {
        (Install-Tool tfdemo2).Id | Should -Be 'tfdemo'
    }
    It 'tries again after an earlier failure' {
        $failing = New-FakeRunner -BinDir $bin -InstallExit 1603
        InModuleScope ToolFault -Parameters @{ R = $failing.Runner } { $script:ProcessRunnerOverride = $R }
        Install-Tool tfdemo -Scope CurrentUser -ErrorAction SilentlyContinue -WarningAction SilentlyContinue | Should -BeNullOrEmpty
        (Resolve-ToolFault -Name tfdemo2 -Scope CurrentUser).CanProceed | Should -BeFalse
        InModuleScope ToolFault -Parameters @{ R = $fake.Runner } { $script:ProcessRunnerOverride = $R }
        (Install-Tool tfdemo -Scope CurrentUser).Status | Should -Be 'Installed'
    }
    It 'gets past the start failure 0.2.0 recorded for wt, and reports the missing winget' {
        InModuleScope ToolFault {
            $script:CachedPlatformInfo.IsElevated = $false
            $t = $script:ToolIdIndex['windows-terminal']
            $msg = "Install of 'Windows Terminal' (winget Microsoft.WindowsTerminal) failed with exit code -1. Exception calling `"Start`" with `"1`" argument(s): `"An error occurred trying to start process 'winget' with working directory 'C:\x'. The system cannot find the file specified.`""
            $null = Add-ToolFaultObservation -Tool $t -Recipe $t.recipes[0] -Result failed -Scope CurrentUser -ErrorMessage $msg
        }
        (Resolve-ToolFault -Name wt -Scope CurrentUser).Reason | Should -Match 'needs winget'
        Install-Tool wt -ErrorAction SilentlyContinue -ErrorVariable e | Should -BeNullOrEmpty
        "$e" | Should -Match "(?m)^Installing 'wt' needs winget .*`nIn an administrator PowerShell, run:`n  Install-Module .*`n  Repair-WinGetPackageManager -AllUsers`n"
    }
    It 'adds winget without a prompt in an administrator session, then installs the tool' {
        Set-DemoLearnedCatalog -BinDir $bin -Requires winget
        $apps = Join-Path $env:TOOLFAULT_DATA_DIR 'fakeapps'
        New-Item -ItemType Directory (Join-Path $apps 'Microsoft\WindowsApps') -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $apps 'Microsoft\WindowsApps\winget.exe'), [byte[]]@())   # like an app alias: nothing to read
        $oldLocal = $env:LOCALAPPDATA; $env:LOCALAPPDATA = $apps
        $was = InModuleScope ToolFault { $script:CachedPlatformInfo.IsElevated; $script:CachedPlatformInfo.IsElevated = $true }
        try {
            $r = Install-Tool tfdemo -Scope CurrentUser
            $r.Status | Should -Be 'Installed'
            $con.State.Prompts.Count | Should -Be 0
            $fake.Log[0].Arguments | Should -Contain '-EncodedCommand'
            @($fake.Log | Where-Object { $_.Arguments -contains 'Test.TfDemo' }).Count | Should -Be 1
            (Get-Content (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json') -Raw) | Should -Not -Match 'winget-bootstrap'
        } finally {
            $env:LOCALAPPDATA = $oldLocal
            InModuleScope ToolFault -Parameters @{ W = $was } { $script:CachedPlatformInfo.IsElevated = $W }
        }
    }
    It 'skips a tool that is already installed' {
        InModuleScope ToolFault { $script:InstalledCommandOverride = { param($c, $t) 'C:\x\tfdemo.exe' } }
        (Install-Tool tfdemo).Status | Should -Be 'AlreadyInstalled'
        $fake.Log.Count | Should -Be 0
    }
    It 'installs nothing with -WhatIf' {
        Install-Tool tfdemo -WhatIf | Should -BeNullOrEmpty
        $fake.Log.Count | Should -Be 0
    }
    It 'overrides the user''s NeverFault list but not policy, for any command of the tool' {
        $null = Set-ToolFaultConfig -NeverFault @('tfdemo')
        (Install-Tool tfdemo).Status | Should -Be 'Installed'
        $fake.Log.Clear()
        '{"DenyCommands":["tfdemo2"]}' | Set-Content -LiteralPath $env:TOOLFAULT_POLICY_PATH
        Install-Tool tfdemo -ErrorAction SilentlyContinue -ErrorVariable e | Should -BeNullOrEmpty
        "$e" | Should -Match 'DenyCommands'
        $fake.Log.Count | Should -Be 0
    }
    It 'reports why an install failed' {
        $failing = New-FakeRunner -BinDir $bin -InstallExit 1603
        InModuleScope ToolFault -Parameters @{ R = $failing.Runner } { $script:ProcessRunnerOverride = $R }
        Install-Tool tfdemo -ErrorAction SilentlyContinue -ErrorVariable e -WarningAction SilentlyContinue | Should -BeNullOrEmpty
        "$e" | Should -Match 'exit code 1603'
    }
}

Describe 'Notepad++ in place of a missing Notepad' {
    BeforeEach {
        $env:TOOLFAULT_PROFILE_PATH = Join-Path $env:TOOLFAULT_DATA_DIR 'np-profile.ps1'
        Set-Content -LiteralPath $env:TOOLFAULT_PROFILE_PATH -Value '# mine'
        $script:pathBefore = $env:PATH
        $script:npDir = Join-Path $env:TOOLFAULT_DATA_DIR 'Notepad++'
        New-Item -ItemType Directory $npDir -Force | Out-Null
        $script:world = @{ Notepad = $null; Npp = $null; Installs = 0; Inits = [System.Collections.Generic.List[string]]::new() }
        $con = New-FakeConsole -Answers @('y'); $script:npCon = $con
        InModuleScope ToolFault -Parameters @{ W = $world; D = $npDir; C = $con } {
            $world = $W; $dir = $D; $exe = Join-Path $D 'notepad++.exe'   # GetNewClosure captures locals only
            $script:ConsoleAdapter = $C
            $script:InstalledCommandOverride = { param($c, $t) switch ($c) { 'winget' { 'winget' } 'notepad' { $world.Notepad } 'notepad++' { $world.Npp } } }.GetNewClosure()
            $script:ProcessRunnerOverride = { param($f, $a) if ("$a" -match 'Notepad\+\+\.Notepad\+\+') { $world.Installs++; $world.Npp = $exe }; [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = ''; Elevated = $false } }.GetNewClosure()
            $script:SessionInitOverride = { param($l) $world.Inits.Add($l); $true }.GetNewClosure()
            Mock Find-ToolFaultBinary { [pscustomobject]@{ Path = $exe; Source = 'hints'; Directories = @($dir) } }.GetNewClosure()
            Mock Invoke-ToolFaultVerifyCommand { [pscustomobject]@{ Passed = $true; BinArch = 'x64'; Runtime = $null; ToolVersion = '8'; Error = $null } }
            Mock Add-ToolFaultPersistentPath { @() }
        }
        $script:profileText = { Get-Content -LiteralPath $env:TOOLFAULT_PROFILE_PATH -Raw }
    }
    AfterEach {
        $env:PATH = $pathBefore
        InModuleScope ToolFault { $script:ConsoleAdapter = $null; $script:InstalledCommandOverride = $null; $script:ProcessRunnerOverride = $null; $script:SessionInitOverride = $null }
        Remove-Item $env:TOOLFAULT_PROFILE_PATH, (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        Remove-Item Env:TOOLFAULT_PROFILE_PATH -ErrorAction SilentlyContinue
        InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force }
    }
    It 'typed: says what it will do before asking, installs, and adds the alias' {
        $r = Invoke-ToolFault -Name notepad -Scope AllUsers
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
        InModuleScope ToolFault -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        { Invoke-ToolFault -Name notepad -Scope AllUsers } | Should -Throw
        $world.Installs | Should -Be 0
        & $profileText | Should -Not -Match 'Set-Alias'
    }
    It 'Install-Tool notepad tells the user and does the same without a prompt' {
        $r = Install-Tool notepad -WarningVariable w -WarningAction SilentlyContinue
        $r.Id | Should -Be 'notepadplusplus'
        $r.Status | Should -Be 'Installed'
        "$w" | Should -Match 'notepad is not on this machine.*Using Notepad\+\+ in its place'
        $npCon.State.Prompts.Count | Should -Be 0
        & $profileText | Should -Match 'Set-Alias -Name notepad'
    }
    It 'uses a Notepad++ that is already installed, and only adds the alias' {
        $world.Npp = Join-Path $npDir 'notepad++.exe'
        (Invoke-ToolFault -Name notepad).Path | Should -BeLike '*notepad++.exe'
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
        (Resolve-ToolFault -Name notepad).Reason | Should -Match 'already on this machine'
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
        $line = InModuleScope ToolFault { ($script:ToolIdIndex['notepadplusplus'].setup | Where-Object unlessCommand).sessionInit }
        $hostExe = InModuleScope ToolFault { Get-ToolFaultHostPath }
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
            $tool = @{
                id = 'dichromate-browser'; name = 'Dichromate'; category = 'discovered'; commands = @($Command); commandsSource = 'manifest'
                verify = @{ type = 'exists'; command = $Command }
                recipes = @(@{ mechanism = 'winget'; package = 'Dichromate.Browser'; source = 'winget'; requires = @('winget'); arch = @('arm64'); scopes = @(); minOS = $null
                        path = @{ hints = @(); persist = 'manager' }; provenance = @{ source = 'index'; publisher = 'The Dichromate Authors'; checked = '2026-12-26' } })
                observations = @(@{ date = '2026-12-26'; osVersion = '10.0.28000.0'; arch = 'arm64'; scope = 'AllUsers'; mechanism = 'winget'; package = 'Dichromate.Browser'; result = $Result; catalogVersion = '2026.12.26' })
            }
            @{ schema = 1; os = 'windows'; generated = '2026-12-26'; preferences = $Preferences; tools = @($tool) } | ConvertTo-Json -Depth 10 |
                Set-Content (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json')
            InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force; $script:InstalledCommandOverride = { param($c, $t) if ($c -eq 'winget') { 'winget' } } }
        }
    }
    AfterAll {
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json') -ErrorAction SilentlyContinue
        InModuleScope ToolFault { $script:InstalledCommandOverride = $null; Initialize-ToolFaultCatalogIndex -Force }
    }
    It 'do not compete with the catalog for a command (scope <_>)' -ForEach 'CurrentUser', 'AllUsers' {
        Set-SavedSearchResult -Command chrome -Result failed
        $p = Resolve-ToolFault -Name chrome -Scope $_
        $p.IsAmbiguous | Should -BeFalse
        @($p.Steps.Package) | Should -Not -Contain 'Dichromate.Browser'
        if ($_ -eq 'AllUsers') { $p.Steps.Package | Should -Be 'Google.Chrome' } else { $p.ScopeFallback.AlternateScope | Should -Be 'AllUsers' }
    }
    It 'stay available when the user chose them' {
        Set-SavedSearchResult -Command chrome -Result ok -Preferences @{ chrome = 'dichromate-browser' }
        (Resolve-ToolFault -Name chrome -Scope AllUsers).Steps[0].Package | Should -Be 'Dichromate.Browser'
    }
    It 'keep the trust of a search until they have worked, and let winget choose the architecture' {
        Set-SavedSearchResult -Command tfunlisted -Result failed
        $s = (Resolve-ToolFault -Name tfunlisted -Scope CurrentUser).Steps[0]
        $s.Trust | Should -Be 'Index'
        $s.Arch | Should -Be 'any'
        Set-SavedSearchResult -Command tfunlisted -Result ok
        (Resolve-ToolFault -Name tfunlisted -Scope CurrentUser).Steps[0].Trust | Should -Be 'Catalog'
    }
    It 'are not recorded with an architecture nobody checked' {
        InModuleScope ToolFault {
            $c = New-ToolFaultSyntheticCandidate -CommandName x -Mechanism winget -Package A.B -DisplayName B -Source winget -Publisher P -ResolverSource Index -Trust Index -Platform (Get-ToolFaultPlatformInfo)
            $c.Tool.recipes[0].arch | Should -Be 'any'
            (Get-ToolFaultInstallCommandSpec -Recipe $c.Tool.recipes[0] -Scope CurrentUser -Arch any).Arguments | Should -Not -Contain '--architecture'
        }
    }
}

Describe 'Failure reports' {
    BeforeEach {
        $script:bin = Join-Path $env:TOOLFAULT_DATA_DIR ('bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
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
            [pscustomobject]@{ ExitCode = 0; StdOut = "https://github.com/jpsnover/Toolfault/issues/42`n"; StdErr = ''; Elevated = $false }
        }
        InModuleScope ToolFault -Parameters @{ O = $open; R = $runner } {
            $script:OpenUrlOverride = $O; $script:ProcessRunnerOverride = $R
            $script:InstalledCommandOverride = { param($c, $t) $null }
        }
        function Invoke-Failing([string[]]$Answers) {
            $c = New-FakeConsole -Answers (@('y') + $Answers)   # the first yes is consent to install
            InModuleScope ToolFault -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
            try { Invoke-ToolFault -Name tfdemo -Scope CurrentUser -WarningAction SilentlyContinue } catch { $c.State | Add-Member Thrown $_ }
            $c.State
        }
    }
    AfterEach {
        $env:PATH = $pathBefore
        InModuleScope ToolFault { $script:ProcessRunnerOverride = $null; $script:InstalledCommandOverride = $null; $script:ConsoleAdapter = $null }
        Block-ToolFaultIssueTraffic
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'failures') -Recurse -ErrorAction SilentlyContinue
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR '*') -Include learned.json, config.json, no-policy.json -ErrorAction SilentlyContinue
        InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force; $null = Get-ToolFaultEffectiveConfig -Refresh }
    }

    It 'gives every data file a version' {
        foreach ($f in Get-ChildItem (Join-Path $RepoRoot 'ToolFault/Catalog') -Filter *.json) {
            ((Get-Content $f.FullName -Raw | ConvertFrom-Json).version -as [version]) | Should -Not -BeNullOrEmpty -Because $f.Name
        }
    }
    It 'saves the versions, platform, command and error, without personal data' {
        $s = Invoke-Failing @('y', 'n')
        $s.Thrown.Exception | Should -BeOfType [System.Management.Automation.CommandNotFoundException]
        $f = @(Get-ToolFaultFailure)
        $f.Count | Should -Be 1
        $f[0].Title | Should -Match '^Install failed: tfdemo \(winget Test\.TfDemo\), exit -1978335212 \(0x8A150014\) on (x64|arm64)$'
        $r = $f[0].Report
        $catalog = (Get-Content (Join-Path $RepoRoot 'ToolFault/Catalog/windows.json') -Raw | ConvertFrom-Json).version
        $module = (Get-Module ToolFault).Version
        foreach ($want in "| ToolFault | ``$module``", "| Catalog | ``$catalog (bundled, sha256 ", '| OS | `Windows ', 'build ', '| Architecture | `', '| PowerShell | `', 'install --id Test.TfDemo --exact', '-> exit -1978335212', '"package":"Test.TfDemo"', $f[0].Fingerprint, 'https://cdn.example/x.zip?<query>') {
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
            Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'failures') -Recurse
            Set-DemoLearnedCatalog -BinDir $bin
        }
        $s = Invoke-Failing @('y', 'y')
        $opened.Count | Should -Be 1
        $opened[0] | Should -Match '^https://github\.com/jpsnover/Toolfault/issues/new\?title='
        $opened[0].Length | Should -BeLessOrEqual 7500
        ($s.Output -join "`n").Contains((Get-ToolFaultFailure)[0].Report) | Should -BeTrue
    }
    It 'asks once for the same failure, and never again after X' {
        (Invoke-Failing @('n')).Prompts | Should -HaveCount 2
        Set-DemoLearnedCatalog -BinDir $bin
        (Invoke-Failing @('n')).Prompts | Should -HaveCount 1
        Remove-Item (Join-Path $env:TOOLFAULT_DATA_DIR 'failures') -Recurse
        Set-DemoLearnedCatalog -BinDir $bin
        $null = Invoke-Failing @('x')
        (Get-ToolFaultConfig).IssueReports | Should -Be 'Off'
    }
    It 'files through gh when it is signed in, and stops at an existing issue' {
        $null = Invoke-Failing @('n')
        InModuleScope ToolFault { $script:GhSignedInOverride = $true }
        $r = Submit-ToolFaultIssue -Force
        $r.Status | Should -Be 'reported'
        $r.Url | Should -Be 'https://github.com/jpsnover/Toolfault/issues/42'
        InModuleScope ToolFault { $script:IssueSearchOverride = { param($fp) if ($fp -match '^tf[0-9a-f]{12}$') { 'https://github.com/jpsnover/Toolfault/issues/7' } } }
        (Submit-ToolFaultIssue -Force).Url | Should -Be 'https://github.com/jpsnover/Toolfault/issues/7'
        $opened.Count | Should -Be 0
    }
    It 'Submit-ToolFaultIssue needs approval, and policy can forbid it' {
        $null = Invoke-Failing @('n')
        $q = New-FakeConsole -Interactive $false
        InModuleScope ToolFault -Parameters @{ C = $q } { $script:ConsoleAdapter = $C }
        Submit-ToolFaultIssue -ErrorAction SilentlyContinue -ErrorVariable e | Should -BeNullOrEmpty
        "$e" | Should -Match 'nobody is here'
        '{"ForbidIssueReports":true}' | Set-Content -LiteralPath $env:TOOLFAULT_POLICY_PATH
        Submit-ToolFaultIssue -Force -ErrorAction SilentlyContinue -ErrorVariable e | Should -BeNullOrEmpty
        "$e" | Should -Match 'policy'
        $opened.Count | Should -Be 0
    }
    It 'Install-Tool does not ask, and says how to report' {
        $c = New-FakeConsole -Answers @('y', 'y')
        InModuleScope ToolFault -Parameters @{ C = $c } { $script:ConsoleAdapter = $C }
        Install-Tool tfdemo -Scope CurrentUser -ErrorAction SilentlyContinue -ErrorVariable e -WarningAction SilentlyContinue
        $c.State.Prompts.Count | Should -Be 0
        "$e" | Should -Match "Submit-ToolFaultIssue $((Get-ToolFaultFailure)[0].Id)"
    }
    It 'does not offer to report what the project cannot fix' {
        InModuleScope ToolFault {
            Test-ToolFaultTransientExit -Mechanism winget -ExitCode 0x8A15010C | Should -BeTrue   # cancelled
            Test-ToolFaultTransientExit -Mechanism winget -ExitCode 0x8A150107 | Should -BeTrue   # no network
            Test-ToolFaultTransientExit -Mechanism winget -ExitCode 0x8A150014 | Should -BeFalse  # package not found
            Test-ToolFaultTransientExit -Mechanism npm -ExitCode 1 | Should -BeFalse
        }
    }
    It 'reports an unexpected ToolFault error with its stack' {
        InModuleScope ToolFault { $script:ProcessRunnerOverride = { throw [System.InvalidOperationException]::new('kaboom') } }
        $s = Invoke-Failing @('n')
        $s.Thrown.Exception.Message | Should -Match 'kaboom'
        $f = (Get-ToolFaultFailure)[0]
        $f.Title | Should -Match '^ToolFault error: tfdemo'
        $f.Report | Should -Match '(?s)kaboom.*\*\*Stack\*\*.*Invoke-ToolFault'
    }
    It 'keeps the top and the fingerprint when a report is too long for a link' {
        InModuleScope ToolFault {
            $f = [pscustomobject]@{ title = 'T'; body = 'TOPLINE ' + ('x y ' * 5000) + ' tfabcdef123456'; detail = 'z' * 9000 }
            $l = Get-ToolFaultIssueUrl -Failure $f
            $l.Complete | Should -BeFalse
            $l.Url.Length | Should -BeLessOrEqual 7500
            $l.Url | Should -Match 'TOPLINE.*tfabcdef123456'
        }
    }
    It 'takes errors from a UTF-16 installer log written during the install' {
        $dir = Join-Path $env:TOOLFAULT_DATA_DIR 'logs'
        New-Item -ItemType Directory $dir -Force | Out-Null
        $lines = @('Error 1722. There is a problem') + (1..100 | ForEach-Object { "Property $_" })
        [IO.File]::WriteAllLines((Join-Path $dir 'Pkg-1.log'), [string[]]$lines, [Text.Encoding]::Unicode)
        InModuleScope ToolFault -Parameters @{ D = $dir } {
            $t = Get-ToolFaultInstallerLogs -SinceUtc ([DateTime]::UtcNow.AddMinutes(-1)) -Directory $D
            $t | Should -Match 'Error 1722'
            $t | Should -Match 'Property 100'
            Get-ToolFaultInstallerLogs -SinceUtc ([DateTime]::UtcNow.AddMinutes(5)) -Directory $D | Should -BeNullOrEmpty
        }
    }
    It 'prefers the higher catalog version, and retries a recipe that failed with another one' {
        InModuleScope ToolFault {
            $a = [pscustomobject]@{ version = '2026.12.26.1'; generated = '2026-12-26' }
            $b = [pscustomobject]@{ version = '2026.12.26'; generated = '2026-12-26' }
            Test-ToolFaultNewerCatalog -A $a -B $b | Should -BeTrue
            Test-ToolFaultNewerCatalog -A $b -B $a | Should -BeFalse
            Test-ToolFaultNewerCatalog -A ([pscustomobject]@{ generated = '2027-01-01' }) -B $b | Should -BeTrue
        }
        $null = Invoke-Failing @('n')
        (Resolve-ToolFault -Name tfdemo -Scope CurrentUser).CanProceed | Should -BeFalse
        $p = Join-Path $env:TOOLFAULT_DATA_DIR 'learned.json'
        $j = Get-Content $p -Raw | ConvertFrom-Json
        ($j.tools | Where-Object id -eq 'tfdemo').observations[0].catalogVersion = '2020.1.1'
        $j | ConvertTo-Json -Depth 15 | Set-Content $p
        InModuleScope ToolFault { Initialize-ToolFaultCatalogIndex -Force }
        (Resolve-ToolFault -Name tfdemo -Scope CurrentUser).CanProceed | Should -BeTrue
    }
}
Describe 'Release build' {
    It 'inlines every script into one module that exports the same commands' -Skip:(-not (Get-Command pwsh -CommandType Application -ErrorAction Ignore)) {
        $out = Join-Path $env:TOOLFAULT_DATA_DIR 'build\ToolFault'
        $null = pwsh -NoProfile -File (Join-Path $RepoRoot 'Scripts/Build-Module.ps1') -OutputPath $out   # the build needs PowerShell 7
        Test-Path (Join-Path $out 'Private') | Should -BeFalse
        Test-Path (Join-Path $out 'Catalog/windows.setup.json') | Should -BeTrue
        $built = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -NonInteractive -Command "`$env:TOOLFAULT_DATA_DIR = '$($env:TOOLFAULT_DATA_DIR)\build-data'; Import-Module '$out\ToolFault.psd1'; (Get-Command -Module ToolFault).Name | Sort-Object; (Get-ToolFaultRecipe -Command git).setup[0].id"
        $expected = @((Get-Command -Module ToolFault).Name | Sort-Object) + 'git.identity'
        $built | Should -Be $expected
    }
}
