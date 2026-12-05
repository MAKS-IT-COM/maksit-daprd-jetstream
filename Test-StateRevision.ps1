#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [uri]$FirstSidecar,
    [Parameter(Mandatory)] [uri]$SecondSidecar,
    [Parameter(Mandatory)] [string]$Store
)

$ErrorActionPreference = 'Stop'
$key = 'revision-test-' + [guid]::NewGuid().ToString('N')
$first = [uri]::new($FirstSidecar, "/v1.0/state/$Store").AbsoluteUri
$second = [uri]::new($SecondSidecar, "/v1.0/state/$Store").AbsoluteUri

function Save-Record($Value, $Metadata = @{}, $Etag) {
    $record = @{ key = $key; value = $Value; metadata = $Metadata }
    if ($Etag) {
        $record.etag = $Etag
        $record.options = @{ concurrency = 'first-write' }
    }
    $body = ConvertTo-Json -InputObject @($record) -Depth 4 -Compress
    Invoke-WebRequest $first -Method Post -ContentType application/json -Body $body -SkipHttpErrorCheck
}

try {
    if ((Save-Record 'original').StatusCode -ne 204) { throw 'Initial write failed.' }
    $original = Invoke-WebRequest "$second/$key"
    $rev = $original.Headers.ETag | Select-Object -First 1
    if (!$rev) { throw 'Missing cross-sidecar ETag.' }
    if ((Save-Record 'replacement' @{} $rev).StatusCode -ne 204) { throw 'Conditional update failed.' }
    $staleDelete = Invoke-WebRequest "$second/${key}?concurrency=first-write" -Method Delete -SkipHeaderValidation -Headers @{ 'If-Match' = $rev } -SkipHttpErrorCheck
    if ($staleDelete.StatusCode -ne 409) { throw "Expected stale delete conflict, received $($staleDelete.StatusCode)." }
    $current = Invoke-WebRequest "$second/$key"
    if (($current.Content | ConvertFrom-Json) -ne 'replacement') { throw 'Stale operation changed the replacement.' }

    if ((Save-Record 'short' @{ ttlInSeconds = '1' }).StatusCode -ne 204) { throw 'TTL write failed.' }
    $ttlRecord = Invoke-WebRequest "$second/$key"
    $ttlRev = $ttlRecord.Headers.ETag | Select-Object -First 1
    if (($ttlRecord.Content | ConvertFrom-Json) -ne 'short' -or !$ttlRev) { throw 'TTL round trip failed.' }
    Start-Sleep -Milliseconds 1500
    if ((Invoke-WebRequest "$second/$key").StatusCode -ne 204) { throw 'Expired record is still readable.' }
    if ((Save-Record 'stale' @{} $ttlRev).StatusCode -ne 409) { throw 'Expired revision could be reused.' }

    if ((Save-Record 'short' @{ ttlInSeconds = '1' }).StatusCode -ne 204) { throw 'Second TTL write failed.' }
    $renewRev = (Invoke-WebRequest "$second/$key").Headers.ETag | Select-Object -First 1
    if ((Save-Record 'renewed' @{} $renewRev).StatusCode -ne 204) { throw 'Renewal failed.' }
    Start-Sleep -Milliseconds 1500
    if (((Invoke-WebRequest "$second/$key").Content | ConvertFrom-Json) -ne 'renewed') { throw 'Earlier TTL removed the renewed value.' }

    Write-Host 'Cross-sidecar ETags, stale delete, renewal and expiry checks passed.'
}
finally {
    Invoke-WebRequest "$first/$key" -Method Delete | Out-Null
}
