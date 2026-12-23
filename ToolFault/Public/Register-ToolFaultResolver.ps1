function Register-ToolFaultResolver {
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

    Initialize-ToolFaultResolvers

    if ($script:CustomResolvers.Contains($Name) -and -not $Force) {
        throw "Resolver '$Name' is already registered. Use -Force to replace it."
    }

    $targetSb = if ($PSCmdlet.ParameterSetName -eq 'LlmAdapter') {
        $Trust = 'Llm'
        New-ToolFaultLlmAdapterScriptBlock -Provider $Provider -Endpoint $Endpoint -Model $Model -ApiKey $ApiKey -ApiKeyEnvVar $ApiKeyEnvVar
    } else {
        $ScriptBlock
    }

    if ($PSCmdlet.ShouldProcess("Resolver '$Name'", 'Register ToolFault resolver')) {
        $script:CustomResolvers[$Name] = [pscustomobject]@{
            Name        = $Name
            Trust       = $Trust
            Provider    = if ($PSCmdlet.ParameterSetName -eq 'LlmAdapter') { $Provider } else { 'Custom' }
            ScriptBlock = $targetSb
        }

        # Add custom non-built-in resolver name to active resolver list if not already present
        if ($Name -notin @('Shipped', 'Learned', 'Index', 'Llm')) {
            $cfg = Get-ToolFaultEffectiveConfig
            if ($Name -notin @($cfg.Resolvers)) {
                $newResolvers = @($cfg.Resolvers) + @($Name)
                $null = Set-ToolFaultConfig -Resolvers $newResolvers -Confirm:$false
            }
        }
    }

    return $script:CustomResolvers[$Name]
}
