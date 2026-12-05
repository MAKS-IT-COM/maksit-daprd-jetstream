#requires -Version 7.0
#requires -PSEdition Core

function Get-ExtensionPluginModulePaths {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PluginsRoot,

        [Parameter(Mandatory = $true)]
        [string]$PluginFileName
    )

    foreach ($group in @('Docker', 'Podman', 'Helm')) {
        Join-Path (Join-Path $PluginsRoot $group) $PluginFileName
    }
}

Export-ModuleMember -Function Get-ExtensionPluginModulePaths
