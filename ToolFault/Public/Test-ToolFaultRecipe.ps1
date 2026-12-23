function Test-ToolFaultRecipe {
    [CmdletBinding(DefaultParameterSetName = 'ByCommand', SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, ParameterSetName = 'ByCommand', Position = 0)][string]$Command,
        [Parameter(Mandatory, ParameterSetName = 'ById')][string]$Id,
        [Parameter(Mandatory, ParameterSetName = 'ByRecipe', ValueFromPipeline)][psobject]$InputObject,
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope = 'CurrentUser',
        [switch]$KeepInstalled
    )

    process {
        $plat = Get-ToolFaultPlatformInfo
        $cfg = Get-ToolFaultEffectiveConfig

        $tool = $null
        if ($PSCmdlet.ParameterSetName -eq 'ByRecipe') {
            $tool = $InputObject
        } elseif ($PSCmdlet.ParameterSetName -eq 'ById') {
            $tool = Get-ToolFaultRecipe -Id $Id | Select-Object -First 1
        } else {
            $tool = Get-ToolFaultRecipe -Command $Command | Select-Object -First 1
        }

        if ($null -eq $tool) {
            throw 'ToolFault: Recipe not found.'
        }

        $targetCmd = if ($PSCmdlet.ParameterSetName -eq 'ByCommand') { $Command } else { @($tool.commands)[0] }
        $cand = [pscustomobject]@{
            Tool           = $tool
            ResolverSource = if ($tool.CatalogLayer) { $tool.CatalogLayer } else { 'Shipped' }
            Trust          = 'Catalog'
            Publisher      = $null
            Reason         = $null
        }
        $fit = Select-ToolFaultFittingRecipes -CommandName $targetCmd -Candidates @($cand) -RequestedScope $Scope -Platform $plat -Config $cfg
        $chosen = if ($fit.Matches.Count -gt 0) {
            $fit.Matches[0]
        } elseif ($fit.ScopeFallbackAvailable -and $fit.AlternateMatches.Count -gt 0) {
            $fit.AlternateMatches[0]
        } else {
            return [pscustomobject]@{
                PSTypeName         = 'ToolFault.RecipeTestResult'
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

        if (-not $PSCmdlet.ShouldProcess("$($tool.id) ($($recipe.mechanism) $($recipe.package))", 'Install, verify, and uninstall ToolFault recipe')) {
            return
        }

        $beforeSnap = Get-ToolFaultRegistryPathSnapshot
        $cmdSpec = Get-ToolFaultInstallCommandSpec -Recipe $recipe -Scope $chosen.Scope -Arch $chosen.Arch -Platform $plat

        $installOk = $false
        if ($recipe.mechanism -eq 'preinstalled') {
            $installOk = $true
        } elseif ($recipe.mechanism -eq 'url') {
            try {
                $res = Invoke-ToolFaultUrlInstall -Recipe $recipe -ResolverSource $chosen.ResolverSource
                $installOk = ($res.ExitCode -eq 0)
                if (-not $installOk) { $errors.Add("URL install exited with $($res.ExitCode): $($res.StdErr)") }
            } catch {
                $errors.Add($_.Exception.Message)
            }
        } else {
            $res = Invoke-ToolFaultProcess -FilePath $cmdSpec.FilePath -Arguments $cmdSpec.Arguments -Elevate:($cmdSpec.NeedsElevatedCaller) -ElevationMethod $cmdSpec.ElevationMethod
            $installOk = ($res.ExitCode -eq 0)
            if (-not $installOk) { $errors.Add("Install exited with $($res.ExitCode): $($res.StdErr)") }
        }

        $afterSnap = Get-ToolFaultRegistryPathSnapshot
        $regDiff = Get-ToolFaultRegistryPathDiff -Before $beforeSnap -After $afterSnap

        $binPath = $null
        $verifyRes = $null
        $obs = $null

        if ($installOk) {
            $loc = Find-ToolFaultBinary -CommandName $targetCmd -Recipe $recipe -Scope $chosen.Scope -RegistryDiffDirs $regDiff
            if ($null -ne $loc) {
                $binPath = $loc.Path
                $null = Add-ToolFaultSessionPath -Directories $loc.Directories
                $verifyRes = Invoke-ToolFaultVerifyCommand -Tool $tool -BinaryPath $binPath -PlannedArch $chosen.Arch -Platform $plat
                if (-not $verifyRes.Passed) { $errors.Add($verifyRes.Error) }
            } else {
                $errors.Add("Could not locate installed binary '$targetCmd'.")
            }
        }

        $passed = ($installOk -and $null -ne $verifyRes -and $verifyRes.Passed)

        $obs = Add-ToolFaultObservation `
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
            $unSpec = Get-ToolFaultUninstallCommandSpec -Recipe $recipe -Scope $chosen.Scope -Platform $plat
            if ($unSpec.FilePath) {
                $unRes = Invoke-ToolFaultProcess -FilePath $unSpec.FilePath -Arguments $unSpec.Arguments -Elevate:($unSpec.NeedsElevatedCaller) -ElevationMethod $unSpec.ElevationMethod
                $uninstallOk = ($unRes.ExitCode -eq 0)
                if (-not $uninstallOk) { $errors.Add("Uninstall exited with $($unRes.ExitCode): $($unRes.StdErr)") }
            }
        }

        return [pscustomobject]@{
            PSTypeName         = 'ToolFault.RecipeTestResult'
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
