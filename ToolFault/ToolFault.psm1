# ToolFault root module

# Windows PowerShell 5.1 has no $IsWindows and runs only on Windows; PowerShell 7 defines these as constants.
if ($PSVersionTable.PSVersion.Major -lt 6) {
    $script:IsWindows = $true
    $script:IsMacOS = $false
    $script:IsLinux = $false
} elseif ($PSVersionTable.PSVersion -lt [version]'7.4') {
    throw "ToolFault needs Windows PowerShell 5.1, or PowerShell 7.4 or later. This is $($PSVersionTable.PSVersion)."
}

$script:ModuleRoot = $PSScriptRoot
$script:LastFaultError = $null
$script:LastFailure = $null
$script:ShippedSetupVersion = $null
$script:IssueSearchOverride = $null
$script:GhSignedInOverride = $null
$script:OpenUrlOverride = $null
$script:HandlerEnabled = $false
$script:FeedbackProviderRegistered = $false
$script:PreviousCommandNotFoundAction = $null
$script:RegisteredHandler = $null
$script:CachedShimScriptBlock = $null
$script:CachedPlatformInfo = $null
$script:CachedEffectiveConfig = $null
$script:CachedNeverFaultSet = $null
$script:CatalogLoadedOS = $null
$script:ShippedCatalogData = $null
$script:LearnedCatalogData = $null
$script:ShippedTools = @()
$script:LearnedTools = @()
$script:ToolIdIndex = $null
$script:CommandIndex = $null
$script:LearnedPreferences = $null
$script:ExistingCmdCache = $null
$script:ExistingCmdCacheTime = $null
$script:TraceLog = [System.Collections.Generic.List[psobject]]::new()
$script:ConsoleAdapter = $null
$script:ProcessRunnerOverride = $null
$script:ElevatedStartOverride = $null
$script:SetupCommandOverride = $null
$script:SessionInitOverride = $null
$script:OSDisplayNameOverride = $null
$script:CachedOSDisplayName = $null
$script:ResumeCaptureOriginOverride = $null
$script:ElevationTypeOverride = $null
$script:HintHandlerEnabled = $false
$script:HintCommandSet = $null
$script:HintPaths = @{}
$script:HintShownAt = @{}
$script:CachedHintShim = $null
$script:PreviousPostCommandLookupAction = $null
$script:RegisteredHintHandler = $null
$script:HintOriginOverride = $null
$script:CachedElevationType = $null
$script:NativeArchConfirmed = $false
$script:InstallPassthroughOverride = $null
$script:InstalledCommandOverride = $null

# Load private implementation files in deterministic order
$privateOrder = @(
    'Compat.ps1',
    'Audit.ps1',
    'Platform.ps1',
    'Config.ps1',
    'Catalog.ps1',
    'Typo.ps1',
    'PathManager.ps1',
    'Resolvers.ps1',
    'Mechanisms.ps1',
    'Setup.ps1',
    'Report.ps1',
    'Planner.ps1',
    'Consent.ps1',
    'Handler.ps1'
)

foreach ($file in $privateOrder) {
    $path = Join-Path (Join-Path $PSScriptRoot 'Private') $file
    . $path
}

# Load public cmdlets
$publicFiles = Get-ChildItem -Path (Join-Path $PSScriptRoot 'Public') -Filter '*.ps1' | Sort-Object Name
foreach ($file in $publicFiles) {
    . $file.FullName
}

# Initialize in-memory state (does NOT hook CommandNotFoundAction until Enable-ToolFault is called)
Initialize-ToolFaultHandlerState
Initialize-ToolFaultResolvers
$null = Get-ToolFaultEffectiveConfig -Refresh
Initialize-ToolFaultCatalogIndex
Initialize-ToolFaultLearnedSessionPaths

# Ensure clean restoration of CommandNotFoundAction and FeedbackProvider when module is removed
$ExecutionContext.SessionState.Module.OnRemove = {
    try {
        Disable-ToolFault -Confirm:$false
    } catch { }
}
