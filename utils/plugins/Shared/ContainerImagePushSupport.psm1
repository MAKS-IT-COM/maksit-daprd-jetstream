#requires -Version 7.0
#requires -PSEdition Core

<#
.SYNOPSIS
    Shared container image build/push logic for DockerImagePush and PodmanImagePush.
#>

$containerEngineSupportModulePath = Join-Path $PSScriptRoot 'ContainerEngineSupport.psm1'
if (Test-Path $containerEngineSupportModulePath -PathType Leaf) {
    Import-Module $containerEngineSupportModulePath -Force -Global
}

function Set-ContainerImageEnvVersionValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [string]$Version
    )

    $content = Get-Content -LiteralPath $FilePath -Raw
    if ($content -match '(?m)^\s*VITE_APP_VERSION\s*=') {
        $content = $content -replace '(?m)^\s*VITE_APP_VERSION\s*=.*$', "VITE_APP_VERSION=$Version"
    }
    else {
        $separator = if ($content -match "(\r?\n)$") { '' } else { [Environment]::NewLine }
        $content = "$content${separator}VITE_APP_VERSION=$Version"
    }

    Set-Content -LiteralPath $FilePath -Value $content -NoNewline
}

function Resolve-ContainerImageRepositoryPath {
    <#
    .SYNOPSIS
        Normalizes ImagePush repositoryPath (prefix after registry host, before service).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$RepositoryPath
    )

    $path = [string]$RepositoryPath
    if ([string]::IsNullOrWhiteSpace($path)) {
        throw "repositoryPath must be a non-empty OCI path prefix after the registry host (e.g. 'MAKS-IT-COM/maksit-cr')."
    }

    $path = $path.Trim().Trim('/').Replace('\', '/')
    if ([string]::IsNullOrWhiteSpace($path) -or $path.Contains('//')) {
        throw "repositoryPath must be a non-empty OCI path without empty segments (got: $RepositoryPath)."
    }

    foreach ($segment in @($path.Split('/'))) {
        if ([string]::IsNullOrWhiteSpace($segment)) {
            throw "repositoryPath must not contain empty segments (got: $RepositoryPath)."
        }
    }

    return $path
}

function Get-ContainerImageRepositoryBase {
    <#
    .SYNOPSIS
        Builds the untagged repository path for ImagePush.
    .DESCRIPTION
        host/{repositoryPath}/{service} — repositoryPath is a free-form OCI prefix (Harbor or custom CR).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$RegistryHost,

        [Parameter(Mandatory = $true)]
        [string]$RepositoryPath,

        [Parameter(Mandatory = $true)]
        [string]$Service
    )

    $path = Resolve-ContainerImageRepositoryPath -RepositoryPath $RepositoryPath
    if ([string]::IsNullOrWhiteSpace($Service) -or $Service.Contains('/') -or $Service.Contains('\')) {
        throw "images[].service must be a non-empty short name without '/' or '\\' (got: $Service)."
    }

    return "$RegistryHost/$path/$Service"
}

function Get-ImagePushSettingString {
    param(
        $Object,
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ($null -eq $Object) {
        return ''
    }

    if ($Object.PSObject.Properties.Name -contains $Name -and -not [string]::IsNullOrWhiteSpace([string]$Object.$Name)) {
        return ([string]$Object.$Name).Trim()
    }

    return ''
}

function Resolve-ImagePushRegistryTarget {
    <#
    .SYNOPSIS
        Resolves registry host, insecure flag, and PascalCase catalog key for one ImagePush image.
    .DESCRIPTION
        Per-image registryUrl / containerRegistryKey / insecure override the plugin-level defaults.
        Host stays in scriptSettings; credentials come from ContainerRegistry map[key].
    #>
    param(
        [Parameter(Mandatory = $true)]
        $PluginSettings,

        $ImageEntry,

        [Parameter(Mandatory = $true)]
        [string]$PluginDisplayName,

        [Parameter(Mandatory = $true)]
        [string]$ServiceName
    )

    $url = Get-ImagePushSettingString -Object $ImageEntry -Name 'registryUrl'
    if ([string]::IsNullOrWhiteSpace($url)) {
        $url = Get-ImagePushSettingString -Object $PluginSettings -Name 'registryUrl'
    }
    if ([string]::IsNullOrWhiteSpace($url)) {
        throw "$PluginDisplayName image '$ServiceName' requires 'registryUrl' (on the image or the plugin)."
    }

    $key = Get-ImagePushSettingString -Object $ImageEntry -Name 'containerRegistryKey'
    if ([string]::IsNullOrWhiteSpace($key)) {
        $key = Get-ImagePushSettingString -Object $PluginSettings -Name 'containerRegistryKey'
    }
    if ([string]::IsNullOrWhiteSpace($key)) {
        throw "$PluginDisplayName image '$ServiceName' requires 'containerRegistryKey' (PascalCase, e.g. Harbor)."
    }
    if (-not (Test-ContainerRegistryCatalogKey -Key $key)) {
        throw "$PluginDisplayName image '$ServiceName': containerRegistryKey '$key' must be PascalCase (e.g. Harbor, InCluster)."
    }

    $insecureSetting = $false
    if ($null -ne $ImageEntry -and $ImageEntry.PSObject.Properties.Name -contains 'insecure' -and $null -ne $ImageEntry.insecure) {
        $insecureSetting = [bool]$ImageEntry.insecure
    }
    elseif ($PluginSettings.PSObject.Properties.Name -contains 'insecure' -and $null -ne $PluginSettings.insecure) {
        $insecureSetting = [bool]$PluginSettings.insecure
    }

    $endpoint = Resolve-ContainerRegistryEndpoint -RegistryUrl $url -Insecure:$insecureSetting
    $hostName = [string]$endpoint.RegistryHost
    $catalogKey = [string]$key
    return [pscustomobject]@{
        RegistryHost = $hostName
        Insecure     = [bool]$endpoint.Insecure
        CatalogKey   = $catalogKey
        SessionKey   = "${hostName}`0${catalogKey}"
    }
}

function Invoke-ContainerImagePush {
    param(
        [Parameter(Mandatory = $true)]
        $Settings,

        [Parameter(Mandatory = $true)]
        [string]$PluginDisplayName
    )

    Import-PluginDependency -ModuleName 'Logging' -RequiredCommand 'Write-Log'
    Import-PluginDependency -ModuleName 'ContainerEngineSupport' -RequiredCommand 'Get-SharedContainerEngineInvocation'
    Import-PluginDependency -ModuleName 'ContainerEngineSupport' -RequiredCommand 'Resolve-ContainerRegistryEndpoint'
    Import-PluginDependency -ModuleName 'CosignSignSupport' -RequiredCommand 'Test-ContainerImageSignRequested'
    Import-PluginDependency -ModuleName 'ChangelogSupport' -RequiredCommand 'Test-ReleaseSemverPrerelease'

    $pluginSettings = $Settings
    $shared = $Settings.context
    $dryRun = Test-PluginSkipsRemoteMutation -Plugin $pluginSettings -SharedSettings $shared
    $engine = Get-SharedContainerEngineInvocation -SharedSettings $shared
    $engineName = Get-ContainerEngineDisplayName -Engine $engine

    Assert-RetiredContainerRegistrySettingsAbsent -Object $pluginSettings -Context $PluginDisplayName
    foreach ($img in @($pluginSettings.images)) {
        Assert-RetiredContainerRegistrySettingsAbsent -Object $img -Context "$PluginDisplayName images[]"
    }

    $containerRegistrySecret = Resolve-PluginSecretName -PluginSettings $pluginSettings -PropertyName 'containerRegistrySecret' -PluginDisplayName $PluginDisplayName -Required

    foreach ($legacyKey in @('repositoryLayout', 'organizationName', 'applicationName', 'projectName')) {
        if ($pluginSettings.PSObject.Properties.Name -contains $legacyKey -and -not [string]::IsNullOrWhiteSpace([string]$pluginSettings.$legacyKey)) {
            throw "$PluginDisplayName no longer supports '$legacyKey'. Use 'repositoryPath' (OCI prefix after registry host; image is repositoryPath/service)."
        }
    }

    if ([string]::IsNullOrWhiteSpace($pluginSettings.repositoryPath)) {
        throw "$PluginDisplayName requires 'repositoryPath' (OCI path prefix after registry host, e.g. MAKS-IT-COM/maksit-cr)."
    }
    $repositoryPath = Resolve-ContainerImageRepositoryPath -RepositoryPath ([string]$pluginSettings.repositoryPath)

    if ([string]::IsNullOrWhiteSpace($pluginSettings.contextPath)) {
        throw "$PluginDisplayName requires 'contextPath' (build context, relative to engines/release folder)."
    }

    if (-not $pluginSettings.images -or @($pluginSettings.images).Count -eq 0) {
        throw "$PluginDisplayName requires a non-empty 'images' array with 'service' and 'dockerfile' per entry."
    }

    $scriptDir = $shared.scriptDir
    $contextPath = [System.IO.Path]::GetFullPath((Join-Path $scriptDir ([string]$pluginSettings.contextPath)))
    if (-not (Test-Path $contextPath -PathType Container)) {
        throw "Build context directory not found: $contextPath"
    }

    $bareVersion = $null
    if ($shared.PSObject.Properties.Name -contains 'version' -and -not [string]::IsNullOrWhiteSpace([string]$shared.version)) {
        $bareVersion = ([string]$shared.version).Trim() -replace '^[vV]', ''
    }
    if ([string]::IsNullOrWhiteSpace($bareVersion) -and $shared.PSObject.Properties.Name -contains 'tag') {
        $bareVersion = ([string]$shared.tag).Trim() -replace '^[vV]', ''
    }
    if ([string]::IsNullOrWhiteSpace($bareVersion)) {
        throw "${PluginDisplayName}: could not derive version tag (need shared.version from a version plugin or shared.tag)."
    }

    $anySignRequested = $false
    $cosignKeySecret = $null
    $cosignKeyPasswordSecret = $null
    foreach ($img in @($pluginSettings.images)) {
        if (Test-ContainerImageSignRequested -ImageEntry $img) {
            $anySignRequested = $true
            break
        }
    }

    if ($anySignRequested) {
        $cosignKeySecret = Resolve-PluginSecretName -PluginSettings $pluginSettings -PropertyName 'cosignKeySecret' -PluginDisplayName $PluginDisplayName -Required
        $cosignKeyPasswordSecret = Resolve-PluginSecretName -PluginSettings $pluginSettings -PropertyName 'cosignKeyPasswordSecret' -PluginDisplayName $PluginDisplayName
    }

    if ($anySignRequested -and -not $dryRun) {
        Import-PluginDependency -ModuleName 'ScriptConfig' -RequiredCommand 'Assert-Command'
        Assert-Command cosign
    }

    $primaryImageRefs = New-Object System.Collections.Generic.List[string]
    $pushedImageRefs = New-Object System.Collections.Generic.List[string]
    $signedPrimaryByService = [ordered]@{}
    $signedTargetByService = [ordered]@{}
    $signGroups = @{}
    function Add-ImageRef([System.Collections.Generic.List[string]]$List, [string]$Ref) {
        if ([string]::IsNullOrWhiteSpace($Ref)) { return }
        if (-not $List.Contains($Ref)) { [void]$List.Add($Ref) }
    }

    function Add-SignGroupRef {
        param($Target, [string]$Ref)
        $sessionKey = [string]$Target.SessionKey
        if (-not $signGroups.ContainsKey($sessionKey)) {
            $signGroups[$sessionKey] = [pscustomobject]@{
                Target = $Target
                Refs   = New-Object System.Collections.Generic.List[string]
            }
        }

        $list = $signGroups[$sessionKey].Refs
        if (-not $list.Contains($Ref)) {
            [void]$list.Add($Ref)
        }
    }

    if ($dryRun) {
        foreach ($img in @($pluginSettings.images)) {
            if ($null -eq $img.service -or $null -eq $img.dockerfile) {
                throw "Each images[] entry must define 'service' and 'dockerfile'."
            }

            $service = [string]$img.service
            $dockerfileRel = [string]$img.dockerfile
            $imgContextPath = $contextPath
            if ($img.PSObject.Properties.Name -contains 'contextPath' -and -not [string]::IsNullOrWhiteSpace([string]$img.contextPath)) {
                $imgContextPath = [System.IO.Path]::GetFullPath((Join-Path $scriptDir ([string]$img.contextPath)))
            }

            $dockerfilePath = [System.IO.Path]::GetFullPath((Join-Path $imgContextPath $dockerfileRel))
            if (-not (Test-Path $dockerfilePath -PathType Leaf)) {
                throw "Dockerfile not found: $dockerfilePath"
            }

            $target = Resolve-ImagePushRegistryTarget -PluginSettings $pluginSettings -ImageEntry $img -PluginDisplayName $PluginDisplayName -ServiceName $service
            $plannedBase = Get-ContainerImageRepositoryBase -RegistryHost $target.RegistryHost `
                -RepositoryPath $repositoryPath `
                -Service $service
            $plannedRef = "${plannedBase}:$bareVersion"
            Write-Log -Level 'INFO' -Message "Dry run: would build and push $plannedRef via $engineName (dockerfile: $dockerfilePath)"
            Add-ImageRef $primaryImageRefs $plannedRef
            Add-ImageRef $pushedImageRefs $plannedRef

            if (Test-ContainerImageSignRequested -ImageEntry $img) {
                Add-SignGroupRef -Target $target -Ref $plannedRef
                $signedPrimaryByService[$service] = $plannedRef
                $signedTargetByService[$service] = $target
            }
        }

        foreach ($group in @($signGroups.Values)) {
            $groupTarget = $group.Target
            $cosignSplat = @{
                ImageRefs               = @($group.Refs)
                RegistryHost            = [string]$groupTarget.RegistryHost
                CatalogKey              = [string]$groupTarget.CatalogKey
                CatalogSlot             = $containerRegistrySecret
                CosignKeySlot           = $cosignKeySecret
                CosignKeyPasswordSlot   = $cosignKeyPasswordSecret
                SharedSettings          = $shared
                Insecure                = [bool]$groupTarget.Insecure
                DryRun                  = $true
            }
            Invoke-CosignSignImageRefs @cosignSplat
        }
        if ($signGroups.Count -gt 0) {
            Write-Log -Level 'INFO' -Message 'Dry run: would resolve RepoDigests for signed images (no digest facts written).'
        }

        if (Get-Command Set-EngineFact -ErrorAction SilentlyContinue) {
            Set-EngineFact -Context $shared -Namespace 'container' -Name 'primaryImageRefs' -Value @($primaryImageRefs) -Overwrite Replace
            Set-EngineFact -Context $shared -Namespace 'container' -Name 'pushedImageRefs' -Value @($pushedImageRefs) -Overwrite Replace
        }

        Write-Log -Level 'OK' -Message "  $PluginDisplayName dry run completed."
        return
    }

    $imageTags = New-Object System.Collections.Generic.List[string]
    function Add-ImageTag([System.Collections.Generic.List[string]]$List, [string]$Tag) {
        if ([string]::IsNullOrWhiteSpace($Tag)) { return }
        if (-not $List.Contains($Tag)) { [void]$List.Add($Tag) }
    }
    Add-ImageTag $imageTags $bareVersion
    Add-ImageTag $imageTags "v$bareVersion"
    if ($shared.PSObject.Properties.Name -contains 'tag') {
        Add-ImageTag $imageTags ([string]$shared.tag).Trim()
    }
    $pushLatest = if ($null -ne $pluginSettings.pushLatest) { [bool]$pluginSettings.pushLatest } else { $true }
    if (Test-ReleaseSemverPrerelease -Version $bareVersion) {
        if ($pushLatest) {
            Write-Log -Level 'WARN' -Message "Skipping image tag 'latest' because version $bareVersion is a SemVer prerelease."
        }
        $pushLatest = $false
    }
    if ($pushLatest) {
        Add-ImageTag $imageTags 'latest'
    }

    $loginSessions = @{}
    $loggedInHosts = New-Object System.Collections.Generic.List[string]
    function Ensure-ImagePushRegistryLogin {
        param($Target)
        $sessionKey = [string]$Target.SessionKey
        if ($loginSessions.ContainsKey($sessionKey)) {
            return $loginSessions[$sessionKey]
        }

        $sessionCreds = Get-RegistryCredentialsFromRuntime -Key ([string]$Target.CatalogKey) -Slot $containerRegistrySecret -SharedSettings $shared
        $tlsArgs = @(Get-ContainerRegistryTlsArgs -Engine $engine -Insecure:([bool]$Target.Insecure))
        $hostName = [string]$Target.RegistryHost

        if ([bool]$Target.Insecure) {
            Write-Log -Level 'INFO' -Message "Using insecure/HTTP registry mode for $hostName"
            if ([string]$engine.Engine -eq 'docker') {
                Assert-DockerInsecureRegistryConfigured -Engine $engine -RegistryHost $hostName
            }
        }

        Write-Log -Level 'STEP' -Message "Container login to $hostName via $engineName..."
        $loginArgs = @('login', $hostName, '-u', $sessionCreds.User, '--password-stdin') + $tlsArgs
        $loginResult = Invoke-ContainerEngineWithInput -Engine $engine -InputObject $sessionCreds.Password @loginArgs
        if ($LASTEXITCODE -ne 0 -or ($loginResult -notmatch 'Login Succeeded')) {
            throw "Container login failed for ${hostName}: $loginResult"
        }

        $loginSessions[$sessionKey] = [pscustomobject]@{
            Creds   = $sessionCreds
            TlsArgs = $tlsArgs
        }
        if (-not $loggedInHosts.Contains($hostName)) {
            [void]$loggedInHosts.Add($hostName)
        }
        return $loginSessions[$sessionKey]
    }

    $signedImageDigests = [ordered]@{}
    $signedImageRefs = [ordered]@{}

    try {
        foreach ($img in @($pluginSettings.images)) {
            if ($null -eq $img.service -or $null -eq $img.dockerfile) {
                throw "Each images[] entry must define 'service' and 'dockerfile'."
            }

            $service = [string]$img.service
            $dockerfileRel = [string]$img.dockerfile
            $target = Resolve-ImagePushRegistryTarget -PluginSettings $pluginSettings -ImageEntry $img -PluginDisplayName $PluginDisplayName -ServiceName $service
            $session = Ensure-ImagePushRegistryLogin -Target $target
            $registryTlsArgs = @($session.TlsArgs)

            $imgContextPath = $contextPath
            if ($img.PSObject.Properties.Name -contains 'contextPath' -and -not [string]::IsNullOrWhiteSpace([string]$img.contextPath)) {
                $imgContextPath = [System.IO.Path]::GetFullPath((Join-Path $scriptDir ([string]$img.contextPath)))
                if (-not (Test-Path $imgContextPath -PathType Container)) {
                    throw "Build context directory not found for image '$service': $imgContextPath"
                }
            }

            $dockerfilePath = [System.IO.Path]::GetFullPath((Join-Path $imgContextPath $dockerfileRel))
            if (-not (Test-Path $dockerfilePath -PathType Leaf)) {
                throw "Dockerfile not found: $dockerfilePath"
            }
            $baseName = Get-ContainerImageRepositoryBase -RegistryHost $target.RegistryHost `
                -RepositoryPath $repositoryPath `
                -Service $service

            $versionEnvFiles = @()
            if ($img.PSObject.Properties.Name -contains 'versionEnvFiles' -and $null -ne $img.versionEnvFiles) {
                foreach ($relativeEnvFile in @($img.versionEnvFiles)) {
                    if ([string]::IsNullOrWhiteSpace([string]$relativeEnvFile)) {
                        continue
                    }

                    $envFilePath = [System.IO.Path]::GetFullPath((Join-Path $imgContextPath ([string]$relativeEnvFile)))
                    if (-not (Test-Path -LiteralPath $envFilePath -PathType Leaf)) {
                        throw "Configured versionEnvFiles entry not found: $envFilePath"
                    }

                    $backupPath = "$envFilePath.repoutils.bak"
                    Copy-Item -LiteralPath $envFilePath -Destination $backupPath -Force
                    $versionEnvFiles += [pscustomobject]@{
                        FilePath   = $envFilePath
                        BackupPath = $backupPath
                    }
                }
            }

            try {
                foreach ($envFile in $versionEnvFiles) {
                    Write-Log -Level 'INFO' -Message "Temporarily setting VITE_APP_VERSION=$bareVersion in $($envFile.FilePath)"
                    Set-ContainerImageEnvVersionValue -FilePath $envFile.FilePath -Version $bareVersion
                }

                $primaryRef = "${baseName}:$($imageTags[0])"
                Write-Log -Level 'STEP' -Message "Building $primaryRef via $engineName ..."
                # BuildKit attestation flags are docker-only; podman rejects --provenance/--sbom.
                if ([string]$engine.Engine -eq 'docker') {
                    Invoke-ContainerEngine -Engine $engine build --provenance=false --sbom=false -t $primaryRef -f $dockerfilePath $imgContextPath
                }
                else {
                    Invoke-ContainerEngine -Engine $engine build -t $primaryRef -f $dockerfilePath $imgContextPath
                }
                if ($LASTEXITCODE -ne 0) {
                    throw "Container build failed for $primaryRef (exit code: $LASTEXITCODE)"
                }

                Write-Log -Level 'STEP' -Message "Pushing $primaryRef via $engineName ..."
                $pushPrimaryArgs = @('push', $primaryRef) + $registryTlsArgs
                Invoke-ContainerEngine -Engine $engine @pushPrimaryArgs
                if ($LASTEXITCODE -ne 0) {
                    throw "Container push failed for $primaryRef (exit code: $LASTEXITCODE)"
                }
                Add-ImageRef $primaryImageRefs $primaryRef
                Add-ImageRef $pushedImageRefs $primaryRef

                for ($ti = 1; $ti -lt $imageTags.Count; $ti++) {
                    $aliasRef = "${baseName}:$($imageTags[$ti])"
                    Write-Log -Level 'STEP' -Message "Tagging and pushing $aliasRef via $engineName ..."
                    Invoke-ContainerEngine -Engine $engine tag $primaryRef $aliasRef
                    if ($LASTEXITCODE -ne 0) {
                        throw "Container tag failed: $primaryRef -> $aliasRef (exit code: $LASTEXITCODE)"
                    }
                    $pushAliasArgs = @('push', $aliasRef) + $registryTlsArgs
                    Invoke-ContainerEngine -Engine $engine @pushAliasArgs
                    if ($LASTEXITCODE -ne 0) {
                        throw "Container push failed for $aliasRef (exit code: $LASTEXITCODE)"
                    }
                    Add-ImageRef $pushedImageRefs $aliasRef
                }

                if (Test-ContainerImageSignRequested -ImageEntry $img) {
                    Add-SignGroupRef -Target $target -Ref $primaryRef
                    $signedPrimaryByService[$service] = $primaryRef
                    $signedTargetByService[$service] = $target
                }
            }
            finally {
                foreach ($envFile in $versionEnvFiles) {
                    if (Test-Path -LiteralPath $envFile.BackupPath -PathType Leaf) {
                        Move-Item -LiteralPath $envFile.BackupPath -Destination $envFile.FilePath -Force
                    }
                }
                foreach ($envFile in $versionEnvFiles) {
                    if (Test-Path -LiteralPath $envFile.BackupPath -PathType Leaf) {
                        Remove-Item -LiteralPath $envFile.BackupPath -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        }

        foreach ($group in @($signGroups.Values)) {
            $groupTarget = $group.Target
            $cosignSplat = @{
                ImageRefs             = @($group.Refs)
                RegistryHost          = [string]$groupTarget.RegistryHost
                CatalogKey            = [string]$groupTarget.CatalogKey
                CatalogSlot           = $containerRegistrySecret
                CosignKeySlot         = $cosignKeySecret
                CosignKeyPasswordSlot = $cosignKeyPasswordSecret
                SharedSettings        = $shared
                Insecure              = [bool]$groupTarget.Insecure
            }
            Invoke-CosignSignImageRefs @cosignSplat
        }

        foreach ($serviceName in @($signedPrimaryByService.Keys)) {
            $ref = [string]$signedPrimaryByService[$serviceName]
            $digestTarget = $signedTargetByService[$serviceName]
            $repoPrefix = Get-ContainerImageRepositoryBase -RegistryHost $digestTarget.RegistryHost `
                -RepositoryPath $repositoryPath `
                -Service $serviceName
            Write-Log -Level 'STEP' -Message "Resolving RepoDigest for signed image $ref ..."
            $digest = Resolve-ContainerImageDigest -Engine $engine -ImageRef $ref -ExpectedRepositoryPrefix $repoPrefix
            $signedImageDigests[$serviceName] = $digest
            $signedImageRefs[$serviceName] = "${repoPrefix}@${digest}"
            Write-Log -Level 'OK' -Message "  $serviceName -> $digest"
        }
    }
    finally {
        foreach ($hostName in @($loggedInHosts)) {
            $null = Invoke-ContainerEngine -Engine $engine -IgnoreExitCode logout $hostName
        }
    }

    if (Get-Command Set-EngineFact -ErrorAction SilentlyContinue) {
        Set-EngineFact -Context $shared -Namespace 'container' -Name 'primaryImageRefs' -Value @($primaryImageRefs) -Overwrite Replace
        Set-EngineFact -Context $shared -Namespace 'container' -Name 'pushedImageRefs' -Value @($pushedImageRefs) -Overwrite Replace
        if ($signedImageDigests.Count -gt 0) {
            Set-EngineFact -Context $shared -Namespace 'container' -Name 'signedImageDigests' -Value $signedImageDigests -Overwrite Replace
            Set-EngineFact -Context $shared -Namespace 'container' -Name 'signedImageRefs' -Value $signedImageRefs -Overwrite Replace
        }
    }

    Write-Log -Level 'OK' -Message "  $PluginDisplayName completed."
    if (Get-Command Add-EnginePublishCompletion -ErrorAction SilentlyContinue) {
        Add-EnginePublishCompletion -Context $shared -Publisher $PluginDisplayName
    }
    else {
        $shared | Add-Member -NotePropertyName publishCompleted -NotePropertyValue $true -Force
    }
}

Export-ModuleMember -Function Invoke-ContainerImagePush, Get-ContainerImageRepositoryBase, Resolve-ImagePushRegistryTarget
