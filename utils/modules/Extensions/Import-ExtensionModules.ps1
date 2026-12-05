#requires -Version 7.0
#requires -PSEdition Core

$extensionModuleDir = $PSScriptRoot
$extensionModules = @(
    'DeployConfig.psm1',
    'OrchestratorSupport.psm1',
    'PluginPathSupport.psm1',
    'EngineContextSupport.psm1'
)

foreach ($moduleName in $extensionModules) {
    $modulePath = Join-Path $extensionModuleDir $moduleName
    if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
        throw "Extension module not found: $modulePath"
    }

    Import-Module $modulePath -Force
}
