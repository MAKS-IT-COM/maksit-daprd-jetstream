#requires -Version 7.0
#requires -PSEdition Core

function Get-ReleaseModeArgument {
    param(
        [object[]]$ArgumentList = @()
    )

    for ($index = 0; $index -lt $ArgumentList.Count; $index++) {
        $token = [string]$ArgumentList[$index]
        if ($token -eq '-Mode' -and ($index + 1) -lt $ArgumentList.Count) {
            $mode = [string]$ArgumentList[$index + 1]
            if ($mode -in @('single', 'ha')) {
                return $mode
            }

            throw "Release -Mode must be 'single' or 'ha' (got '$mode')."
        }
    }

    return $null
}

function Initialize-ReleaseExtension {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptDir,

        [object[]]$ArgumentList = @()
    )

    $modeOverride = Get-ReleaseModeArgument -ArgumentList $ArgumentList
    $getSettingsParams = @{ ScriptDir = $ScriptDir }
    if ($null -ne $modeOverride) {
        $getSettingsParams['Mode'] = $modeOverride
    }

    $settings = Get-ExtensionScriptSettings @getSettingsParams
    $resolveModeParams = @{ Settings = $settings }
    if ($null -ne $modeOverride) {
        $resolveModeParams['ModeOverride'] = $modeOverride
    }

    $deployMode = Get-DeployModeFromSettings @resolveModeParams

    return [pscustomobject]@{
        Settings = $settings
        ContextData = [pscustomobject]@{
            deployMode = $deployMode
        }
        StepBanner = "RELEASE ENGINE (deploy mode: $deployMode)"
    }
}

function Expand-ExtensionEngineContext {
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$Context,

        [Parameter(Mandatory = $false)]
        [string]$ScriptDir,

        [Parameter(Mandatory = $false)]
        [psobject]$Settings,

        [Parameter(Mandatory = $false)]
        [psobject]$ExtensionData
    )

    $deployMode = if ($null -ne $ExtensionData -and $ExtensionData.PSObject.Properties.Name -contains 'deployMode') {
        [string]$ExtensionData.deployMode
    }
    else {
        'ha'
    }

    $orchestrator = Get-PluginOrchestrator
    if ($orchestrator) {
        Write-Log -Level 'INFO' -Message "  Orchestrator: $orchestrator (plugin profile filtering active)"
    }
    else {
        Write-Log -Level 'INFO' -Message '  Orchestrator: not set (all plugins eligible)'
    }

    if (Get-Command Set-EngineState -ErrorAction SilentlyContinue) {
        Set-EngineState -Context $Context -Name 'deployMode' -Value $deployMode
        Set-EngineState -Context $Context -Name 'orchestrator' -Value $orchestrator
    }
    else {
        $Context | Add-Member -NotePropertyName deployMode -NotePropertyValue $deployMode -Force
        $Context | Add-Member -NotePropertyName orchestrator -NotePropertyValue $orchestrator -Force
    }
    return $Context
}

Export-ModuleMember -Function Initialize-ReleaseExtension, Expand-ExtensionEngineContext
