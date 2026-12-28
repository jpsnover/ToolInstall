# Audit logging (JSONL) and in-memory trace buffer.

function Add-TITrace {
    param([string]$Message)
    if ($null -eq $script:TraceLog) {
        $script:TraceLog = [System.Collections.Generic.List[psobject]]::new()
    }
    $script:TraceLog.Add([pscustomobject]@{
        Timestamp = [DateTime]::UtcNow.ToString('o')
        Message   = $Message
    })
    if ($script:TraceLog.Count -gt 500) {
        $script:TraceLog.RemoveRange(0, $script:TraceLog.Count - 500)
    }
}

function Get-TIAuditPath {
    return Join-Path (Get-TIDataDir) 'audit.jsonl'
}

function Write-TIAuditEntry {
    param(
        [Parameter(Mandatory)][string]$Command,
        [string[]]$AdditionalCommands = @(),
        [psobject]$Plan = $null,
        [string]$ConsentMode = 'None',
        [string]$Decision = 'None',
        [object[]]$CommandsRun = @(),
        [string]$Result = 'Ok',
        [string]$ErrorMessage = $null,
        [int]$DurationMs = 0
    )

    $script:LastFaultError = $ErrorMessage
    $script:LastFaultDecision = $Decision
    try {
        $dataDir = Get-TIDataDir
        if (-not (Test-Path -LiteralPath $dataDir)) {
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
        }

        $plat = Get-TIPlatformInfo
        $planSummary = $null
        if ($null -ne $Plan) {
            $planSummary = [ordered]@{
                requestedScope = $Plan.RequestedScope
                effectiveScope = $Plan.EffectiveScope
                steps          = @(
                    foreach ($s in @($Plan.Steps)) {
                        [ordered]@{
                            toolId    = $s.ToolId
                            mechanism = $s.Mechanism
                            package   = $s.Package
                            scope     = $s.Scope
                            arch      = $s.Arch
                            source    = $s.ResolverSource
                            trust     = $s.Trust
                        }
                    }
                )
            }
        }

        $entry = [ordered]@{
            timestamp          = [DateTime]::UtcNow.ToString('o')
            command            = $Command
            additionalCommands = @($AdditionalCommands)
            os                 = $plat.OS
            osVersion          = $plat.OSVersion
            arch               = $plat.NativeArch
            plan               = $planSummary
            consentMode        = $ConsentMode
            decision           = $Decision
            commandsRun        = @($CommandsRun)
            result             = $Result
            error              = $ErrorMessage
            durationMs         = $DurationMs
        }

        $line = $entry | ConvertTo-Json -Depth 10 -Compress
        $auditPath = Get-TIAuditPath
        [System.IO.File]::AppendAllText($auditPath, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    } catch {
        Write-TIFallback 'Failed writing audit entry' 'going on without a history entry' $_
    }
}

function Read-TIAuditEntries {
    $auditPath = Get-TIAuditPath
    if (-not (Test-Path -LiteralPath $auditPath)) {
        return @()
    }

    $entries = [System.Collections.Generic.List[psobject]]::new()
    try { $all = @(Get-Content -LiteralPath $auditPath -Encoding utf8 -ErrorAction Stop) }
    catch { throw (New-TIError -Goal 'Reading the history of ToolInstall' -Problem "'$auditPath' cannot be read. $(Get-TIErrorProblem $_)" -NextSteps "Check who may read it: Get-Acl '$auditPath' | Format-List", 'Close other programs that have the file open' -ErrorRecord $_ -ErrorId HistoryUnreadable -Category ReadError -TargetObject $auditPath) }
    foreach ($line in $all) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $obj = $line | ConvertFrom-Json -ErrorAction Stop
            $obj.PSObject.TypeNames.Insert(0, 'ToolInstall.AuditEntry')
            $entries.Add($obj)
        } catch {
            Write-TIFallback 'Skipping corrupt audit line' 'the other history entries' $_
        }
    }
    return $entries.ToArray()
}
