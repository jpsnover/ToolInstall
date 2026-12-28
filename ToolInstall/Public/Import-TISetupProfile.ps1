function Import-TISetupProfile {
    <#
    .SYNOPSIS
        Reads setup answers from a file that Export-TISetupProfile wrote.
    .DESCRIPTION
        Adds the answers in the file to yours. If both have the same answer, the one in the file is kept.
        A file that is not a ToolInstall setup profile is refused.
    .PARAMETER Path
        The file to read.
    .PARAMETER Replace
        Removes all your saved answers first, so that only the ones in the file are left.
    .PARAMETER WhatIf
        Shows what would be imported, without saving it.
    .PARAMETER Confirm
        Asks before importing.
    .EXAMPLE
        Import-TISetupProfile .\setup-profile.json

        Adds the answers in the file to yours.
    .EXAMPLE
        Import-TISetupProfile -Path $env:OneDrive\setup-profile.json -Replace

        Uses only the answers in the file.
    .OUTPUTS
        None.
    .LINK
        Export-TISetupProfile
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory, Position = 0)][string]$Path, [switch]$Replace)
    # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
    trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }
    try { $doc = ConvertFrom-TIJsonHashtable -Json (Get-Content -LiteralPath $Path -Raw -Encoding utf8 -ErrorAction Stop) }
    catch { throw (New-TIError -Goal "Importing setup answers from '$Path'" -Problem "The file could not be read as JSON. $(Get-TIErrorProblem $_)" -NextSteps "Check that it exists: Test-Path '$Path'", 'Make a new file on the other PC: Export-TISetupProfile' -ErrorRecord $_ -ErrorId ProfileUnreadable -Category ReadError -TargetObject $Path) }
    if ($doc.kind -ne 'ToolInstallSetupProfile' -or $doc.answers -isnot [System.Collections.IDictionary]) {
        throw (New-TIError -Goal "Importing setup answers from '$Path'" -Problem "The file is JSON, but not a setup profile: its kind is '$($doc.kind)', not 'ToolInstallSetupProfile', or it has no answers." -NextSteps 'Make the file on the other PC with Export-TISetupProfile', "Check that you named the right file: Get-Content '$Path'" -ErrorId NotAProfile -Category InvalidData -TargetObject $Path)
    }
    if ($PSCmdlet.ShouldProcess((Get-TISetupProfilePath), "Import setup profile from '$Path'")) {
        Set-TISetupProfile -Value ([hashtable]$doc.answers) -Replace:$Replace -Confirm:$false
    }
}
