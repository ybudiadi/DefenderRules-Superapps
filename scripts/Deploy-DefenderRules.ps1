#Requires -Version 7.4
[CmdletBinding()]
param(
    [string]$RulesPath = (Join-Path $PSScriptRoot '..\rules'),
    [switch]$ValidateOnly,
    [switch]$Plan
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DefenderRules.psm1') -Force
$rules = @(Read-DefenderRules -RulesPath $RulesPath)
if ($ValidateOnly) {
    Write-Host "Validated $($rules.Count) rule(s). KQL execution requires tenant validation."
    return
}
$token = & az account get-access-token --resource 'https://graph.microsoft.com' --query accessToken --output tsv --only-show-errors 2>$null
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
    throw 'Unable to obtain a Graph token. Authenticate with Azure CLI first.'
}
if ($env:GITHUB_ACTIONS -eq 'true') { Write-Host "::add-mask::$token" }
try { Publish-DefenderRules -Rules $rules -Token $token -Plan:$Plan }
finally { $token = $null }
