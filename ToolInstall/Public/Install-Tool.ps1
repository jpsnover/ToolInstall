function Install-Tool {
    <#
    .SYNOPSIS
        Installs catalog tools by id, with whatever they need, without asking for consent.
    .DESCRIPTION
        Running this command is the consent, so ToolInstall shows no prompts. Windows may still ask for
        elevation, and machine policy still applies. Only the named tool is installed for each id, never
        another provider of the same command. A tool whose install failed here before is tried again.
        Setup that needs answers is left for Invoke-TISetup.

        Each failure is a non-terminating error, and the remaining tools are still installed.
        To find an id, use Find-TIRecipe.
    .PARAMETER Id
        One or more catalog ids, separated by commas, such as ripgrep, jq. Case does not matter, and
        wildcards are not supported. A command name works in place of an id when exactly one tool provides
        it, so rg installs ripgrep. If several tools provide it, the error lists their ids.
    .PARAMETER Scope
        CurrentUser installs for you only. AllUsers installs for everyone on the PC, and usually needs an
        administrator. With -Scope, a tool that does not support that scope is an error. Without it, the
        scope set with Set-TIConfig is used, and a tool that does not support it is installed in the other
        scope, with a warning.
    .PARAMETER WhatIf
        Shows what would be installed, without installing it.
    .PARAMETER Confirm
        Asks before each install.
    .EXAMPLE
        Install-Tool -Id ripgrep, jq, gh

        Installs three tools, and anything they need.
    .EXAMPLE
        Install-Tool rg

        Installs ripgrep, the only catalog tool that provides the command rg.
    .EXAMPLE
        Install-Tool -Id node -Scope AllUsers -WhatIf

        Shows what installing Node.js for all users would do.
    .EXAMPLE
        Find-TIRecipe kubectx | Install-Tool

        Installs every tool that the search finds. Run the search alone first to see what that is.
    .EXAMPLE
        Get-Content .\tools.txt | Install-Tool

        Installs the tools listed in a file, one id per line.
    .INPUTS
        System.String. Ids, or objects with an Id property such as those from Find-TIRecipe and Get-TIRecipe.
    .OUTPUTS
        ToolInstall.InstallResult, one for each tool that is installed. Status is Installed or
        AlreadyInstalled. PendingSetup lists the setup steps that are left for you.
    .LINK
        Find-TIRecipe
    .LINK
        Invoke-TISetup
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [ValidateNotNullOrEmpty()][string[]]$Id,
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope
    )

    begin {
        $asked = 0
        $failedIds = [System.Collections.Generic.List[string]]::new()
    }
    process {
        Initialize-TICatalogIndex -OS (Get-TIPlatformInfo).OS
        foreach ($toolId in $Id) {
            $asked++
            $toolId = $toolId.Trim()
            $standIn = if ($script:ToolIdIndex.ContainsKey($toolId)) { $null } else { Get-TIStandIn -CommandName $toolId }
            if ($standIn) {
                $original = Test-TICommandInstalled -CommandName $toolId
                if ($original) {
                    [pscustomobject]@{
                        PSTypeName = 'ToolInstall.InstallResult'
                        Id = $toolId; Name = $toolId; Status = 'AlreadyInstalled'; Version = $null; Scope = $null; Path = $original; PendingSetup = @()
                    }
                    continue
                }
                Write-TIFallback "$toolId is not on this machine, and ToolInstall cannot install it" "$($standIn.name)" -Show
                $toolId = $standIn.id
            }
            if (-not $script:ToolIdIndex.ContainsKey($toolId)) {
                $hint = ''
                $providers = @(if ($script:CommandIndex.ContainsKey($toolId)) { $script:CommandIndex[$toolId] | ForEach-Object { $_.id } })
                if ($providers.Count -eq 1) {
                    Write-Verbose "'$toolId' is a command of '$($providers[0])'."
                    $toolId = $providers[0]
                } elseif ($providers.Count -gt 1) {
                    $hint = " Several tools provide the command '$toolId'; use one of these ids: $($providers -join ', ')."
                }
            }
            if (-not $script:ToolIdIndex.ContainsKey($toolId)) {
                if (-not $hint) {
                    $update = Find-TICatalogUpdate -Names $toolId
                    if ($update -and @($update.Found).Count -gt 0) { $hint = " A newer catalog has it. Run Update-TICatalog to get it." }
                    elseif ($update -and $update.Message) { $hint = " $($update.Message)" }
                }
                $failedIds.Add($toolId)
                $next = if ($hint -match 'Update-TICatalog') { 'Get the newer catalog: Update-TICatalog'; "Then run: Install-Tool '$toolId'" }
                        elseif ($providers.Count -gt 1) { "Install one of them, for example: Install-Tool '$($providers[0])'" }
                        else { "Search for the right id: Find-TIRecipe -Query '$toolId' -IncludeIndex"; "See the ids that exist: Get-TIRecipe | Select-Object id, name" }
                Write-Error -ErrorRecord (New-TIError -Goal "Installing '$toolId'" -Problem "There is no catalog tool with the id '$toolId'.$hint" -NextSteps $next -Category ObjectNotFound -TargetObject $toolId -ErrorId ToolIdNotFound)
                continue
            }

            $tool = $script:ToolIdIndex[$toolId]
            $installed = Test-TIToolInstalled -Tool $tool
            if ($installed.Installed) {
                if ($standIn -and $PSCmdlet.ShouldProcess((Get-TIProfilePath), "Add an alias for $($standIn.name)")) {
                    $null = Add-TIStandInAlias -Tool $standIn -Path $installed.Path
                }
                [pscustomobject]@{
                    PSTypeName = 'ToolInstall.InstallResult'
                    Id = $tool.id; Name = $tool.name; Status = 'AlreadyInstalled'; Version = $null; Scope = $null; Path = $installed.Path; PendingSetup = @()
                }
                continue
            }

            $faultArgs = @{ Name = @($tool.commands)[0]; ApprovedToolId = $tool.id }
            if ($PSBoundParameters.ContainsKey('Scope')) { $faultArgs['Scope'] = $Scope }
            $script:LastFaultError = $null
            $script:LastFailure = $null
            try {
                $res = Invoke-TI @faultArgs
            } catch {
                $failedIds.Add($tool.id)
                $why = if ($script:LastFaultError) { $script:LastFaultError } else { Get-TIErrorProblem $_ }
                $next = @(Get-TIErrorSteps $_ -Default "See what was run: Get-TIHistory -Command '$(@($tool.commands)[0])' -Last 1")
                if ($script:LastFailure -and $script:LastFailure.reportable) { $next += "Report it to the project: Submit-TIIssue $($script:LastFailure.id)" }
                Write-Error -ErrorRecord (New-TIError -Goal "Installing $($tool.name) ('$($tool.id)')" -Problem $why -NextSteps $next -ErrorRecord $_ -Category NotInstalled -TargetObject $tool.id -ErrorId ToolInstallFailed)
                continue
            }
            if ($res.PSObject.Properties['WhatIf'] -and $res.WhatIf) { continue }

            [pscustomobject]@{
                PSTypeName   = 'ToolInstall.InstallResult'
                Id           = $tool.id
                Name         = $tool.name
                Status       = 'Installed'
                Version      = $res.ToolVersion
                Scope        = $res.Scope
                Path         = $res.Path
                PendingSetup = @($res.StepResults | ForEach-Object { $_.Setup } | Where-Object { $_ -and $_.Result -in @('pending', 'failed') } | ForEach-Object { $_.Id })
            }
        }
    }
    end {
        if ($failedIds.Count -gt 0 -and $asked -gt 1) {
            Write-TIProblem -Goal "Installing $asked tools" -Problem "$($failedIds.Count) of $asked were not installed: $($failedIds -join ', ')." -NextSteps 'Follow the steps in the error for each of them', "Then install only those: Install-Tool $($failedIds -join ', ')"
        }
    }
}
