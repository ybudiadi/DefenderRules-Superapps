#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Read-DefenderRules {
    param([Parameter(Mandatory)][string]$RulesPath)
    $root = (Resolve-Path -LiteralPath $RulesPath).Path
    $files = @(Get-ChildItem -LiteralPath $root -Filter '*.json' -File | Sort-Object Name)
    if ($files.Count -eq 0) { throw 'No rule JSON files found.' }
    $schema = Join-Path $PSScriptRoot '..\schemas\rule.schema.json'
    $ids = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $files) {
        if ($file.Length -gt 1MB -or $file.LinkType) { throw 'Rule files must be regular files smaller than 1 MB.' }
        $json = Get-Content -LiteralPath $file.FullName -Raw
        try { $valid = Test-Json -Json $json -SchemaFile $schema -ErrorAction Stop }
        catch { throw "Rule '$($file.Name)' failed JSON schema validation." }
        if (-not $valid) { throw "Rule '$($file.Name)' failed JSON schema validation." }
        $rule = ConvertFrom-Json -InputObject $json -AsHashtable
        if (-not $ids.Add($rule.id)) { throw "Duplicate rule ID '$($rule.id)'." }
        if ([string]::IsNullOrWhiteSpace($rule.displayName) -or
            [string]::IsNullOrWhiteSpace($rule.queryCondition.queryText)) {
            throw "Rule '$($rule.id)' contains an empty name or query."
        }
        $rule
    }
}

function Invoke-DefenderGraph {
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PATCH')][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$Token,
        [hashtable]$Body,
        [switch]$AllowNotFound
    )
    $target = [uri]$Uri
    if ($target.Scheme -ne 'https' -or $target.Host -ne 'graph.microsoft.com' -or
        -not $target.AbsolutePath.StartsWith('/v1.0/security/rules/detectionRules')) {
        throw 'Unsupported Graph endpoint.'
    }
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        $parameters = @{
            Uri = $Uri; Method = $Method; Headers = @{ Authorization = "Bearer $Token" }
            ContentType = 'application/json'; TimeoutSec = 120
            MaximumRedirection = 0; SkipHttpErrorCheck = $true
        }
        if ($null -ne $Body) { $parameters.Body = ConvertTo-Json -InputObject $Body -Depth 30 -Compress }
        try { $response = Invoke-WebRequest @parameters }
        catch { throw "Graph $Method transport failure; inspect service health before retrying." }
        $status = [int]$response.StatusCode
        if ($status -eq 404 -and $AllowNotFound) { return $null }
        if ($status -ge 200 -and $status -lt 300) {
            if ([string]::IsNullOrWhiteSpace($response.Content)) { return $null }
            return ConvertFrom-Json -InputObject $response.Content -AsHashtable
        }
        # Never retry POST: an ambiguous create might already have succeeded.
        if ($Method -ne 'POST' -and $status -in @(429, 502, 503, 504) -and $attempt -lt 3) {
            $delay = [int][Math]::Pow(2, $attempt + 1)
            if ($response.Headers.ContainsKey('Retry-After')) {
                $retrySeconds = 0
                if ([int]::TryParse([string]$response.Headers['Retry-After'][0], [ref]$retrySeconds)) {
                    $delay = [Math]::Clamp($retrySeconds, 1, 120)
                }
            }
            Start-Sleep -Seconds $delay
            continue
        }
        $errorCode = 'unavailable'
        try {
            $details = ConvertFrom-Json -InputObject $response.Content -AsHashtable -ErrorAction Stop
            if ($details -is [System.Collections.IDictionary] -and
                $details.Contains('error') -and
                $details.error -is [System.Collections.IDictionary] -and
                $details.error.Contains('code') -and
                $details.error.code -is [string] -and
                $details.error.code -cmatch '^[A-Za-z0-9_.-]{1,100}$') {
                $errorCode = $details.error.code
            }
        } catch {
            throw "Graph $Method failed (HTTP $status); error details were not readable."
        }
        throw "Graph $Method failed (HTTP $status; code $errorCode)."
    }
}

function Test-DesiredRule {
    param($Desired, $Actual)
    if ($Desired -is [System.Collections.IDictionary]) {
        if ($Actual -isnot [System.Collections.IDictionary]) { return $false }
        foreach ($key in $Desired.Keys) {
            if (-not $Actual.Contains($key) -or -not (Test-DesiredRule $Desired[$key] $Actual[$key])) {
                return $false
            }
        }
        return $true
    }
    if ($Desired -is [array]) {
        if ($Actual -isnot [array] -or $Desired.Count -ne $Actual.Count) { return $false }
        for ($i = 0; $i -lt $Desired.Count; $i++) {
            if (-not (Test-DesiredRule $Desired[$i] $Actual[$i])) { return $false }
        }
        return $true
    }
    return $Desired -ceq $Actual
}

function Publish-DefenderRules {
    param(
        [Parameter(Mandatory)][hashtable[]]$Rules,
        [Parameter(Mandatory)][string]$Token,
        [switch]$Plan
    )
    $endpoint = 'https://graph.microsoft.com/v1.0/security/rules/detectionRules'
    foreach ($rule in $Rules) {
        $uri = "$endpoint/$([uri]::EscapeDataString($rule.id))"
        $existing = Invoke-DefenderGraph -Method GET -Uri $uri -Token $Token -AllowNotFound
        if ($null -ne $existing -and (Test-DesiredRule $rule $existing)) {
            Write-Host "$($rule.id): unchanged"
            continue
        }
        $operation = if ($null -eq $existing) { 'create' } else { 'update' }
        if ($Plan) { Write-Host "$($rule.id): would $operation"; continue }
        if ($operation -eq 'create') {
            $null = Invoke-DefenderGraph -Method POST -Uri $endpoint -Token $Token -Body $rule
        } else {
            $body = @{}
            foreach ($key in $rule.Keys) {
                if ($key -ne 'id') { $body[$key] = $rule[$key] }
            }
            $null = Invoke-DefenderGraph -Method PATCH -Uri $uri -Token $Token -Body $body
        }
        $verified = $false
        for ($attempt = 0; $attempt -lt 4; $attempt++) {
            $actual = Invoke-DefenderGraph -Method GET -Uri $uri -Token $Token -AllowNotFound
            if (Test-DesiredRule $rule $actual) { $verified = $true; break }
            if ($attempt -lt 3) { Start-Sleep -Seconds 5 }
        }
        if (-not $verified) { throw "Rule '$($rule.id)' failed read-back verification." }
        Write-Host "$($rule.id): $operation verified"
    }
}

Export-ModuleMember -Function Read-DefenderRules, Publish-DefenderRules
