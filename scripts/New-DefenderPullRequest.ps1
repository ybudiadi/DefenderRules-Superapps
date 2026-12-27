#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Title,
    [Parameter(Mandatory)][string]$Body,
    [switch]$ConfirmCoverage
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DefenderBacktest.psm1') -Force
New-CheckedPullRequest -Title $Title -Body $Body -ConfirmCoverage:$ConfirmCoverage
