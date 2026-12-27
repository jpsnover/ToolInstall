function Install-Tool {
    <#
    .SYNOPSIS
        Installs catalog tools by id, with whatever they need, without asking for consent.
    .DESCRIPTION
        Running this command is the consent, so ToolInstall shows no prompts. Windows may still ask for
        elevation, and machine policy still applies. Only the named tool is installed for each id, never
        another provider of the same command. A command name works in place of an id when exactly one tool
        provides it. A tool whose install failed here before is tried again. Setup that needs answers is left for Invoke-TISetup.

        Without -Scope, the configured scope is used; a tool that does not support it is installed in the
        other scope, with a warning. With -Scope, a tool that does not support it is an error.
        Each failure is a non-terminating error, and the remaining tools are still installed.
    .EXAMPLE
        Install-Tool -Id ripgrep, jq, gh
    .EXAMPLE
        Install-Tool -Id nodejs -Scope AllUsers -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromPipeline, ValueFromPipelineByPropertyName)]
        [ValidateNotNullOrEmpty()][string[]]$Id,
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope
    )

    process {
        Initialize-TICatalogIndex -OS (Get-TIPlatformInfo).OS
        foreach ($toolId in $Id) {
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
                Write-Warning "ToolInstall: $toolId is not on this machine, and ToolInstall cannot install it. Using $($standIn.name) in its place."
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
                Write-Error -Message "ToolInstall: no catalog tool has the id '$toolId'.$hint" -Category ObjectNotFound -TargetObject $toolId -ErrorId 'ToolIdNotFound'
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
                $why = if ($script:LastFaultError) { $script:LastFaultError } else { $_.Exception.Message }
                if ($script:LastFailure -and $script:LastFailure.reportable) { $why += "`nTo report this, run: Submit-TIIssue $($script:LastFailure.id)" }
                Write-Error -Message "ToolInstall: '$($tool.id)' was not installed.`n$why" -Category NotInstalled -TargetObject $tool.id -ErrorId 'ToolInstallFailed'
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
}
