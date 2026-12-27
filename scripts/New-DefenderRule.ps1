#Requires -Version 7.4
[CmdletBinding(DefaultParameterSetName = 'Preview')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Preview')]
    [Parameter(Mandatory, ParameterSetName = 'Write')]
    [ValidatePattern('^[a-z0-9][a-z0-9-]{0,99}$')]
    [string]$Id,

    [Parameter(Mandatory, ParameterSetName = 'Write')]
    [switch]$Write,

    [Parameter(Mandatory, ParameterSetName = 'Check')]
    [switch]$Check
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$sources = Join-Path $root 'rule-sources'
$rules = Join-Path $root 'rules'
$schema = Join-Path $root 'schemas\rule.schema.json'

function Assert-RegularFile {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path
    if ($item.PSIsContainer -or $item.LinkType -or $item.Length -gt 1MB) {
        throw 'Source and generated rule files must be regular files smaller than 1 MB.'
    }
}

function New-RuleJson {
    param([string]$RuleId)

    $queryPath = Join-Path $sources "$RuleId.kql"
    $metadataPath = Join-Path $sources "$RuleId.metadata.json"
    Assert-RegularFile $queryPath
    Assert-RegularFile $metadataPath

    $query = (Get-Content -LiteralPath $queryPath -Raw -Encoding utf8) -replace "`r`n?", "`n"
    $query = $query.TrimEnd([char[]]"`r`n")
    if ([string]::IsNullOrWhiteSpace($query)) { throw 'KQL must not be empty.' }

    $metadata = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $metadataPath -Raw -Encoding utf8) -AsHashtable
    if ($metadata -isnot [System.Collections.IDictionary] -or
        -not $metadata.Contains('id') -or $metadata.id -cne $RuleId -or
        $metadata.Contains('queryCondition')) {
        throw 'Metadata must contain the matching id and must not contain queryCondition.'
    }
    $rule = [ordered]@{}
    foreach ($key in $metadata.Keys) { $rule[$key] = $metadata[$key] }
    $rule['queryCondition'] = [ordered]@{ queryText = $query }
    $json = ConvertTo-Json -InputObject $rule -Depth 30
    if (-not (Test-Json -Json $json -SchemaFile $schema -ErrorAction Stop)) {
        throw 'Generated rule failed JSON schema validation.'
    }
    foreach ($tactic in $rule.detectionAction.alertTemplate.tactics) {
        foreach ($technique in $tactic.techniques) {
            if ($technique.technique -cnotmatch '^T[0-9]{4}$') {
                throw 'KQL-authored rules must use parent MITRE technique IDs.'
            }
        }
    }
    return ($json -replace "`r`n?", "`n")
}

if ($Check) {
    if (-not (Test-Path -LiteralPath $sources)) {
        Write-Host 'No KQL source pairs found.'
        return
    }
    $sourceDirectory = Get-Item -LiteralPath $sources
    if (-not $sourceDirectory.PSIsContainer -or $sourceDirectory.LinkType) {
        throw 'The rule-sources directory must be a regular directory.'
    }
    $rulesDirectory = Get-Item -LiteralPath $rules
    if (-not $rulesDirectory.PSIsContainer -or $rulesDirectory.LinkType) {
        throw 'The rules directory must be a regular directory.'
    }
    $ids = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($file in @(Get-ChildItem -LiteralPath $sources -File)) {
        if ($file.Name -cmatch '^([a-z0-9][a-z0-9-]{0,99})\.(kql|metadata\.json)$') {
            $null = $ids.Add($Matches[1])
        } elseif ($file.Name -imatch '\.(kql|metadata\.json)$') {
            throw 'Invalid KQL source or metadata filename.'
        }
    }
    foreach ($ruleId in $ids) {
        $json = New-RuleJson $ruleId
        $outputPath = Join-Path $rules "$ruleId.json"
        Assert-RegularFile $outputPath
        $actual = (Get-Content -LiteralPath $outputPath -Raw -Encoding utf8) -replace "`r`n?", "`n"
        if ($actual.TrimEnd([char[]]"`r`n") -cne $json) {
            throw "Generated JSON for '$ruleId' does not match its KQL and metadata sources."
        }
    }
    Write-Host "Verified $($ids.Count) KQL-authored rule(s)."
    return
}

$sourceDirectory = Get-Item -LiteralPath $sources
if (-not $sourceDirectory.PSIsContainer -or $sourceDirectory.LinkType) {
    throw 'The rule-sources directory must be a regular directory.'
}
$json = New-RuleJson $Id
if (-not $Write) {
    Write-Output $json
    return
}
$rulesDirectory = Get-Item -LiteralPath $rules
if (-not $rulesDirectory.PSIsContainer -or $rulesDirectory.LinkType) {
    throw 'The rules directory must be a regular directory.'
}
$outputPath = Join-Path $rules "$Id.json"
if (Test-Path -LiteralPath $outputPath) { Assert-RegularFile $outputPath }
Set-Content -LiteralPath $outputPath -Value ($json + "`n") -NoNewline -Encoding utf8
Write-Host "Generated $Id.json. Review it in a pull request before deployment."
