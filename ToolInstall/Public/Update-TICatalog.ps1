function Update-TICatalog {
    <#
    .SYNOPSIS
        Gets the newest catalog of tools from the ToolInstall project, without updating the module.
    .DESCRIPTION
        Downloads the catalog, checks it and starts using it at once. If yours is already the newest, nothing
        changes. You do not need a new window.

        The catalog has a format number, and a module reads only the format it was made for. If the project
        has moved to a newer format, this command changes nothing and tells you to update the module. A file
        that is damaged or for another operating system is refused as well.

        The new catalog is saved in ToolInstall's data folder. It is used only while it is newer than the
        one that came with the module, so a later module update takes over by itself.
    .PARAMETER SourceUri
        Where to get the catalog, if not from the ToolInstall project: an https address, or the path of a
        file on this PC. Plain http is refused. The catalog decides what gets installed, so use only a
        source that you trust.
    .PARAMETER ExpectedSha256
        The SHA-256 hash that the file must have, as 64 hexadecimal digits. Any other file is refused.
    .PARAMETER RequireSignature
        Accepts the file only if Windows reports a valid Authenticode signature for it. JSON files cannot
        normally hold one, so this usually refuses the file. Use -ExpectedSha256 instead.
    .PARAMETER OS
        The operating system that the catalog is for. The default is this one, and the file must match.
    .PARAMETER WhatIf
        Shows which file would be updated, without downloading anything.
    .PARAMETER Confirm
        Asks before the update.
    .EXAMPLE
        Update-TICatalog

        Gets the newest catalog from the ToolInstall project, if it is newer than yours.
    .EXAMPLE
        (Update-TICatalog).Updated

        Says whether there was a newer catalog.
    .EXAMPLE
        Update-TICatalog -SourceUri .\windows.json -ExpectedSha256 (Get-FileHash \\server\share\windows.json).Hash

        Uses a local copy only if it is identical to the one on a server.
    .OUTPUTS
        An object with the properties Updated, OS, Version, PreviousVersion, Generated, ToolCount and Path.
        Updated is False if you already had the newest catalog.
    .LINK
        Get-TIRecipe
    .LINK
        Set-TIConfig
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Position = 0)][string]$SourceUri,
        [string]$ExpectedSha256,
        [switch]$RequireSignature,
        [string]$OS
    )
    # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
    trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }

    if ((Get-TIEffectiveConfig -Refresh).CatalogUpdatesForbidden) { throw (New-TIError -Goal 'Updating the catalog' -Problem "Machine policy ($(Get-TIPolicyPath)) does not allow catalog updates (ForbidCatalogUpdates)." -NextSteps 'See the policy: Get-TIConfig -IncludePolicy', 'Update the module instead, which brings its own catalog: Update-Module ToolInstall' -ErrorId PolicyForbids -Category PermissionDenied) }

    $targetOS = if (-not [string]::IsNullOrWhiteSpace($OS)) { $OS.ToLowerInvariant() } else { (Get-TIPlatformInfo).OS }
    $fromProject = [string]::IsNullOrWhiteSpace($SourceUri)
    if ($fromProject) { $SourceUri = Get-TICatalogUri -OS $targetOS }
    $goal = "Updating the $targetOS catalog from '$SourceUri'"
    $dataDir = Get-TIDataDir
    $destPath = Join-Path $dataDir "catalog-$targetOS.json"

    if (-not $PSCmdlet.ShouldProcess($destPath, "Update ToolInstall catalog from '$SourceUri'")) {
        return
    }

    $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("toolinstall-cat-" + [Guid]::NewGuid().ToString('N') + '.json')
    try {
        $parsed = if ($SourceUri -match '^https?://') {
            if ($SourceUri -notmatch '^https://') {
                throw (New-TIError -Goal $goal -Problem 'The address does not start with https://, so others could change the file on its way.' -NextSteps "Use the https address: Update-TICatalog -SourceUri '$($SourceUri -replace '^http:', 'https:')'", 'Or use the catalog of the project: Update-TICatalog' -ErrorId NotHttps -Category SecurityError -TargetObject $SourceUri)
            }
            try { Get-TICatalogFile -Uri $SourceUri -OutFile $tmpFile }
            catch { throw (New-TIError -Goal $goal -Problem "The catalog could not be downloaded, or is not JSON. $(Get-TIErrorProblem $_)" -NextSteps "Check that this PC can reach it: Test-NetConnection $(([Uri]$SourceUri).Host) -Port 443", "Open the address in a browser and see what it returns: $SourceUri", 'Until then, the catalog that is here stays in use' -ErrorRecord $_ -ErrorId DownloadFailed -Category ConnectionError -TargetObject $SourceUri) }
        } elseif (Test-Path -LiteralPath $SourceUri -PathType Leaf) {
            Copy-Item -LiteralPath $SourceUri -Destination $tmpFile -Force
            try { Get-Content -LiteralPath $tmpFile -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
            catch { throw (New-TIError -Goal $goal -Problem "'$SourceUri' is not JSON. $(Get-TIErrorProblem $_)" -NextSteps "Look at the file: Get-Content '$SourceUri' -TotalCount 5", 'Or use the catalog of the project: Update-TICatalog' -ErrorRecord $_ -ErrorId NotJson -Category InvalidData -TargetObject $SourceUri) }
        } else {
            throw (New-TIError -Goal $goal -Problem "There is no file '$SourceUri'. This folder is '$((Get-Location).Path)'." -NextSteps 'Check the path, or give the full path', 'Or use the catalog of the project: Update-TICatalog' -ErrorId SourceNotFound -Category ObjectNotFound -TargetObject $SourceUri)
        }

        if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
            $actual = (Get-FileHash -LiteralPath $tmpFile -Algorithm SHA256).Hash
            if (-not $actual.Equals($ExpectedSha256.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
                throw (New-TIError -Goal $goal -Problem "The file is not the expected one. Expected SHA-256 $ExpectedSha256, got $actual." -NextSteps 'Check that -ExpectedSha256 belongs to this version of the file', 'Ask whoever gave you the hash whether the file has changed' -ErrorId HashMismatch -Category SecurityError -TargetObject $SourceUri)
            }
        }

        if ($RequireSignature) {
            if ($IsWindows) {
                $sig = Get-AuthenticodeSignature -FilePath $tmpFile -ErrorAction SilentlyContinue
                if ($null -eq $sig -or $sig.Status -ne 'Valid') {
                    throw (New-TIError -Goal $goal -Problem "The file has no valid signature. Windows says: $(if ($sig) { $sig.Status } else { 'no answer' })." -NextSteps 'JSON files cannot normally be signed. Leave out -RequireSignature and check the hash: Update-TICatalog -SourceUri <file> -ExpectedSha256 <hash>' -ErrorId SignatureInvalid -Category SecurityError -TargetObject $SourceUri)
                }
            } else {
                throw (New-TIError -Goal $goal -Problem "-RequireSignature works only on Windows, and this is $((Get-TIPlatformInfo).OS)." -NextSteps 'Check the hash instead: Update-TICatalog -SourceUri <file> -ExpectedSha256 <hash>' -ErrorId SignatureUnsupported -Category NotImplemented)
            }
        }

        $problem = Get-TICatalogProblem -Data $parsed -OS $targetOS
        if ($problem) { throw (New-TIError -Goal $goal -Problem "The catalog was not updated. $($problem.Message)" -NextSteps $problem.NextSteps -ErrorId $(if ($problem.NewerFormat) { 'NewerFormat' } else { 'InvalidCatalog' }) -Category InvalidData -TargetObject $SourceUri) }

        if (-not (Test-Path -LiteralPath $dataDir)) {
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
        }
        Initialize-TICatalogIndex -OS $targetOS
        $before = $script:ShippedCatalogData
        $newer = $null -eq $before -or (Test-TINewerCatalog -A $parsed -B $before)
        if ($newer -or -not $fromProject) {
            $null = Install-TICatalogFile -Path $tmpFile -OS $targetOS
        } else {
            Write-Verbose "The catalog is already the newest ($($before.version))."
        }
        if ($fromProject) { Set-TICatalogCheckTime -OS $targetOS -Hours 24 }

        $now = $script:ShippedCatalogData   # what is in use, which is not the new file when that one is older
        return [pscustomobject]@{
            Updated         = ([string]$now.version -ne [string]$before.version -or [string]$now.generated -ne [string]$before.generated)
            OS              = $targetOS
            Version         = $now.version
            PreviousVersion = $before.version
            Generated       = $now.generated
            ToolCount       = @($now.tools).Count
            Path            = Get-TIShippedCatalogPath -OS $targetOS
        }
    } finally {
        Remove-TITempItem $tmpFile
    }
}
