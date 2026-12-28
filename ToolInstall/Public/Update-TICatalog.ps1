function Update-TICatalog {
    <#
    .SYNOPSIS
        Gets a newer catalog from a web address or a file, without updating the module.
    .DESCRIPTION
        Checks the catalog and saves it in ToolInstall's data folder. It is used only while it is newer than
        the one that came with the module, so a later module update takes over by itself. An invalid file is
        rejected and nothing changes.

        The catalog decides what gets installed, so use only a source that you trust.
    .PARAMETER SourceUri
        An https address, or the path of a file on this PC. Plain http is refused.
    .PARAMETER ExpectedSha256
        The SHA-256 hash that the file must have, as 64 hexadecimal digits. Any other file is rejected.
    .PARAMETER RequireSignature
        Accepts the file only if Windows reports a valid Authenticode signature for it. JSON files cannot
        normally hold one, so this usually rejects the file. Use -ExpectedSha256 instead.
    .PARAMETER OS
        The operating system that the catalog is for. The default is this one, and the file must match.
    .PARAMETER WhatIf
        Shows which file would be updated, without downloading anything.
    .PARAMETER Confirm
        Asks before the update.
    .EXAMPLE
        Update-TICatalog https://raw.githubusercontent.com/jpsnover/ToolInstall/main/ToolInstall/Catalog/windows.json

        Gets the latest catalog from the ToolInstall project.
    .EXAMPLE
        Update-TICatalog -SourceUri .\windows.json -ExpectedSha256 (Get-FileHash \\server\share\windows.json).Hash

        Uses a local copy only if it is identical to the one on a server.
    .OUTPUTS
        An object with the properties Updated, OS, Version, Generated, ToolCount and Path.
    .LINK
        Get-TIRecipe
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)][string]$SourceUri,
        [string]$ExpectedSha256,
        [switch]$RequireSignature,
        [string]$OS
    )

    $targetOS = if (-not [string]::IsNullOrWhiteSpace($OS)) { $OS } else { (Get-TIPlatformInfo).OS }
    $dataDir = Get-TIDataDir
    $destPath = Join-Path $dataDir "catalog-$targetOS.json"

    if (-not $PSCmdlet.ShouldProcess($destPath, "Update ToolInstall catalog from '$SourceUri'")) {
        return
    }

    $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("toolinstall-cat-" + [Guid]::NewGuid().ToString('N') + '.json')
    try {
        if ($SourceUri -match '^https?://') {
            if ($SourceUri -notmatch '^https://') {
                throw 'Catalog updates over network must use HTTPS.'
            }
            Save-TIWebFile -Uri $SourceUri -OutFile $tmpFile
        } elseif (Test-Path -LiteralPath $SourceUri -PathType Leaf) {
            Copy-Item -LiteralPath $SourceUri -Destination $tmpFile -Force
        } else {
            throw "Catalog source '$SourceUri' not found."
        }

        if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
            $actual = (Get-FileHash -LiteralPath $tmpFile -Algorithm SHA256).Hash
            if (-not $actual.Equals($ExpectedSha256.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Catalog SHA-256 mismatch. Expected '$ExpectedSha256', got '$actual'."
            }
        }

        if ($RequireSignature) {
            if ($IsWindows) {
                $sig = Get-AuthenticodeSignature -FilePath $tmpFile -ErrorAction SilentlyContinue
                if ($null -eq $sig -or $sig.Status -ne 'Valid') {
                    throw "Catalog signature validation failed (Status: $($sig.Status))."
                }
            } else {
                throw 'Authenticode signature validation is only available on Windows; supply -ExpectedSha256 on Unix.'
            }
        }

        # Validate catalog schema
        $parsed = Get-Content -LiteralPath $tmpFile -Raw -Encoding utf8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($parsed.schema -ne 1 -or $null -eq $parsed.tools -or @($parsed.tools).Count -eq 0) {
            throw 'Invalid ToolInstall catalog schema: expected schema=1 and non-empty tools array.'
        }
        if ($parsed.os -and -not $parsed.os.Equals($targetOS, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Catalog OS mismatch: expected '$targetOS', got '$($parsed.os)'."
        }

        if (-not (Test-Path -LiteralPath $dataDir)) {
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
        }
        Move-Item -LiteralPath $tmpFile -Destination $destPath -Force
        Initialize-TICatalogIndex -OS $targetOS -Force

        return [pscustomobject]@{
            Updated   = $true
            OS        = $targetOS
            Version   = $parsed.version
            Generated = $parsed.generated
            ToolCount = @($parsed.tools).Count
            Path      = $destPath
        }
    } finally {
        if (Test-Path -LiteralPath $tmpFile) {
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
        }
    }
}
