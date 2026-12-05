#requires -Version 7.0
#requires -PSEdition Core

function Get-PluginOrchestrator {
    $raw = [Environment]::GetEnvironmentVariable('MAKSIT_ORCHESTRATOR')
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return $null
    }

    switch ($raw.Trim().ToLowerInvariant()) {
        'compose' { return 'Compose' }
        'kubernetes' { return 'Kubernetes' }
        'k8s' { return 'Kubernetes' }
        default { return $raw.Trim() }
    }
}

function Get-MaksitOrchestrator {
    Get-PluginOrchestrator
}

function Test-ExtensionPluginCompatibility {
    param(
        [Parameter(Mandatory = $true)]
        $Plugin,

        [Parameter(Mandatory = $true)]
        [string]$EngineDirectory,

        [Parameter(Mandatory = $false)]
        [bool]$WriteLogs = $true
    )

    $orchestrator = Get-PluginOrchestrator
    if ([string]::IsNullOrWhiteSpace($orchestrator)) {
        return $true
    }

    $allowed = @()
    if ($Plugin.PSObject.Properties.Name -contains 'orchestrators' -and $Plugin.orchestrators) {
        $allowed = @($Plugin.orchestrators | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    else {
        $metadata = Get-PluginMetadataObject -Plugin $Plugin -EngineDirectory $EngineDirectory
        if ($null -ne $metadata -and $metadata.PSObject.Properties.Name -contains 'orchestrators' -and $metadata.orchestrators) {
            $allowed = @($metadata.orchestrators | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        }
    }

    if ($allowed.Count -eq 0 -or $orchestrator -in $allowed) {
        return $true
    }

    if ($WriteLogs) {
        Write-Log -Level 'INFO' -Message "Skipping plugin '$($Plugin.name)' (requires orchestrator in: $($allowed -join ', '); active: $orchestrator)."
    }

    return $false
}

Export-ModuleMember -Function Get-PluginOrchestrator, Get-MaksitOrchestrator, Test-ExtensionPluginCompatibility
