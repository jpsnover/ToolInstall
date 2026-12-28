function Test-TIRecipe {
    <#
    .SYNOPSIS
        Installs a tool, checks that it works, and uninstalls it again, to prove a catalog entry.
    .DESCRIPTION
        For people who maintain the catalog. It really installs and uninstalls the tool, without a
        ToolInstall prompt, and records the result on this PC.

        It does not check whether you already have the tool. If you do, it can be uninstalled at the end.
        Use -KeepInstalled, or run it on a machine that you can throw away. What the tool needs, such as
        Node.js for npm packages, must be installed already.
    .PARAMETER Command
        The command whose catalog entry to test, such as rg. If several tools provide it, the first one by
        id is tested; use -Id to choose.
    .PARAMETER Id
        The catalog id to test, such as ripgrep.
    .PARAMETER InputObject
        A catalog entry to test, from Get-TIRecipe or Find-TIRecipe. It also accepts one that you made from
        JSON, so you can test an entry before you add it to the catalog.
    .PARAMETER Scope
        Installs for CurrentUser, which is the default, or AllUsers. If the entry does not support that
        scope, the other one is used. The Scope property of the result says which.
    .PARAMETER KeepInstalled
        Leaves the tool installed.
    .PARAMETER WhatIf
        Shows what would be tested, without installing anything.
    .PARAMETER Confirm
        Asks before each test.
    .EXAMPLE
        Test-TIRecipe -Id jq -WhatIf

        Shows which package would be tested.
    .EXAMPLE
        Test-TIRecipe -Id jq

        Installs jq, checks it and uninstalls it.
    .EXAMPLE
        Get-TIRecipe -Category kubernetes | Test-TIRecipe | Where-Object { -not $_.Passed }

        Tests every Kubernetes tool and shows the ones that failed.
    .EXAMPLE
        Get-Content .\new-tool.json -Raw | ConvertFrom-Json | Test-TIRecipe -KeepInstalled

        Tests an entry that is not in the catalog yet, and keeps the tool.
    .INPUTS
        Catalog entries, such as those from Get-TIRecipe.
    .OUTPUTS
        ToolInstall.RecipeTestResult. Passed is the overall result, and Errors says what went wrong.
    .LINK
        Get-TIRecipe
    #>
    [CmdletBinding(DefaultParameterSetName = 'ByCommand', SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, ParameterSetName = 'ByCommand', Position = 0)][string]$Command,
        [Parameter(Mandatory, ParameterSetName = 'ById')][string]$Id,
        [Parameter(Mandatory, ParameterSetName = 'ByRecipe', ValueFromPipeline)][psobject]$InputObject,
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope = 'CurrentUser',
        [switch]$KeepInstalled
    )

    process {
        # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
        trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }
        $plat = Get-TIPlatformInfo
        $cfg = Get-TIEffectiveConfig

        $tool = $null
        if ($PSCmdlet.ParameterSetName -eq 'ByRecipe') {
            $tool = $InputObject
        } elseif ($PSCmdlet.ParameterSetName -eq 'ById') {
            $tool = Get-TIRecipe -Id $Id | Select-Object -First 1
        } else {
            $tool = Get-TIRecipe -Command $Command | Select-Object -First 1
        }

        if ($null -eq $tool) {
            throw (New-TIError -Goal 'Testing a recipe' -Problem "The catalog has no recipe for '$(if ($Id) { $Id } else { $Command })'." -NextSteps "Search for the right name: Find-TIRecipe -Query '$(if ($Id) { $Id } else { $Command })'", 'See the ids that exist: Get-TIRecipe | Select-Object id, name' -ErrorId RecipeNotFound -Category ObjectNotFound)
        }

        $targetCmd = if ($PSCmdlet.ParameterSetName -eq 'ByCommand') { $Command } else { @($tool.commands)[0] }
        $cand = [pscustomobject]@{
            Tool           = $tool
            ResolverSource = if ($tool.CatalogLayer) { $tool.CatalogLayer } else { 'Shipped' }
            Trust          = 'Catalog'
            Publisher      = $null
            Reason         = $null
        }
        $fit = Select-TIFittingRecipes -CommandName $targetCmd -Candidates @($cand) -RequestedScope $Scope -Platform $plat -Config $cfg
        $chosen = if ($fit.Matches.Count -gt 0) {
            $fit.Matches[0]
        } elseif ($fit.ScopeFallbackAvailable -and $fit.AlternateMatches.Count -gt 0) {
            $fit.AlternateMatches[0]
        } else {
            return [pscustomobject]@{
                PSTypeName         = 'ToolInstall.RecipeTestResult'
                ToolId             = $tool.id
                Command            = $targetCmd
                Passed             = $false
                InstallSucceeded   = $false
                BinaryPath         = $null
                BinArch            = $null
                ArchMatchesPlan    = $false
                VerifyPassed       = $false
                UninstallSucceeded = $false
                Observation        = $null
                Errors             = @("No fitting recipe for $($plat.OS)/$($plat.NativeArch) in scope '$Scope'.")
            }
        }

        $recipe = $chosen.Recipe
        $errors = [System.Collections.Generic.List[string]]::new()

        if (-not $PSCmdlet.ShouldProcess("$($tool.id) ($($recipe.mechanism) $($recipe.package))", 'Install, verify, and uninstall ToolInstall recipe')) {
            return
        }

        $beforeSnap = Get-TIRegistryPathSnapshot
        $cmdSpec = Get-TIInstallCommandSpec -Recipe $recipe -Scope $chosen.Scope -Arch $chosen.Arch -Platform $plat

        $installOk = $false
        if ($recipe.mechanism -eq 'preinstalled') {
            $installOk = $true
        } elseif ($recipe.mechanism -eq 'url') {
            try {
                $res = Invoke-TIUrlInstall -Recipe $recipe -ResolverSource $chosen.ResolverSource
                $installOk = ($res.ExitCode -eq 0)
                if (-not $installOk) { $errors.Add("URL install exited with $($res.ExitCode): $($res.StdErr)") }
            } catch {
                $errors.Add($_.Exception.Message)
            }
        } else {
            $res = Invoke-TIProcess -FilePath $cmdSpec.FilePath -Arguments $cmdSpec.Arguments -Elevate:($cmdSpec.NeedsElevatedCaller) -ElevationMethod $cmdSpec.ElevationMethod
            $installOk = ($res.ExitCode -eq 0)
            if (-not $installOk) { $errors.Add("Install exited with $($res.ExitCode): $($res.StdErr)") }
        }

        $afterSnap = Get-TIRegistryPathSnapshot
        $regDiff = Get-TIRegistryPathDiff -Before $beforeSnap -After $afterSnap

        $binPath = $null
        $verifyRes = $null
        $obs = $null

        if ($installOk) {
            $loc = Find-TIBinary -CommandName $targetCmd -Recipe $recipe -Scope $chosen.Scope -RegistryDiffDirs $regDiff
            if ($null -ne $loc) {
                $binPath = $loc.Path
                $null = Add-TISessionPath -Directories $loc.Directories
                $verifyRes = Invoke-TIVerifyCommand -Tool $tool -BinaryPath $binPath -PlannedArch $chosen.Arch -Platform $plat
                if (-not $verifyRes.Passed) { $errors.Add($verifyRes.Error) }
            } else {
                $errors.Add("Could not locate installed binary '$targetCmd'.")
            }
        }

        $passed = ($installOk -and $null -ne $verifyRes -and $verifyRes.Passed)

        $obs = Add-TIObservation `
            -Tool $tool `
            -Recipe $recipe `
            -Result $(if ($passed) { 'ok' } else { 'failed' }) `
            -Scope $chosen.Scope `
            -BinArch $(if ($verifyRes) { $verifyRes.BinArch } else { $null }) `
            -ToolVersion $(if ($verifyRes) { $verifyRes.ToolVersion } else { $null }) `
            -Location $binPath `
            -Runtime $(if ($verifyRes) { $verifyRes.Runtime } else { $null }) `
            -ErrorMessage $(if ($errors.Count -gt 0) { $errors -join '; ' } else { $null })

        $uninstallOk = $true
        if (-not $KeepInstalled -and $installOk -and $recipe.mechanism -notin @('preinstalled', 'url')) {
            $unSpec = Get-TIUninstallCommandSpec -Recipe $recipe -Scope $chosen.Scope -Platform $plat
            if ($unSpec.FilePath) {
                $unRes = Invoke-TIProcess -FilePath $unSpec.FilePath -Arguments $unSpec.Arguments -Elevate:($unSpec.NeedsElevatedCaller) -ElevationMethod $unSpec.ElevationMethod
                $uninstallOk = ($unRes.ExitCode -eq 0)
                if (-not $uninstallOk) { $errors.Add("Uninstall exited with $($unRes.ExitCode): $($unRes.StdErr)") }
            }
        }

        return [pscustomobject]@{
            PSTypeName         = 'ToolInstall.RecipeTestResult'
            ToolId             = $tool.id
            Command            = $targetCmd
            Mechanism          = $recipe.mechanism
            Package            = $recipe.package
            Scope              = $chosen.Scope
            PlannedArch        = $chosen.Arch
            Passed             = $passed
            InstallSucceeded   = $installOk
            BinaryPath         = $binPath
            BinArch            = if ($verifyRes) { $verifyRes.BinArch } else { $null }
            ArchMatchesPlan    = if ($verifyRes) { $verifyRes.ArchMatched } else { $false }
            VerifyPassed       = if ($verifyRes) { $verifyRes.Passed } else { $false }
            ToolVersion        = if ($verifyRes) { $verifyRes.ToolVersion } else { $null }
            VerifyOutput       = if ($verifyRes) { $verifyRes.Output } else { $null }
            UninstallSucceeded = $uninstallOk
            Observation        = $obs
            Errors             = $errors.ToArray()
        }
    }
}
