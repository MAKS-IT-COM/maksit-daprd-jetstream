#requires -Version 7.0
#requires -PSEdition Core

<#
.SYNOPSIS
    Shared Cosign signing and signed-image digest helpers for ImagePush / HelmPush.
#>

function Test-ContainerImageSignRequested {
    param(
        [Parameter(Mandatory = $true)]
        $ImageEntry
    )

    if ($null -eq $ImageEntry) {
        return $false
    }

    if ($ImageEntry.PSObject.Properties.Name -notcontains 'sign' -or $null -eq $ImageEntry.sign) {
        return $false
    }

    return [bool]$ImageEntry.sign
}

function New-CosignPrivateKeyTempFile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$TempDirectory,

        [Parameter(Mandatory = $true)]
        [string]$CosignKeySlot,

        [Parameter(Mandatory = $false)]
        [psobject]$SharedSettings
    )

    $raw = Get-RepoUtilsSecretSlot -Name $CosignKeySlot -Settings $SharedSettings
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw "RepoUtilsSecrets slot '$CosignKeySlot' is not set."
    }

    try {
        $pemBytes = [Convert]::FromBase64String($raw.Trim())
        $pemText = [Text.Encoding]::UTF8.GetString($pemBytes)
    }
    catch {
        throw "Failed to decode '$CosignKeySlot' as Base64 (expected base64(PEM private key)): $($_.Exception.Message)"
    }

    if ($pemText -notmatch 'BEGIN .+ PRIVATE KEY') {
        throw "CosignKey slot '$CosignKeySlot' did not decode to a PEM private key."
    }

    if (-not (Test-Path -LiteralPath $TempDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $TempDirectory -Force | Out-Null
    }

    $keyPath = Join-Path $TempDirectory ("cosign-key-{0}.key" -f [guid]::NewGuid().ToString('N'))
    Set-Content -LiteralPath $keyPath -Value $pemText -Encoding utf8NoBOM
    return $keyPath
}

function Invoke-CosignSignImageRefs {
    <#
    .SYNOPSIS
        Key-based cosign sign for one or more image refs (typically primary tags after ImagePush).
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$ImageRefs,

        [Parameter(Mandatory = $true)]
        [string]$RegistryHost,

        [Parameter(Mandatory = $true)]
        [string]$CatalogKey,

        [Parameter(Mandatory = $true)]
        [string]$CatalogSlot,

        [Parameter(Mandatory = $true)]
        [string]$CosignKeySlot,

        [Parameter(Mandatory = $false)]
        [string]$CosignKeyPasswordSlot,

        [Parameter(Mandatory = $false)]
        [psobject]$SharedSettings,

        [switch]$Insecure,

        [switch]$DryRun
    )

    Import-PluginDependency -ModuleName 'Logging' -RequiredCommand 'Write-Log'
    Import-PluginDependency -ModuleName 'ScriptConfig' -RequiredCommand 'Assert-Command'

    $normalized = @($ImageRefs | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim() } | Select-Object -Unique)
    if ($normalized.Count -eq 0) {
        return
    }

    if ($DryRun) {
        foreach ($ref in $normalized) {
            Write-Log -Level 'INFO' -Message "Dry run: would cosign sign $ref"
        }
        return
    }

    Assert-Command cosign

    $creds = Get-RegistryCredentialsFromRuntime -Key $CatalogKey -Slot $CatalogSlot -SharedSettings $SharedSettings

    $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('repoutils-cosign-' + [guid]::NewGuid().ToString('N'))
    $keyPath = $null
    $previousCosignPassword = [Environment]::GetEnvironmentVariable('COSIGN_PASSWORD')
    $setCosignPassword = $false
    $loggedIn = $false

    try {
        $keyPath = New-CosignPrivateKeyTempFile -TempDirectory $tempRoot -CosignKeySlot $CosignKeySlot -SharedSettings $SharedSettings

        $keyPassword = $null
        if (-not [string]::IsNullOrWhiteSpace($CosignKeyPasswordSlot)) {
            $keyPassword = Get-RepoUtilsSecretSlot -Name $CosignKeyPasswordSlot -Settings $SharedSettings -AllowMissing
        }
        if (-not [string]::IsNullOrWhiteSpace($keyPassword)) {
            [Environment]::SetEnvironmentVariable('COSIGN_PASSWORD', $keyPassword)
            $setCosignPassword = $true
        }
        else {
            [Environment]::SetEnvironmentVariable('COSIGN_PASSWORD', '')
            $setCosignPassword = $true
        }

        Write-Log -Level 'STEP' -Message "Cosign login to $RegistryHost ..."
        $loginOut = $creds.Password | & cosign login $RegistryHost -u $creds.User --password-stdin 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "cosign login failed for ${RegistryHost}: $loginOut"
        }
        $loggedIn = $true

        foreach ($ref in $normalized) {
            Write-Log -Level 'STEP' -Message "Signing $ref with cosign (key-based) ..."
            $signArgs = @('sign', '--yes', '--key', $keyPath)
            if ($Insecure) {
                $signArgs += '--allow-insecure-registry'
            }
            $signArgs += $ref
            $signOut = & cosign @signArgs 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "cosign sign failed for ${ref}: $signOut"
            }
            Write-Log -Level 'OK' -Message "  Signed $ref"
        }
    }
    finally {
        if ($setCosignPassword) {
            if ($null -eq $previousCosignPassword) {
                [Environment]::SetEnvironmentVariable('COSIGN_PASSWORD', $null)
            }
            else {
                [Environment]::SetEnvironmentVariable('COSIGN_PASSWORD', $previousCosignPassword)
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($keyPath) -and (Test-Path -LiteralPath $keyPath -PathType Leaf)) {
            Remove-Item -LiteralPath $keyPath -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $tempRoot -PathType Container) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }

        if ($loggedIn) {
            & cosign logout $RegistryHost 2>&1 | Out-Null
        }
    }
}

function Resolve-ContainerImageDigest {
    <#
    .SYNOPSIS
        Resolves the registry RepoDigest for an image ref, matching ExpectedRepositoryPrefix.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Engine,

        [Parameter(Mandatory = $true)]
        [string]$ImageRef,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedRepositoryPrefix
    )

    Import-PluginDependency -ModuleName 'ExternalCommandSupport' -RequiredCommand 'Invoke-ExternalCommand'

    $prefix = $ExpectedRepositoryPrefix.Trim().TrimEnd('/')
    $format = '{{range .RepoDigests}}{{println .}}{{end}}'
    $output = Invoke-ExternalCommand -Name $Engine.Executable -ArgumentList @('image', 'inspect', '--format', $format, $ImageRef) -MergeErrorOutput -ThrowOnError:$false
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to inspect image '$ImageRef' for RepoDigests (exit code: $LASTEXITCODE): $($output -join ' ')"
    }

    $lines = @(
        $output |
            ForEach-Object {
                if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.ToString() } else { [string]$_ }
            } |
            ForEach-Object { $_.Trim() } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )

    $matched = @($lines | Where-Object {
            ($_ -like "$prefix@sha256:*") -or ($_ -like "$prefix@SHA256:*")
        })

    if ($matched.Count -eq 0) {
        throw "No RepoDigest matching '$prefix@sha256:…' for image '$ImageRef'. Inspect returned: $($lines -join '; ')"
    }

    $digestPart = ($matched[0] -split '@', 2)[1]
    if ($digestPart -notmatch '^(?i)sha256:[0-9a-f]{64}$') {
        throw "Unexpected digest format from RepoDigest '$($matched[0])'."
    }

    return $digestPart.ToLowerInvariant()
}

function Expand-ImageDigestPlaceholders {
    <#
    .SYNOPSIS
        Replaces chart-template placeholders: {chartVersion}, {imageDigest}, {imageDigest:svc}, {imageRef}, {imageRef:svc}.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Content,

        [Parameter(Mandatory = $false)]
        [hashtable]$SignedImageDigests = @{},

        [Parameter(Mandatory = $false)]
        [hashtable]$SignedImageRefs = @{},

        [Parameter(Mandatory = $false)]
        [string]$ChartVersion
    )

    $result = $Content
    $unresolved = [System.Collections.Generic.List[string]]::new()

    if ($result.Contains('{chartVersion}')) {
        if ([string]::IsNullOrWhiteSpace($ChartVersion)) {
            [void]$unresolved.Add('{chartVersion}')
        }
        else {
            $result = $result.Replace('{chartVersion}', $ChartVersion)
        }
    }

    $result = [regex]::Replace($result, '\{imageDigest:([A-Za-z0-9._-]+)\}', {
            param($m)
            $service = $m.Groups[1].Value
            if ($SignedImageDigests.ContainsKey($service) -and -not [string]::IsNullOrWhiteSpace([string]$SignedImageDigests[$service])) {
                return [string]$SignedImageDigests[$service]
            }
            [void]$unresolved.Add($m.Value)
            return $m.Value
        })

    $result = [regex]::Replace($result, '\{imageRef:([A-Za-z0-9._-]+)\}', {
            param($m)
            $service = $m.Groups[1].Value
            if ($SignedImageRefs.ContainsKey($service) -and -not [string]::IsNullOrWhiteSpace([string]$SignedImageRefs[$service])) {
                return [string]$SignedImageRefs[$service]
            }
            [void]$unresolved.Add($m.Value)
            return $m.Value
        })

    if ($result.Contains('{imageDigest}')) {
        $keys = @($SignedImageDigests.Keys)
        if ($keys.Count -eq 0) {
            [void]$unresolved.Add('{imageDigest}')
        }
        elseif ($keys.Count -gt 1) {
            throw "Placeholder '{imageDigest}' is ambiguous with multiple signed services ($($keys -join ', ')). Use '{imageDigest:service}'."
        }
        else {
            $result = $result.Replace('{imageDigest}', [string]$SignedImageDigests[$keys[0]])
        }
    }

    if ($result.Contains('{imageRef}')) {
        $keys = @($SignedImageRefs.Keys)
        if ($keys.Count -eq 0) {
            [void]$unresolved.Add('{imageRef}')
        }
        elseif ($keys.Count -gt 1) {
            throw "Placeholder '{imageRef}' is ambiguous with multiple signed services ($($keys -join ', ')). Use '{imageRef:service}'."
        }
        else {
            $result = $result.Replace('{imageRef}', [string]$SignedImageRefs[$keys[0]])
        }
    }

    foreach ($m in [regex]::Matches($result, '\{(?:chartVersion|image(?:Digest|Ref)(?::[A-Za-z0-9._-]+)?)\}')) {
        if (-not $unresolved.Contains($m.Value)) {
            [void]$unresolved.Add($m.Value)
        }
    }

    return [pscustomobject]@{
        Content    = $result
        Unresolved = @($unresolved | Select-Object -Unique)
        Changed    = ($result -ne $Content)
    }
}

function Set-HelmChartImageDigestPlaceholders {
    <#
    .SYNOPSIS
        Temporarily patches chart values (backup → substitute placeholders → caller packages → restore).
        Same pattern as Chart.yaml version/appVersion in HelmPush.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ChartDirectory,

        [Parameter(Mandatory = $true)]
        [string[]]$ValuesFiles,

        [Parameter(Mandatory = $false)]
        [hashtable]$SignedImageDigests = @{},

        [Parameter(Mandatory = $false)]
        [hashtable]$SignedImageRefs = @{},

        [Parameter(Mandatory = $false)]
        [string]$ChartVersion
    )

    Import-PluginDependency -ModuleName 'Logging' -RequiredCommand 'Write-Log'

    $backups = New-Object System.Collections.Generic.List[object]
    $anyPlaceholderPattern = '\{(?:chartVersion|image(?:Digest|Ref)(?::[A-Za-z0-9._-]+)?)\}'

    try {
        foreach ($relative in @($ValuesFiles)) {
            if ([string]::IsNullOrWhiteSpace($relative)) { continue }
            $path = [System.IO.Path]::GetFullPath((Join-Path $ChartDirectory $relative.Trim()))
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                throw "Helm digest values file not found: $path"
            }

            $original = Get-Content -LiteralPath $path -Raw
            if ($original -notmatch $anyPlaceholderPattern) {
                continue
            }

            $expanded = Expand-ImageDigestPlaceholders -Content $original `
                -SignedImageDigests $SignedImageDigests `
                -SignedImageRefs $SignedImageRefs `
                -ChartVersion $ChartVersion

            if ($expanded.Unresolved.Count -gt 0) {
                throw "Unresolved chart placeholders in '${relative}': $($expanded.Unresolved -join ', '). Use release version and/or ImagePush with matching images[].sign / service names first."
            }

            $backupPath = "$path.repoutils-digest.bak"
            Copy-Item -LiteralPath $path -Destination $backupPath -Force
            $backups.Add([pscustomobject]@{ FilePath = $path; BackupPath = $backupPath })

            Set-Content -LiteralPath $path -Value $expanded.Content -Encoding utf8
            Write-Log -Level 'STEP' -Message "Baked release placeholders into chart values (temporary): $relative"
        }
    }
    catch {
        foreach ($b in $backups) {
            if (Test-Path -LiteralPath $b.BackupPath -PathType Leaf) {
                Move-Item -LiteralPath $b.BackupPath -Destination $b.FilePath -Force
            }
        }
        throw
    }

    return [object[]]@($backups.ToArray())
}

function Restore-HelmChartImageDigestBackups {
    param(
        [Parameter(Mandatory = $false)]
        [object[]]$Backups
    )

    foreach ($b in @($Backups)) {
        if ($null -eq $b) { continue }
        if (Test-Path -LiteralPath $b.BackupPath -PathType Leaf) {
            Move-Item -LiteralPath $b.BackupPath -Destination $b.FilePath -Force
        }
    }
}

Export-ModuleMember -Function `
    Test-ContainerImageSignRequested, `
    New-CosignPrivateKeyTempFile, `
    Invoke-CosignSignImageRefs, `
    Resolve-ContainerImageDigest, `
    Expand-ImageDigestPlaceholders, `
    Set-HelmChartImageDigestPlaceholders, `
    Restore-HelmChartImageDigestBackups
