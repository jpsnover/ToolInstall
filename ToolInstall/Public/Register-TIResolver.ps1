function Register-TIResolver {
    <#
    .SYNOPSIS
        Adds a way to find the tool for a missing command: your own script, or a language model.
    .DESCRIPTION
        A resolver is asked which tool provides a missing command. Use one to add your team's own tools, or
        to ask a language model about commands that the catalog does not know.

        A resolver lasts for this session, so put the command in your profile to keep it. A new name is also
        added to the end of the Resolvers setting, which is saved; see Set-TIConfig.
    .PARAMETER Name
        A name for the resolver. For a language model it must be Llm. Shipped, Learned and Index are built
        in; using one of those names replaces that resolver for this session.
    .PARAMETER ScriptBlock
        A script that receives one object and returns the tools it knows, or nothing. The object has the
        properties Command, OS, OSVersion, Arch and Config. Each result must be an object with these properties:

        - Tool: a catalog entry, with the same shape as those from Get-TIRecipe.
        - ResolverSource: the name to show in the prompt.
        - Trust: Catalog, Index, Llm or Custom. The AutoConsentTrust setting uses it.

        An error in the script is ignored, and the next resolver is asked.
    .PARAMETER Provider
        The language model service to use: OpenAI, Anthropic or Ollama.
    .PARAMETER Endpoint
        The web address of the service. The default is the provider's own address, or this PC for Ollama.
    .PARAMETER Model
        The name of the model. Each provider has a default.
    .PARAMETER ApiKey
        Your key for the service. It is kept in memory only, but the text you type can stay in your command
        history, so -ApiKeyEnvVar is safer.
    .PARAMETER ApiKeyEnvVar
        The name of the environment variable that holds your key. The default is OPENAI_API_KEY or
        ANTHROPIC_API_KEY. Ollama needs none.
    .PARAMETER Trust
        A label that is stored with the resolver: Catalog, Index, Llm or Custom, which is the default. What
        counts for consent is the Trust of each result. For a language model it is always Llm.
    .PARAMETER Force
        Replaces a resolver that is already registered with this name.
    .PARAMETER WhatIf
        Shows what would be registered, without doing it.
    .PARAMETER Confirm
        Asks before registering.
    .EXAMPLE
        Register-TIResolver -Name Llm -Provider Anthropic

        Asks Anthropic's default model about unknown commands, with the key in ANTHROPIC_API_KEY.
    .EXAMPLE
        Register-TIResolver -Name Llm -Provider Ollama -Model llama3.2 -Force

        Uses a model on this PC instead, and replaces the one registered before.
    .EXAMPLE
        $team = Get-Content .\team-tools.json -Raw | ConvertFrom-Json
        Register-TIResolver -Name Team -ScriptBlock {
            param($Request)
            $team | Where-Object { $_.commands -contains $Request.Command } | ForEach-Object {
                [pscustomobject]@{ Tool = $_; ResolverSource = 'Team'; Trust = 'Custom' }
            }
        }

        Adds your team's tools from a JSON file that holds a list of catalog entries.
    .OUTPUTS
        The registered resolver, with the properties Name, Trust, Provider and ScriptBlock.
    .LINK
        Set-TIConfig
    #>
    [CmdletBinding(DefaultParameterSetName = 'ScriptBlock', SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Name,

        [Parameter(Mandatory, ParameterSetName = 'ScriptBlock')]
        [scriptblock]$ScriptBlock,

        [Parameter(Mandatory, ParameterSetName = 'LlmAdapter')]
        [ValidateSet('OpenAI', 'Anthropic', 'Ollama')][string]$Provider,

        [Parameter(ParameterSetName = 'LlmAdapter')][string]$Endpoint,
        [Parameter(ParameterSetName = 'LlmAdapter')][string]$Model,
        [Parameter(ParameterSetName = 'LlmAdapter')][string]$ApiKey,
        [Parameter(ParameterSetName = 'LlmAdapter')][string]$ApiKeyEnvVar,

        [ValidateSet('Catalog', 'Index', 'Llm', 'Custom')][string]$Trust = 'Custom',
        [switch]$Force
    )
    # Shows where the user called this, and keeps the layout. Being stopped early, as by Select-Object -First, is no error.
    trap { if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { return }; $PSCmdlet.ThrowTerminatingError($_) }

    Initialize-TIResolvers

    if ($script:CustomResolvers.Contains($Name) -and -not $Force) {
        throw (New-TIError -Goal "Registering the resolver '$Name'" -Problem "A resolver with the name '$Name' is already registered." -NextSteps 'To replace it, add -Force', 'To keep both, use another -Name' -ErrorId ResolverExists -Category ResourceExists -TargetObject $Name)
    }

    $targetSb = if ($PSCmdlet.ParameterSetName -eq 'LlmAdapter') {
        $Trust = 'Llm'
        New-TILlmAdapterScriptBlock -Provider $Provider -Endpoint $Endpoint -Model $Model -ApiKey $ApiKey -ApiKeyEnvVar $ApiKeyEnvVar
    } else {
        $ScriptBlock
    }

    if ($PSCmdlet.ShouldProcess("Resolver '$Name'", 'Register ToolInstall resolver')) {
        $script:CustomResolvers[$Name] = [pscustomobject]@{
            Name        = $Name
            Trust       = $Trust
            Provider    = if ($PSCmdlet.ParameterSetName -eq 'LlmAdapter') { $Provider } else { 'Custom' }
            ScriptBlock = $targetSb
        }

        # Add custom non-built-in resolver name to active resolver list if not already present
        if ($Name -notin @('Shipped', 'Learned', 'Index', 'Llm')) {
            $cfg = Get-TIEffectiveConfig
            if ($Name -notin @($cfg.Resolvers)) {
                $newResolvers = @($cfg.Resolvers) + @($Name)
                $null = Set-TIConfig -Resolvers $newResolvers -Confirm:$false
            }
        }
    }

    return $script:CustomResolvers[$Name]
}
