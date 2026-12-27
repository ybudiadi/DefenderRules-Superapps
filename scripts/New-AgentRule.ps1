#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$id = $env:DEFENDER_AGENT_RULE_ID
$query = $env:DEFENDER_AGENT_KQL
if ([string]::IsNullOrWhiteSpace($id) -or $id -cnotmatch '^[a-z0-9][a-z0-9-]{0,99}$') {
    throw 'The rule ID must contain only lowercase letters, digits, and hyphens.'
}
if ([string]::IsNullOrWhiteSpace($query) -or $query.Length -gt 100000) {
    throw 'The submitted KQL must contain between 1 and 100000 characters.'
}

$root = Split-Path -Parent $PSScriptRoot
$sources = Join-Path $root 'rule-sources'
$rules = Join-Path $root 'rules'
$sourceDirectory = Get-Item -LiteralPath $sources
if (-not $sourceDirectory.PSIsContainer -or $sourceDirectory.LinkType) {
    throw 'The rule-sources directory must be a regular directory.'
}
$queryPath = Join-Path $sources "$id.kql"
$metadataPath = Join-Path $sources "$id.metadata.json"
$outputPath = Join-Path $rules "$id.json"
if ((Test-Path -LiteralPath $queryPath) -or (Test-Path -LiteralPath $outputPath)) {
    throw 'The submitted ID already has a KQL source or generated rule.'
}
$metadataFile = Get-Item -LiteralPath $metadataPath
if ($metadataFile.PSIsContainer -or $metadataFile.LinkType -or $metadataFile.Length -gt 1MB) {
    throw 'Metadata must be a regular file smaller than 1 MB.'
}
$metadata = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $metadataPath -Raw -Encoding utf8) -AsHashtable
if ($metadata -isnot [System.Collections.IDictionary] -or
    -not $metadata.Contains('status') -or $metadata.status -cne 'disabled') {
    throw 'Agent-created rules must initially be disabled.'
}

Import-Module (Join-Path $PSScriptRoot 'DefenderBacktest.psm1') -Force
$end = [datetimeoffset]::UtcNow
$null = New-HistoricalQuery -Query $query -Start $end.AddHours(-4) -End $end

try {
    Set-Content -LiteralPath $queryPath -Value $query -NoNewline -Encoding utf8
    & (Join-Path $PSScriptRoot 'New-DefenderRule.ps1') -Id $id -Write
} catch {
    if (Test-Path -LiteralPath $queryPath) { Remove-Item -LiteralPath $queryPath }
    throw
}
