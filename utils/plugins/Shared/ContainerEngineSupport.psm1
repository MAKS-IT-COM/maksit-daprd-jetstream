#requires -Version 7.0
#requires -PSEdition Core

<#
.SYNOPSIS
    Container engine probe, shared pipeline state, and CLI helpers.

.DESCRIPTION
    ContainerEngineProbe sets mandatory shared context fields. Engine-specific plugins call
    Test-ShouldRunContainerEnginePlugin before running (safe skip when another engine is active).
#>

$script:ContainerEngineStateTestOverride = $null

function Set-ContainerEngineStateTestOverride {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$State
    )

    $script:ContainerEngineStateTestOverride = $State
}

function Clear-ContainerEngineStateTestOverride {
    $script:ContainerEngineStateTestOverride = $null
}

function Import-ExternalCommandSupportInternal {
    if (Get-Command Invoke-ExternalCommand -ErrorAction SilentlyContinue) {
        return
    }

    $srcDir = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $candidates = @(
        (Join-Path $srcDir 'modules' 'ExternalCommandSupport.psm1'),
        (Join-Path $PSScriptRoot 'ExternalCommandSupport.psm1')
    )
    foreach ($modulePath in $candidates) {
        if (Test-Path -LiteralPath $modulePath -PathType Leaf) {
            Import-Module $modulePath -Force -Global
            return
        }
    }
}

function Get-ContainerRemoteConnection {
    $containerHost = [Environment]::GetEnvironmentVariable('CONTAINER_HOST')
    $dockerHost = [Environment]::GetEnvironmentVariable('DOCKER_HOST')

    return @{
        ContainerHost = if ([string]::IsNullOrWhiteSpace($containerHost)) { $null } else { $containerHost.Trim() }
        DockerHost    = if ([string]::IsNullOrWhiteSpace($dockerHost)) { $null } else { $dockerHost.Trim() }
    }
}

function Test-ContainerEngineCli {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Executable
    )

    if (-not (Get-Command $Executable -ErrorAction SilentlyContinue)) {
        return $false
    }

    $null = & $Executable version 2>$null
    return $LASTEXITCODE -eq 0
}

function Test-ComposeSubcommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Executable
    )

    if (-not (Get-Command $Executable -ErrorAction SilentlyContinue)) {
        return $false
    }

    $null = & $Executable compose version 2>$null
    return $LASTEXITCODE -eq 0
}

function Resolve-ActiveContainerEngineState {
    if ($null -ne $script:ContainerEngineStateTestOverride) {
        return $script:ContainerEngineStateTestOverride
    }

    $remote = Get-ContainerRemoteConnection
    $forced = [Environment]::GetEnvironmentVariable('MAKSIT_CONTAINER_ENGINE')
    if (-not [string]::IsNullOrWhiteSpace($forced)) {
        $forced = $forced.Trim().ToLowerInvariant()
    }

    $dockerEngineAvailable = Test-ContainerEngineCli 'docker'
    $podmanEngineAvailable = Test-ContainerEngineCli 'podman'

    $invocation = $null
    if ($forced -eq 'docker') {
        if (-not $dockerEngineAvailable) {
            throw 'MAKSIT_CONTAINER_ENGINE=docker but the docker CLI is not available.'
        }

        $invocation = New-ContainerEngineInvocation -Executable 'docker' -Engine 'docker' -Remote $remote
    }
    elseif ($forced -eq 'podman') {
        if (-not $podmanEngineAvailable) {
            throw 'MAKSIT_CONTAINER_ENGINE=podman but the podman CLI is not available.'
        }

        $invocation = New-ContainerEngineInvocation -Executable 'podman' -Engine 'podman' -Remote $remote
    }
    elseif ($remote.ContainerHost) {
        if ($podmanEngineAvailable) {
            $invocation = New-ContainerEngineInvocation -Executable 'podman' -Engine 'podman' -Remote $remote -UsesRemote $true
        }
        elseif ($dockerEngineAvailable) {
            $invocation = New-ContainerEngineInvocation -Executable 'docker' -Engine 'docker' -Remote $remote -UsesRemote $true
        }
        else {
            throw 'CONTAINER_HOST is set but neither podman nor docker CLI is on PATH.'
        }
    }
    elseif ($dockerEngineAvailable) {
        $invocation = New-ContainerEngineInvocation -Executable 'docker' -Engine 'docker' -Remote $remote
    }
    elseif ($podmanEngineAvailable) {
        $invocation = New-ContainerEngineInvocation -Executable 'podman' -Engine 'podman' -Remote $remote
    }
    elseif ($remote.DockerHost -and $dockerEngineAvailable) {
        $invocation = New-ContainerEngineInvocation -Executable 'docker' -Engine 'docker' -Remote $remote -UsesRemote $true
    }

    if ($null -eq $invocation) {
        throw 'No container engine found. Install Docker Desktop or Podman locally, or set CONTAINER_HOST to a remote Podman API.'
    }

    # Compose is optional at probe time — builder images may ship podman/docker without a compose provider.
    # DockerCompose / PodmanCompose plugins fail later via Get-SharedComposeInvocation when they need it.
    $composeInvocation = Resolve-ComposeInvocationForEngine -Engine $invocation.Engine -DockerEngineAvailable $dockerEngineAvailable -PodmanEngineAvailable $podmanEngineAvailable

    return @{
        ActiveContainerEngine = [string]$invocation.Engine
        DockerEngineAvailable = [bool]$dockerEngineAvailable
        PodmanEngineAvailable = [bool]$podmanEngineAvailable
        ContainerExecutable   = [string]$invocation.Executable
        ContainerRemoteLabel  = $invocation.RemoteLabel
        ComposeExecutable     = if ($null -eq $composeInvocation) { $null } else { [string]$composeInvocation.Executable }
        ComposeBaseArgs       = if ($null -eq $composeInvocation) { @() } else { @($composeInvocation.BaseArgs) }
        ComposeEngine         = if ($null -eq $composeInvocation) { $null } else { [string]$composeInvocation.Engine }
    }
}

function Resolve-ComposeInvocationForEngine {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Engine,

        [Parameter(Mandatory = $true)]
        [bool]$DockerEngineAvailable,

        [Parameter(Mandatory = $true)]
        [bool]$PodmanEngineAvailable
    )

    if ($Engine -eq 'docker' -and $DockerEngineAvailable -and (Test-ComposeSubcommand 'docker')) {
        return @{ Executable = 'docker'; BaseArgs = @('compose'); Engine = 'docker' }
    }

    if ($Engine -eq 'podman' -and $PodmanEngineAvailable -and (Test-ComposeSubcommand 'podman')) {
        return @{ Executable = 'podman'; BaseArgs = @('compose'); Engine = 'podman' }
    }

    if ($Engine -eq 'docker' -and (Get-Command docker-compose -ErrorAction SilentlyContinue)) {
        return @{ Executable = 'docker-compose'; BaseArgs = @(); Engine = 'docker-compose' }
    }

    return $null
}

function New-ContainerEngineInvocation {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Executable,

        [Parameter(Mandatory = $true)]
        [string]$Engine,

        [Parameter(Mandatory = $true)]
        [hashtable]$Remote,

        [bool]$UsesRemote = $false
    )

    $remoteLabel = $null
    if ($Remote.ContainerHost) {
        $remoteLabel = "CONTAINER_HOST=$($Remote.ContainerHost)"
    }
    elseif ($Remote.DockerHost) {
        $remoteLabel = "DOCKER_HOST=$($Remote.DockerHost)"
    }

    return @{
        Executable  = $Executable
        Engine      = $Engine
        UsesRemote  = $UsesRemote -or [bool]$Remote.ContainerHost -or [bool]$Remote.DockerHost
        RemoteLabel = $remoteLabel
    }
}

function Set-ContainerEngineSharedState {
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$SharedSettings,

        [Parameter(Mandatory = $true)]
        [hashtable]$State
    )

    if (Get-Command Set-EngineFact -ErrorAction SilentlyContinue) {
        Set-EngineFact -Context $SharedSettings -Namespace 'container' -Name 'probeCompleted' -Value $true -Overwrite Replace -LegacyProperty 'containerEngineProbeCompleted'
        Set-EngineFact -Context $SharedSettings -Namespace 'container' -Name 'activeEngine' -Value $State.ActiveContainerEngine -Overwrite Replace -LegacyProperty 'activeContainerEngine'
        Set-EngineFact -Context $SharedSettings -Namespace 'container' -Name 'dockerAvailable' -Value $State.DockerEngineAvailable -Overwrite Replace -LegacyProperty 'dockerEngineAvailable'
        Set-EngineFact -Context $SharedSettings -Namespace 'container' -Name 'podmanAvailable' -Value $State.PodmanEngineAvailable -Overwrite Replace -LegacyProperty 'podmanEngineAvailable'
        Set-EngineFact -Context $SharedSettings -Namespace 'container' -Name 'executable' -Value $State.ContainerExecutable -Overwrite Replace -LegacyProperty 'containerExecutable'
        if ($State.ContainerRemoteLabel) {
            Set-EngineFact -Context $SharedSettings -Namespace 'container' -Name 'remoteLabel' -Value $State.ContainerRemoteLabel -Overwrite Replace -LegacyProperty 'containerRemoteLabel'
        }
        Set-EngineFact -Context $SharedSettings -Namespace 'compose' -Name 'executable' -Value $State.ComposeExecutable -Overwrite Replace -LegacyProperty 'composeExecutable'
        Set-EngineFact -Context $SharedSettings -Namespace 'compose' -Name 'baseArgs' -Value $State.ComposeBaseArgs -Overwrite Replace -LegacyProperty 'composeBaseArgs'
        Set-EngineFact -Context $SharedSettings -Namespace 'compose' -Name 'engine' -Value $State.ComposeEngine -Overwrite Replace -LegacyProperty 'composeEngine'
        return
    }

    $SharedSettings | Add-Member -NotePropertyName containerEngineProbeCompleted -NotePropertyValue $true -Force
    $SharedSettings | Add-Member -NotePropertyName activeContainerEngine -NotePropertyValue $State.ActiveContainerEngine -Force
    $SharedSettings | Add-Member -NotePropertyName dockerEngineAvailable -NotePropertyValue $State.DockerEngineAvailable -Force
    $SharedSettings | Add-Member -NotePropertyName podmanEngineAvailable -NotePropertyValue $State.PodmanEngineAvailable -Force
    $SharedSettings | Add-Member -NotePropertyName containerExecutable -NotePropertyValue $State.ContainerExecutable -Force

    if ($State.ContainerRemoteLabel) {
        $SharedSettings | Add-Member -NotePropertyName containerRemoteLabel -NotePropertyValue $State.ContainerRemoteLabel -Force
    }

    $SharedSettings | Add-Member -NotePropertyName composeExecutable -NotePropertyValue $State.ComposeExecutable -Force
    $SharedSettings | Add-Member -NotePropertyName composeBaseArgs -NotePropertyValue $State.ComposeBaseArgs -Force
    $SharedSettings | Add-Member -NotePropertyName composeEngine -NotePropertyValue $State.ComposeEngine -Force
}

function Assert-ContainerEngineProbeCompleted {
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$SharedSettings
    )

    $completed = $false
    if (Get-Command Test-EngineFact -ErrorAction SilentlyContinue) {
        $completed = Test-EngineFact -Context $SharedSettings -Namespace 'container' -Name 'probeCompleted' -LegacyProperty @('containerEngineProbeCompleted')
    }
    elseif (($SharedSettings.PSObject.Properties.Name -contains 'containerEngineProbeCompleted') -and $SharedSettings.containerEngineProbeCompleted) {
        $completed = $true
    }

    if (-not $completed) {
        throw 'ContainerEngineProbe must run before container engine plugins. Add ContainerEngineProbe as the first enabled plugin in scriptSettings.json.'
    }
}

function Test-ShouldRunContainerEnginePlugin {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('docker', 'podman')]
        [string]$RequiredEngine,

        [Parameter(Mandatory = $true)]
        [psobject]$SharedSettings,

        [Parameter(Mandatory = $true)]
        [string]$PluginName
    )

    Assert-ContainerEngineProbeCompleted -SharedSettings $SharedSettings

    if ([string]$SharedSettings.activeContainerEngine -eq $RequiredEngine) {
        return $true
    }

    $engineAvailable = if ($RequiredEngine -eq 'docker') {
        [bool]$SharedSettings.dockerEngineAvailable
    }
    else {
        [bool]$SharedSettings.podmanEngineAvailable
    }

    Write-Log -Level 'INFO' -Message "Skipping $PluginName (requires $RequiredEngine; active engine: $($SharedSettings.activeContainerEngine); ${RequiredEngine} CLI available: $engineAvailable)."
    return $false
}

function Get-SharedContainerEngineInvocation {
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$SharedSettings
    )

    Assert-ContainerEngineProbeCompleted -SharedSettings $SharedSettings

    return @{
        Executable  = [string]$SharedSettings.containerExecutable
        Engine      = [string]$SharedSettings.activeContainerEngine
        RemoteLabel = if ($SharedSettings.PSObject.Properties.Name -contains 'containerRemoteLabel') { [string]$SharedSettings.containerRemoteLabel } else { $null }
    }
}

function Get-SharedComposeInvocation {
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$SharedSettings
    )

    Assert-ContainerEngineProbeCompleted -SharedSettings $SharedSettings

    if ([string]::IsNullOrWhiteSpace([string]$SharedSettings.composeExecutable)) {
        throw "Compose is not available for active engine '$($SharedSettings.activeContainerEngine)'. Install docker compose or podman compose."
    }

    return @{
        Executable = [string]$SharedSettings.composeExecutable
        BaseArgs   = @($SharedSettings.composeBaseArgs)
        Engine     = [string]$SharedSettings.composeEngine
    }
}

function Get-ContainerEngineDisplayName {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Engine
    )

    if ($Engine.RemoteLabel) {
        return "$($Engine.Engine) ($($Engine.RemoteLabel))"
    }

    return [string]$Engine.Engine
}

function Write-NestedContainerLogLine {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Scope,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Line,

        [ValidateSet('stdout', 'stderr')]
        [string]$Stream = 'stdout'
    )

    $trimmed = if ($null -eq $Line) { '' } else { $Line.TrimEnd("`r") }
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return
    }

    $output = "[nested:$Scope] $trimmed"
    if ($Stream -eq 'stderr') {
        Write-Host $output -ForegroundColor Red
    }
    else {
        Write-Host $output
    }
}

function Invoke-ContainerEngineWithNestedLog {
    <#
    .SYNOPSIS
        Runs a container CLI command and prefixes each output line with [nested:scope] for matryoshka log aggregation.
        Callers must read $LASTEXITCODE immediately after.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Engine,

        [Parameter(Mandatory = $true)]
        [string]$NestedScope,

        [Parameter(ValueFromRemainingArguments = $true)]
        [string[]]$ArgumentList
    )

    Import-ExternalCommandSupportInternal
    $output = Invoke-ExternalCommand -Name $Engine.Executable -ArgumentList $ArgumentList -MergeErrorOutput -ThrowOnError:$false
    foreach ($item in @($output)) {
        $lineText = if ($item -is [System.Management.Automation.ErrorRecord]) {
            $item.ToString()
        }
        else {
            [string]$item
        }

        if ([string]::IsNullOrWhiteSpace($lineText)) {
            continue
        }

        $stream = if ($item -is [System.Management.Automation.ErrorRecord]) { 'stderr' } else { 'stdout' }
        Write-NestedContainerLogLine -Scope $NestedScope -Line $lineText -Stream $stream
    }
}

function Invoke-ContainerEngine {
    <#
    .SYNOPSIS
        Runs a container CLI command. Non-zero exit throws unless -IgnoreExitCode
        (e.g. logout in finally). Use a switch — not a bool named ThrowOnError —
        so CLI flags like -t (tag) are not bound as our parameters.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Engine,

        [switch]$IgnoreExitCode,

        [Parameter(ValueFromRemainingArguments = $true)]
        [string[]]$ArgumentList
    )

    Import-ExternalCommandSupportInternal
    Invoke-ExternalCommand -Name $Engine.Executable -ArgumentList $ArgumentList -ThrowOnError:(-not $IgnoreExitCode.IsPresent) | Out-Null
}

function Invoke-ContainerEngineWithInput {
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Engine,

        [Parameter(Mandatory = $true)]
        [string]$InputObject,

        [Parameter(ValueFromRemainingArguments = $true)]
        [string[]]$ArgumentList
    )

    Import-ExternalCommandSupportInternal
    Invoke-ExternalCommand -Name $Engine.Executable -ArgumentList $ArgumentList -InputObject $InputObject -MergeErrorOutput -ThrowOnError:$false | Out-Default
}

function Resolve-ContainerRegistryEndpoint {
    <#
    .SYNOPSIS
        Resolves registry host and insecure/HTTP mode from a catalog url + optional insecure flag.

    .DESCRIPTION
        The catalog url (containerRegistries.registries.<Key>.url) may be a bare host (cr.example.com / 172.16.0.16) or include a scheme.
        http:// forces Insecure=$true. https:// or bare host use TLS unless -Insecure is set.
        Image refs and login always use RegistryHost without scheme.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$RegistryUrl,

        [bool]$Insecure = $false
    )

    $raw = if ($null -eq $RegistryUrl) { '' } else { $RegistryUrl.Trim().TrimEnd('/') }
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw "Registry url is empty."
    }

    $resolvedInsecure = [bool]$Insecure
    $hostPart = $raw

    if ($raw -match '^(?i)https://(.+)$') {
        $hostPart = $Matches[1]
    }
    elseif ($raw -match '^(?i)http://(.+)$') {
        $hostPart = $Matches[1]
        $resolvedInsecure = $true
    }
    elseif ($raw -match '^(?i)oci://(.+)$') {
        $hostPart = $Matches[1]
    }

    $hostPart = $hostPart.Trim().TrimEnd('/')
    if ([string]::IsNullOrWhiteSpace($hostPart)) {
        throw "Registry url '$RegistryUrl' did not contain a registry host."
    }

    # Login host is authority only (host[:port]); strip path if a scheme URL included one.
    if ($hostPart -match '^([^/]+)/') {
        $hostPart = $Matches[1]
    }

    return @{
        RegistryHost = $hostPart
        Insecure     = $resolvedInsecure
    }
}

function Get-ContainerRegistryTlsArgs {
    <#
    .SYNOPSIS
        Engine-specific CLI args for insecure/HTTP registry login and push.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Engine,

        [bool]$Insecure
    )

    if (-not $Insecure) {
        return @()
    }

    if ([string]$Engine.Engine -eq 'podman') {
        return @('--tls-verify=false')
    }

    # Docker has no per-command TLS skip; daemon insecure-registries is required (see Assert-DockerInsecureRegistryConfigured).
    return @()
}

function Test-DockerRegistryHostIsInsecure {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RegistryHost,

        [Parameter(Mandatory = $true)]
        $RegistryConfig
    )

    $hostKey = $RegistryHost.Trim().ToLowerInvariant()
    if ($RegistryConfig.PSObject.Properties.Name -contains 'IndexConfigs' -and $null -ne $RegistryConfig.IndexConfigs) {
        foreach ($prop in @($RegistryConfig.IndexConfigs.PSObject.Properties)) {
            if ([string]$prop.Name.ToLowerInvariant() -ne $hostKey) {
                continue
            }
            $entry = $prop.Value
            if ($null -ne $entry -and $entry.PSObject.Properties.Name -contains 'Secure' -and -not [bool]$entry.Secure) {
                return $true
            }
        }
    }

    $cidrs = @()
    if ($RegistryConfig.PSObject.Properties.Name -contains 'InsecureRegistryCIDRs' -and $null -ne $RegistryConfig.InsecureRegistryCIDRs) {
        $cidrs = @($RegistryConfig.InsecureRegistryCIDRs | ForEach-Object { [string]$_ })
    }

    $ipText = $RegistryHost
    if ($ipText -match '^\[(.+)\]:\d+$') {
        $ipText = $Matches[1]
    }
    elseif ($ipText -match '^([^:]+):\d+$' -and $ipText -notmatch '^\[' ) {
        $ipText = $Matches[1]
    }

    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($ipText, [ref]$ip)) {
        return $false
    }

    foreach ($cidr in $cidrs) {
        if ([string]::IsNullOrWhiteSpace($cidr)) {
            continue
        }
        $parts = $cidr.Split('/')
        if ($parts.Count -ne 2) {
            continue
        }
        $network = $null
        if (-not [System.Net.IPAddress]::TryParse($parts[0], [ref]$network)) {
            continue
        }
        $prefix = 0
        if (-not [int]::TryParse($parts[1], [ref]$prefix)) {
            continue
        }
        if ($ip.AddressFamily -ne $network.AddressFamily) {
            continue
        }

        $ipBytes = $ip.GetAddressBytes()
        $netBytes = $network.GetAddressBytes()
        $fullBytes = [int][math]::Floor($prefix / 8)
        $remainBits = $prefix % 8
        $match = $true
        for ($i = 0; $i -lt $fullBytes; $i++) {
            if ($ipBytes[$i] -ne $netBytes[$i]) {
                $match = $false
                break
            }
        }
        if ($match -and $remainBits -gt 0 -and $fullBytes -lt $ipBytes.Length) {
            $mask = [byte](0xFF -shl (8 - $remainBits)) -band 0xFF
            if (($ipBytes[$fullBytes] -band $mask) -ne ($netBytes[$fullBytes] -band $mask)) {
                $match = $false
            }
        }
        if ($match) {
            return $true
        }
    }

    return $false
}

function Assert-DockerInsecureRegistryConfigured {
    <#
    .SYNOPSIS
        Fails fast when Docker is selected and the registry is not in daemon insecure-registries.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Engine,

        [Parameter(Mandatory = $true)]
        [string]$RegistryHost
    )

    if ([string]$Engine.Engine -ne 'docker') {
        return
    }

    Import-ExternalCommandSupportInternal
    $raw = Invoke-ExternalCommand -Name $Engine.Executable -ArgumentList @(
        'info', '--format', '{{json .RegistryConfig}}'
    ) -MergeErrorOutput -ThrowOnError:$false | Out-String
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) {
        throw "Docker insecure registry preflight failed: could not read RegistryConfig from 'docker info' for '$RegistryHost' (exit code: $LASTEXITCODE). Output: $raw"
    }

    try {
        $config = $raw.Trim() | ConvertFrom-Json
    }
    catch {
        throw "Docker insecure registry preflight failed: could not parse RegistryConfig JSON for '$RegistryHost': $($_.Exception.Message)"
    }

    if (Test-DockerRegistryHostIsInsecure -RegistryHost $RegistryHost -RegistryConfig $config) {
        return
    }

    throw @"
Docker cannot use HTTP/insecure registry '$RegistryHost' until it is listed under insecure-registries in the Docker daemon (Docker Desktop → Docker Engine JSON, or daemon.json), then restart Docker. Example: { `"insecure-registries`": [`"$RegistryHost`"] }. Podman uses --tls-verify=false per command and does not need this daemon change.
"@
}

Export-ModuleMember -Function `
    Get-ContainerRemoteConnection, `
    Resolve-ActiveContainerEngineState, `
    Set-ContainerEngineSharedState, `
    Assert-ContainerEngineProbeCompleted, `
    Test-ShouldRunContainerEnginePlugin, `
    Get-SharedContainerEngineInvocation, `
    Get-SharedComposeInvocation, `
    Get-ContainerEngineDisplayName, `
    Set-ContainerEngineStateTestOverride, `
    Clear-ContainerEngineStateTestOverride, `
    Invoke-ContainerEngine, `
    Invoke-ContainerEngineWithNestedLog, `
    Write-NestedContainerLogLine, `
    Invoke-ContainerEngineWithInput, `
    Test-ContainerEngineCli, `
    Test-ComposeSubcommand, `
    Resolve-ContainerRegistryEndpoint, `
    Get-ContainerRegistryTlsArgs, `
    Test-DockerRegistryHostIsInsecure, `
    Assert-DockerInsecureRegistryConfigured
