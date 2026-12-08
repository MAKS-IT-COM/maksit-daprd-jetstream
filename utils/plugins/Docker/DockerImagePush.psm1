#requires -Version 7.0
#requires -PSEdition Core

<#
.SYNOPSIS
    Docker image publish plugin — build and push images via docker (Docker Desktop / local docker CLI).

.DESCRIPTION
    Requires ContainerEngineProbe first. Skips safely when activeContainerEngine is podman.
    Builds any Dockerfile listed in images[]; not limited to .NET projects.

    Supports HTTP/insecure registries via containerRegistries.registries.<Key>.insecure: true (or a catalog
    url with an http:// scheme). Docker has no per-command TLS skip flag — the daemon must list the host
    under insecure-registries (Docker Desktop Engine JSON / daemon.json) before login/push.
#>

if (-not (Get-Command Import-PluginDependency -ErrorAction SilentlyContinue)) {
    $srcDir = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $pluginSupportModulePath = Join-Path $srcDir 'modules/Engine/PluginSupport.psm1'
    if (Test-Path $pluginSupportModulePath -PathType Leaf) {
        Import-Module $pluginSupportModulePath -Force -Global -ErrorAction Stop
    }
}

function Invoke-Plugin {
    param(
        [Parameter(Mandatory = $true)]
        $Settings
    )

    Import-PluginDependency -ModuleName 'Logging' -RequiredCommand 'Write-Log'
    Import-PluginDependency -ModuleName 'ContainerEngineSupport' -RequiredCommand 'Test-ShouldRunContainerEnginePlugin'
    Import-PluginDependency -ModuleName 'ContainerImagePushSupport' -RequiredCommand 'Invoke-ContainerImagePush'

    $shared = $Settings.context
    if (-not (Test-ShouldRunContainerEnginePlugin -RequiredEngine 'docker' -SharedSettings $shared -PluginName 'DockerImagePush')) {
        return
    }

    Invoke-ContainerImagePush -Settings $Settings -PluginDisplayName 'DockerImagePush'
}

function Get-PluginMetadata {
    [pscustomobject]@{ mutatesRemote = $true }
}

Export-ModuleMember -Function Invoke-Plugin, Get-PluginMetadata
