#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Assert-Throws {
    param([scriptblock]$Action, [string]$Message)
    $threw = $false
    try { $null = & $Action } catch { $threw = $true }
    Assert-True $threw $Message
}

$repository = Split-Path -Parent $PSScriptRoot
$temp = Join-Path ([IO.Path]::GetTempPath()) ("defender-kql-tests-" + [guid]::NewGuid())
$scripts = Join-Path $temp 'scripts'
$sources = Join-Path $temp 'rule-sources'
$rules = Join-Path $temp 'rules'
$schemas = Join-Path $temp 'schemas'
$generator = Join-Path $scripts 'New-DefenderRule.ps1'
$schema = Join-Path $schemas 'rule.schema.json'
$agentScript = Join-Path $scripts 'New-AgentRule.ps1'
$backtestModule = Join-Path $scripts 'DefenderBacktest.psm1'
$queryPath = Join-Path $sources 'new-detection.kql'
$metadataPath = Join-Path $sources 'new-detection.metadata.json'
$outputPath = Join-Path $rules 'new-detection.json'
$agentQuery = Join-Path $sources 'agent-detection.kql'
$agentMetadata = Join-Path $sources 'agent-detection.metadata.json'
$agentOutput = Join-Path $rules 'agent-detection.json'
$query = "DeviceProcessEvents`n| project Timestamp, DeviceId, ReportId, DeviceName"
$previousId = $env:DEFENDER_AGENT_RULE_ID
$previousQuery = $env:DEFENDER_AGENT_KQL

try {
    foreach ($directory in @($temp, $scripts, $sources, $rules, $schemas)) {
        $null = New-Item -ItemType Directory -Path $directory
    }
    Copy-Item -LiteralPath (Join-Path $repository 'scripts\New-DefenderRule.ps1') -Destination $generator
    Copy-Item -LiteralPath (Join-Path $repository 'scripts\New-AgentRule.ps1') -Destination $agentScript
    Copy-Item -LiteralPath (Join-Path $repository 'scripts\DefenderBacktest.psm1') -Destination $backtestModule
    Copy-Item -LiteralPath (Join-Path $repository 'schemas\rule.schema.json') -Destination $schema
    $metadata = Get-Content -LiteralPath (Join-Path $repository 'rules\office-encoded-powershell.json') -Raw |
        ConvertFrom-Json -AsHashtable
    $metadata.id = 'new-detection'
    $metadata.status = 'disabled'
    $metadata.Remove('queryCondition')
    $metadata.detectionAction.alertTemplate.tactics[0].techniques[0].technique = 'T1059'
    Set-Content -LiteralPath $queryPath -Value ($query + "`n") -NoNewline -Encoding utf8
    Set-Content -LiteralPath $metadataPath -Value (ConvertTo-Json $metadata -Depth 30) -Encoding utf8

    $preview = & $generator -Id 'new-detection'
    $candidate = ConvertFrom-Json -InputObject $preview -AsHashtable
    Assert-True ($candidate.queryCondition.queryText -ceq $query) 'Preview must preserve the KQL.'
    Assert-True (-not (Test-Path -LiteralPath $outputPath)) 'Preview must not write a rule.'
    & $generator -Id 'new-detection' -Write
    & $generator -Check
    Assert-True (Test-Path -LiteralPath $outputPath) 'Approved generation must write the rule.'
    Import-Module (Join-Path $repository 'scripts\DefenderRules.psm1') -Force
    $generatedRules = @(Read-DefenderRules -RulesPath $rules)
    Assert-True ($generatedRules.Count -eq 1 -and $generatedRules[0].queryCondition.queryText -ceq $query) 'Deployment validation must accept the generated rule.'
    Import-Module (Join-Path $repository 'scripts\DefenderBacktest.psm1') -Force
    $end = [datetimeoffset]'2026-12-25T12:00:00Z'
    $historicalQuery = New-HistoricalQuery -Query $generatedRules[0].queryCondition.queryText -Start $end.AddHours(-4) -End $end
    Assert-True ($historicalQuery.EndsWith('| summarize CandidateCount = count()')) 'Historical preflight must accept the generated query.'

    Set-Content -LiteralPath $outputPath -Value '{}' -Encoding utf8
    Assert-Throws { & $generator -Check } 'Edited output must fail the source consistency check.'
    & $generator -Id 'new-detection' -Write
    Set-Content -LiteralPath $queryPath -Value ($query + "`n| where FileName == 'x'") -Encoding utf8
    Assert-Throws { & $generator -Check } 'Changed KQL must invalidate the generated rule.'
    Set-Content -LiteralPath $queryPath -Value $query -NoNewline -Encoding utf8

    $metadata.id = 'wrong-id'
    Set-Content -LiteralPath $metadataPath -Value (ConvertTo-Json $metadata -Depth 30) -Encoding utf8
    Assert-Throws { & $generator -Id 'new-detection' } 'Metadata IDs must match their source filename.'
    $metadata.id = 'new-detection'
    $metadata.queryCondition = @{ queryText = 'different query' }
    Set-Content -LiteralPath $metadataPath -Value (ConvertTo-Json $metadata -Depth 30) -Encoding utf8
    Assert-Throws { & $generator -Id 'new-detection' } 'Metadata must not override the KQL.'
    $metadata.Remove('queryCondition')
    $metadata.detectionAction.alertTemplate.tactics[0].techniques[0].technique = 'T1059.001'
    Set-Content -LiteralPath $metadataPath -Value (ConvertTo-Json $metadata -Depth 30) -Encoding utf8
    Assert-Throws { & $generator -Id 'new-detection' } 'Subtechniques must not be sent as parent technique IDs.'
    $metadata.detectionAction.alertTemplate.tactics[0].techniques[0].technique = 'T1059'
    $metadata.status = 'invalid'
    Set-Content -LiteralPath $metadataPath -Value (ConvertTo-Json $metadata -Depth 30) -Encoding utf8
    Assert-Throws { & $generator -Write -Id 'new-detection' } 'Invalid metadata must fail schema validation.'
    Assert-True ((ConvertFrom-Json (Get-Content $outputPath -Raw) -AsHashtable).status -ceq 'disabled') 'Invalid generation must not overwrite the rule.'

    Remove-Item -LiteralPath $metadataPath
    Assert-Throws { & $generator -Check } 'Unpaired KQL must fail validation.'
    Remove-Item -LiteralPath $queryPath
    Set-Content -LiteralPath $metadataPath -Value '{}' -Encoding utf8
    Assert-Throws { & $generator -Check } 'Unpaired metadata must fail validation.'
    Assert-Throws { & $generator -Id '..\escape' } 'Rule IDs must not escape the source directory.'

    $metadata.id = 'agent-detection'
    $metadata.status = 'disabled'
    Set-Content -LiteralPath $agentMetadata -Value (ConvertTo-Json $metadata -Depth 30) -Encoding utf8
    $env:DEFENDER_AGENT_RULE_ID = 'agent-detection'
    $env:DEFENDER_AGENT_KQL = $query
    & $agentScript
    $agentRule = ConvertFrom-Json (Get-Content -LiteralPath $agentOutput -Raw) -AsHashtable
    Assert-True ($agentRule.status -ceq 'disabled' -and $agentRule.queryCondition.queryText -ceq $query) 'Agent output must be disabled and preserve submitted KQL.'
    Assert-Throws { & $agentScript } 'The agent must not overwrite an existing rule.'
    Remove-Item -LiteralPath $agentQuery, $agentOutput
    $env:DEFENDER_AGENT_KQL = 'DeviceProcessEvents | take 1'
    Assert-Throws { & $agentScript } 'Unsupported historical queries must fail before creating output.'
    Assert-True (-not (Test-Path -LiteralPath $agentQuery)) 'Unsupported KQL must not create source files.'
    $env:DEFENDER_AGENT_KQL = $query
    $metadata.status = 'enabled'
    Set-Content -LiteralPath $agentMetadata -Value (ConvertTo-Json $metadata -Depth 30) -Encoding utf8
    Assert-Throws { & $agentScript } 'Agent-created rules must not be enabled.'
    $metadata.status = 'disabled'
    $metadata.detectionAction.alertTemplate.severity = 'invalid'
    Set-Content -LiteralPath $agentMetadata -Value (ConvertTo-Json $metadata -Depth 30) -Encoding utf8
    Assert-Throws { & $agentScript } 'Invalid generated metadata must fail.'
    Assert-True (-not (Test-Path -LiteralPath $agentQuery) -and -not (Test-Path -LiteralPath $agentOutput)) 'Generation failure must remove the new KQL source.'
    $env:DEFENDER_AGENT_RULE_ID = '..\escape'
    Assert-Throws { & $agentScript } 'Agent rule IDs must not escape the source directory.'
    Write-Host 'KQL rule generation tests passed.'
} finally {
    $env:DEFENDER_AGENT_RULE_ID = $previousId
    $env:DEFENDER_AGENT_KQL = $previousQuery
    foreach ($path in @($queryPath, $metadataPath, $outputPath, $agentQuery, $agentMetadata, $agentOutput, $agentScript, $backtestModule, $generator, $schema)) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    }
    foreach ($directory in @($sources, $rules, $scripts, $schemas, $temp)) {
        if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory }
    }
}
