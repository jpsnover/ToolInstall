# Audit logging (JSONL) and in-memory trace buffer.

function Add-ToolFaultTrace {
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

function Get-ToolFaultAuditPath {
    return Join-Path (Get-ToolFaultDataDir) 'audit.jsonl'
}

function Write-ToolFaultAuditEntry {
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
    try {
        $dataDir = Get-ToolFaultDataDir
        if (-not (Test-Path -LiteralPath $dataDir)) {
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
        }

        $plat = Get-ToolFaultPlatformInfo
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
        $auditPath = Get-ToolFaultAuditPath
        [System.IO.File]::AppendAllText($auditPath, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
    } catch {
        Add-ToolFaultTrace "Failed writing audit entry: $($_.Exception.Message)"
    }
}

function Read-ToolFaultAuditEntries {
    $auditPath = Get-ToolFaultAuditPath
    if (-not (Test-Path -LiteralPath $auditPath)) {
        return @()
    }

    $entries = [System.Collections.Generic.List[psobject]]::new()
    foreach ($line in (Get-Content -LiteralPath $auditPath -Encoding utf8 -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $obj = $line | ConvertFrom-Json -ErrorAction Stop
            $obj.PSObject.TypeNames.Insert(0, 'ToolFault.AuditEntry')
            $entries.Add($obj)
        } catch {
            Add-ToolFaultTrace "Skipping corrupt audit line: $($_.Exception.Message)"
        }
    }
    return $entries.ToArray()
}
