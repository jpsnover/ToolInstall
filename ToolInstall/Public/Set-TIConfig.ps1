function Set-TIConfig {
    <#
    .SYNOPSIS
        Changes ToolInstall's settings for your account.
    .DESCRIPTION
        Saves the settings you give and leaves the others as they are. They apply at once and in new
        sessions. Machine policy can limit some of them. The command returns the settings in effect.
    .PARAMETER Scope
        Who tools are installed for by default: CurrentUser, the initial setting, or AllUsers.
    .PARAMETER AutoConsent
        Off, the initial setting, always asks. CurrentUser or AllUsers replaces the question with a
        countdown for installs in that scope: Enter installs at once, any other key opens the full prompt,
        and otherwise the install starts when the time is up. It also becomes the scope used when you do
        not choose one. Some plans always ask, such as those that need an administrator's password.
    .PARAMETER AutoConsentDelaySeconds
        How long the countdown lasts, in seconds. It must be more than 0. The initial setting is 10.
    .PARAMETER AutoConsentTrust
        Which tools the countdown may be used for. Catalog, the initial setting, allows only tools from the
        catalog. Index also allows packages found by a search. Any also allows those proposed by a language
        model or by your own resolver.
    .PARAMETER FaultOrigin
        Where a missing command must be for ToolInstall to react.

        - Script, the initial setting: typed at the prompt, or in a script or function that you run there.
          Not in modules, the prompt function, tab completion, event actions or a profile that is loading,
          because those often only try whether a command exists. Also not when PowerShell was started just
          to run a script, as with pwsh -File or a scheduled task.
        - Runspace: only typed at the prompt.
        - Any: everywhere.
    .PARAMETER Mechanisms
        The install methods that may be used. This replaces the whole list. On Windows the initial list is
        winget, scoop, npm, uv, dotnet-tool, cargo.
    .PARAMETER Resolvers
        Where to look for a missing command, in order. This replaces the whole list. The initial list is
        Shipped, Learned, Index, Llm. Leave out Index and Llm to use only the catalogs on this PC. Index and
        Llm are used only if nothing before them knew the command. Resolvers that you add with
        Register-TIResolver go in this list by name.
    .PARAMETER LlmArguments
        Saved for future use; it has no effect today. ToolInstall never sends the arguments of a command to a
        language model, whatever this is set to.
    .PARAMETER Unattended
        $true allows installs with nobody at the keyboard, for the commands in -UnattendedAllowList only.
        The initial setting is $false. Install-Tool does not need this.
    .PARAMETER UnattendedAllowList
        The commands that may be installed with nobody at the keyboard. This replaces the whole list. Use
        exact command names, such as rg, not ids.
    .PARAMETER MaxDepth
        How many levels of dependencies a plan may have. It must be at least 1. The initial setting is 5.
    .PARAMETER NeverFault
        The commands that ToolInstall never offers to install. This replaces the whole list. To change part
        of it, use -AddNeverFault and -RemoveNeverFault. Install-Tool ignores this list.
    .PARAMETER AddNeverFault
        Adds commands to the NeverFault list. Answering V at the prompt does the same.
    .PARAMETER RemoveNeverFault
        Removes commands from the NeverFault list.
    .PARAMETER LlmConfig
        The language model to ask about commands that nothing else knows. This is a hashtable with these keys:

        - Provider: OpenAI, Anthropic or Ollama. Required.
        - Model: the model name. Optional.
        - Endpoint: the web address of the service. Optional.
        - ApiKeyEnvVar: the name of the environment variable that holds your key, not the key itself.
          Optional; the default is OPENAI_API_KEY or ANTHROPIC_API_KEY. Ollama needs none.

        Use @{} to turn it off. The command name, operating system, architecture and allowed install
        methods are sent to the service.
    .PARAMETER Setup
        Prompt, the initial setting, offers the setup that some tools need after they are installed. Skip
        leaves all of it to you, and Invoke-TISetup does nothing either.
    .PARAMETER SetupHints
        $true, the initial setting, offers the missing setup when a tool fails for lack of it, such as a
        sign-in. $false does not. It takes effect the next time Enable-TI runs in a new session.
    .PARAMETER IssueReports
        Prompt, the initial setting, asks whether to report a failure that looks like a problem in
        ToolInstall. Off does not ask. Reports are still saved, and Submit-TIIssue still works.
    .PARAMETER CatalogUpdates
        Prompt, the initial setting, looks for a newer catalog when you type a command that the catalog
        lacks, at most once a day, and asks before using it. Off never looks. Update-TICatalog still works.
    .PARAMETER UpdateNotices
        Weekly, the initial setting, checks once a week, in the background, whether the tools that ToolInstall
        installed have updates. If so, one line says it when you next open PowerShell. Off never checks.
        Nothing is updated without you. Get-TIUpdate and Update-Tool work either way.
    .PARAMETER Reset
        Goes back to the initial settings first, and then applies any others that you give.
    .PARAMETER WhatIf
        Shows which file would be saved, without saving it.
    .PARAMETER Confirm
        Asks before saving.
    .EXAMPLE
        Set-TIConfig -Scope AllUsers

        Installs tools for everyone on the PC by default.
    .EXAMPLE
        Set-TIConfig -AutoConsent CurrentUser -AutoConsentDelaySeconds 5

        Replaces the question with a five-second countdown, for installs for the current user.
    .EXAMPLE
        Set-TIConfig -AddNeverFault python, make

        Never offers to install python or make.
    .EXAMPLE
        Set-TIConfig -Resolvers Shipped, Learned

        Never searches package indexes or asks a language model about an unknown command. Add
        -CatalogUpdates Off to stop looking for a newer catalog too.
    .EXAMPLE
        Set-TIConfig -Unattended $true -UnattendedAllowList jq, rg

        Lets jq and rg be installed when nobody is at the keyboard.
    .EXAMPLE
        Set-TIConfig -LlmConfig @{ Provider = 'Ollama'; Model = 'llama3.2' }

        Asks a model that runs on this PC about unknown commands.
    .EXAMPLE
        Set-TIConfig -Reset

        Goes back to the initial settings.
    .OUTPUTS
        ToolInstall.Config, the settings in effect.
    .LINK
        Get-TIConfig
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope,
        [ValidateSet('Off', 'CurrentUser', 'AllUsers')][string]$AutoConsent,
        [int]$AutoConsentDelaySeconds,
        [ValidateSet('Catalog', 'Index', 'Any')][string]$AutoConsentTrust,
        [ValidateSet('Script', 'Runspace', 'Any')][string]$FaultOrigin,
        [string[]]$Mechanisms,
        [string[]]$Resolvers,
        [bool]$LlmArguments,
        [bool]$Unattended,
        [string[]]$UnattendedAllowList,
        [int]$MaxDepth,
        [string[]]$NeverFault,
        [string[]]$AddNeverFault,
        [string[]]$RemoveNeverFault,
        [hashtable]$LlmConfig,
        [ValidateSet('Prompt', 'Skip')][string]$Setup,
        [bool]$SetupHints,
        [ValidateSet('Prompt', 'Off')][string]$IssueReports,
        [ValidateSet('Prompt', 'Off')][string]$CatalogUpdates,
        [ValidateSet('Weekly', 'Off')][string]$UpdateNotices,
        [switch]$Reset
    )
    # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
    trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }

    if ($PSBoundParameters.ContainsKey('AutoConsentDelaySeconds') -and $AutoConsentDelaySeconds -le 0) {
        throw (New-TIError -Goal 'Changing the settings of ToolInstall' -Problem "-AutoConsentDelaySeconds is $AutoConsentDelaySeconds. It must be 1 or more, so that there is time to stop an install." -NextSteps 'Give a number of seconds, for example: Set-TIConfig -AutoConsentDelaySeconds 10', 'To install without waiting, use Install-Tool' -ErrorId OutOfRange -Category InvalidArgument -TargetObject $AutoConsentDelaySeconds -ExceptionType ([System.ArgumentOutOfRangeException]))
    }
    if ($PSBoundParameters.ContainsKey('MaxDepth') -and $MaxDepth -lt 1) {
        throw (New-TIError -Goal 'Changing the settings of ToolInstall' -Problem "-MaxDepth is $MaxDepth. It must be 1 or more." -NextSteps 'Give a number, for example the initial value: Set-TIConfig -MaxDepth 5' -ErrorId OutOfRange -Category InvalidArgument -TargetObject $MaxDepth -ExceptionType ([System.ArgumentOutOfRangeException]))
    }

    $cfg = if ($Reset) { Get-TIDefaultConfig } else { Get-TIUserConfigRaw }

    if ($PSBoundParameters.ContainsKey('Scope'))                   { $cfg['Scope']                   = $Scope }
    if ($PSBoundParameters.ContainsKey('AutoConsent'))             { $cfg['AutoConsent']             = $AutoConsent }
    if ($PSBoundParameters.ContainsKey('AutoConsentDelaySeconds')) { $cfg['AutoConsentDelaySeconds'] = $AutoConsentDelaySeconds }
    if ($PSBoundParameters.ContainsKey('AutoConsentTrust'))        { $cfg['AutoConsentTrust']        = $AutoConsentTrust }
    if ($PSBoundParameters.ContainsKey('FaultOrigin'))             { $cfg['FaultOrigin']             = $FaultOrigin }
    if ($PSBoundParameters.ContainsKey('Mechanisms'))              { $cfg['Mechanisms']              = @($Mechanisms) }
    if ($PSBoundParameters.ContainsKey('Resolvers'))               { $cfg['Resolvers']               = @($Resolvers) }
    if ($PSBoundParameters.ContainsKey('LlmArguments'))            { $cfg['LlmArguments']            = $LlmArguments }
    if ($PSBoundParameters.ContainsKey('Unattended'))              { $cfg['Unattended']              = $Unattended }
    if ($PSBoundParameters.ContainsKey('UnattendedAllowList'))     { $cfg['UnattendedAllowList']     = @($UnattendedAllowList) }
    if ($PSBoundParameters.ContainsKey('MaxDepth'))                { $cfg['MaxDepth']                = $MaxDepth }
    if ($PSBoundParameters.ContainsKey('NeverFault'))              { $cfg['NeverFault']              = @($NeverFault) }
    if ($PSBoundParameters.ContainsKey('Setup'))                   { $cfg['Setup']                   = $Setup }
    if ($PSBoundParameters.ContainsKey('SetupHints'))              { $cfg['SetupHints']              = $SetupHints }
    if ($PSBoundParameters.ContainsKey('IssueReports'))            { $cfg['IssueReports']            = $IssueReports }
    if ($PSBoundParameters.ContainsKey('CatalogUpdates'))          { $cfg['CatalogUpdates']          = $CatalogUpdates }
    if ($PSBoundParameters.ContainsKey('UpdateNotices'))           { $cfg['UpdateNotices']           = $UpdateNotices }
    if ($PSBoundParameters.ContainsKey('LlmConfig'))               { $cfg['LlmConfig']               = $LlmConfig }

    if ($PSBoundParameters.ContainsKey('AddNeverFault')) {
        $list = [System.Collections.Generic.List[string]]::new()
        foreach ($n in @($cfg['NeverFault'])) { if (-not $list.Contains($n)) { $list.Add($n) } }
        foreach ($a in @($AddNeverFault)) {
            $norm = Normalize-TICommandName -Name $a
            if (-not [string]::IsNullOrWhiteSpace($norm) -and -not ($list | Where-Object { $_.Equals($norm, [System.StringComparison]::OrdinalIgnoreCase) })) {
                $list.Add($norm)
            }
        }
        $cfg['NeverFault'] = $list.ToArray()
    }

    if ($PSBoundParameters.ContainsKey('RemoveNeverFault')) {
        $rem = @($RemoveNeverFault | ForEach-Object { Normalize-TICommandName -Name $_ })
        $cfg['NeverFault'] = @($cfg['NeverFault'] | Where-Object { $_ -notin $rem })
    }

    # Check if enterprise policy restricts AutoConsent and warn the user
    $policy = Get-TIEnterprisePolicy
    if ($null -ne $policy -and $PSBoundParameters.ContainsKey('AutoConsent')) {
        if ($policy.ContainsKey('ForbidAutoConsent') -and [bool]$policy['ForbidAutoConsent'] -and $AutoConsent -ne 'Off') {
            Write-TIFallback "Machine policy ($(Get-TIPolicyPath)) forbids AutoConsent, so '$AutoConsent' has no effect" 'AutoConsent Off' -Show
        } elseif ($policy.ContainsKey('MaxAutoConsentScope') -and $policy['MaxAutoConsentScope'] -eq 'CurrentUser' -and $AutoConsent -eq 'AllUsers') {
            Write-TIFallback "Machine policy ($(Get-TIPolicyPath)) limits AutoConsent, so '$AutoConsent' has no effect" 'AutoConsent CurrentUser' -Show
        }
    }

    if ($PSCmdlet.ShouldProcess((Get-TIConfigPath), 'Save ToolInstall user configuration')) {
        Save-TIUserConfig -UserConfig $cfg
    }

    return (Get-TIConfig)
}
