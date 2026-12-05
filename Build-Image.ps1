#Requires -Version 7.0
[CmdletBinding()]
param(
    [string]$Image = "cr.maks-it.com/library/daprd:1.18.4-js-autocreate-r2",
    [switch]$Push
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

$version = (Get-Content (Join-Path $PSScriptRoot 'VERSION') -Raw).Trim()
if ([string]::IsNullOrWhiteSpace($Image) -or $Image -eq "cr.maks-it.com/library/daprd:1.18.4-js-autocreate-r2") {
    $Image = "cr.maks-it.com/library/daprd:$version"
}

Write-Host "Building $Image (JetStream create-if-absent daprd)..."
docker build --load -t $Image -f (Join-Path $PSScriptRoot 'src\Dockerfile') (Join-Path $PSScriptRoot 'src')
if ($LASTEXITCODE -ne 0) { throw "daprd image build failed ($LASTEXITCODE)" }

if ($Push) {
    Write-Host "Pushing $Image ..."
    docker push $Image
    if ($LASTEXITCODE -ne 0) { throw "daprd image push failed ($LASTEXITCODE)" }
}

Write-Host "Done. Point Dapr sidecars at this image (see README.md)."
