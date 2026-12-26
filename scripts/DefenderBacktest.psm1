#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function New-HistoricalQuery {
    param([string]$Query, [datetimeoffset]$Start, [datetimeoffset]$End)

    $parts = @($Query -split '\|' | ForEach-Object { $_.Trim() })
    if ($parts.Count -lt 2 -or $parts[0] -cnotin @('DeviceEvents', 'DeviceProcessEvents', 'DeviceNetworkEvents', 'DeviceFileEvents', 'DeviceRegistryEvents', 'DeviceLogonEvents')) {
        throw 'Backtesting supports a single supported Device* table followed by simple where/project operators only.'
    }

    $column = '[A-Za-z_][A-Za-z0-9_]*'
    $literal = "(?:'[^'\\|\r\n]*'|`"[^`"\\|\r\n]*`"|-?[0-9]+(?:\.[0-9]+)?|true|false)"
    $scalar = "$column\s*(?:==|!=|=~|!~|>=|<=|>|<|has|has_cs|contains|contains_cs|startswith|endswith)\s*$literal"
    $list = "$column\s*(?:in~|!in~|in|!in|has_any|has_all)\s*\(\s*$literal(?:\s*,\s*$literal)*\s*\)"
    $projectionSeen = $false
    for ($i = 1; $i -lt $parts.Count; $i++) {
        $part = $parts[$i]
        if ($part -match '^\s*where\s+(.+)$') {
            if ($projectionSeen -or $Matches[1] -notmatch "^(?:$scalar|$list)$") {
                throw 'Unsupported where expression in historical backtest; use simple column-to-literal predicates.'
            }
        } elseif ($part -match '^\s*project\s+(.+)$') {
            $projection = $Matches[1]
            if ($projectionSeen -or $i -ne $parts.Count - 1 -or $projection -notmatch "^$column(?:\s*,\s*$column)*$") {
                throw 'Backtesting requires one final project of unmodified column names.'
            }
            $columns = @($projection -split ',' | ForEach-Object { $_.Trim() })
            foreach ($required in @('Timestamp', 'DeviceId', 'ReportId')) {
                if ($required -cnotin $columns) { throw "Backtesting requires the original $required column." }
            }
            $projectionSeen = $true
        } else {
            throw 'Unsupported KQL operator in historical backtest; relative time, joins, aggregation and row limits are not supported.'
        }
    }
    if (-not $projectionSeen) { throw 'Backtesting requires a final project of original event columns.' }

    $startText = $Start.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffffff'Z'", [cultureinfo]::InvariantCulture)
    $endText = $End.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffffff'Z'", [cultureinfo]::InvariantCulture)
    $suffix = ($parts[1..($parts.Count - 1)] -join ' | ')
    return "$($parts[0]) | where Timestamp >= datetime($startText) and Timestamp < datetime($endText) | $suffix | summarize CandidateCount = count()"
}

function Invoke-HuntingCount {
    param([string]$Query, [datetimeoffset]$Start, [datetimeoffset]$End, [string]$Token)
    $body = @{
        Query = $Query
        Timespan = "$($Start.ToUniversalTime().ToString('o'))/$($End.ToUniversalTime().ToString('o'))"
    } | ConvertTo-Json -Compress
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        try {
            $response = Invoke-WebRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/security/runHuntingQuery' `
                -Headers @{ Authorization = "Bearer $Token" } -ContentType 'application/json; charset=utf-8' `
                -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 120 -MaximumRedirection 0 -SkipHttpErrorCheck
        } catch {
            throw 'Advanced Hunting request failed. Check connectivity and authentication; no PR was created.'
        }
        $status = [int]$response.StatusCode
        if ($status -eq 200) {
            try { $result = ConvertFrom-Json -InputObject $response.Content -AsHashtable -ErrorAction Stop }
            catch { throw 'Advanced Hunting returned invalid JSON; no PR was created.' }
            if ($result -is [System.Collections.IDictionary]) {
                foreach ($key in $result.Keys) {
                    if ($key -cnotin @('@odata.context', '@odata.type', 'schema', 'results')) {
                        throw 'Advanced Hunting returned unexpected result metadata; no PR was created.'
                    }
                }
            }
            if ($result -isnot [System.Collections.IDictionary] -or
                $result.Contains('error') -or $result.Contains('@odata.nextLink') -or
                $result.schema -isnot [array] -or $result.schema.Count -ne 1 -or
                $result.schema[0].name -cne 'CandidateCount' -or
                $result.results -isnot [array] -or $result.results.Count -ne 1 -or
                $result.results[0] -isnot [System.Collections.IDictionary] -or
                -not $result.results[0].Contains('CandidateCount')) {
                throw 'Advanced Hunting returned an incomplete or unexpected result; no PR was created.'
            }
            $count = $result.results[0].CandidateCount
            if (($count -isnot [int] -and $count -isnot [long]) -or $count -lt 0) {
                throw 'Advanced Hunting returned an invalid candidate count; no PR was created.'
            }
            return [long]$count
        }
        if ($status -in @(429, 502, 503, 504) -and $attempt -lt 3) {
            $delay = [int][Math]::Pow(2, $attempt + 1)
            if ($response.Headers.ContainsKey('Retry-After')) {
                $seconds = 0
                if ([int]::TryParse([string]$response.Headers['Retry-After'][0], [ref]$seconds)) {
                    if ($seconds -gt 120) { throw 'Advanced Hunting retry delay exceeds 120 seconds; no PR was created.' }
                    $delay = [Math]::Max(1, $seconds)
                }
            }
            Start-Sleep -Seconds $delay
            continue
        }
        throw "Advanced Hunting request failed (HTTP $status). Check permissions, query validity, quota and data access; no PR was created."
    }
}

function Test-HistoricalRule {
    param(
        [Parameter(Mandatory)][hashtable]$Rule,
        [Parameter(Mandatory)][string]$Token,
        [Parameter(Mandatory)][datetimeoffset]$End
    )
    $total = [long]0
    for ($i = 0; $i -lt 50; $i++) {
        $windowEnd = $End.AddHours(-4 * $i)
        $start = $windowEnd.AddHours(-4)
        $query = New-HistoricalQuery -Query $Rule.queryCondition.queryText -Start $start -End $windowEnd
        $count = Invoke-HuntingCount -Query $query -Start $start -End $windowEnd -Token $Token
        if ($count -gt [long]::MaxValue - $total) { throw 'Candidate count overflow; no PR was created.' }
        $total += $count
    }
    Write-Host "$($Rule.id): 50/50 windows, $total estimated alert candidates"
    if ($total -ge 5) { throw "Rule '$($Rule.id)' failed: $total estimated candidates; fewer than 5 required." }
}

function Invoke-Git {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = & git @Arguments 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Git operation '$($Arguments[0])' failed; no PR was created." }
    return $output
}

function Get-RemoteCommit {
    param([string]$Branch)
    $lines = @(Invoke-Git @('ls-remote', '--exit-code', '--heads', 'origin', "refs/heads/$Branch"))
    if ($lines.Count -ne 1 -or $lines[0] -notmatch '^([a-f0-9]{40,64})\s+refs/heads/') {
        throw "Unable to verify remote branch '$Branch'; no PR was created."
    }
    return $Matches[1]
}

function Assert-PrSnapshot {
    param([string]$Head, [string]$Branch, [string]$Base)
    if ((Invoke-Git @('rev-parse', 'HEAD')) -cne $Head -or
        (Invoke-Git @('branch', '--show-current')) -cne $Branch -or
        (Get-RemoteCommit $Branch) -cne $Head -or
        (Get-RemoteCommit 'main') -cne $Base) {
        throw 'Local or remote branch changed during preflight; rerun before opening the PR.'
    }
    if (@(Invoke-Git @('status', '--porcelain', '--untracked-files=no')).Count -gt 0 -or
        @(Invoke-Git @('ls-files', '--others', '--exclude-standard', '--', 'rules')).Count -gt 0) {
        throw 'Commit or discard tracked changes and untracked rule files before preflight.'
    }
}

function New-CheckedPullRequest {
    param([string]$Title, [string]$Body, [switch]$ConfirmCoverage)
    $repo = (Invoke-Git @('rev-parse', '--show-toplevel')).Trim()
    $expectedRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
    if ($repo.Replace('/', '\').TrimEnd('\') -ine $expectedRoot.TrimEnd('\')) {
        throw 'Run this command from the standalone Defender repository.'
    }
    if ([string]::IsNullOrWhiteSpace($Title) -or [string]::IsNullOrWhiteSpace($Body)) {
        throw 'A nonempty PR title and body are required.'
    }
    $branch = (Invoke-Git @('branch', '--show-current')).Trim()
    if (-not $branch -or $branch -eq 'main') { throw 'Use a pushed feature branch, not main or detached HEAD.' }
    $head = (Invoke-Git @('rev-parse', 'HEAD')).Trim()
    $null = Invoke-Git @('fetch', '--no-tags', 'origin', 'main')
    $base = (Invoke-Git @('rev-parse', 'refs/remotes/origin/main')).Trim()
    Assert-PrSnapshot -Head $head -Branch $branch -Base $base

    $changes = @(Invoke-Git @('diff', '--name-status', '--no-renames', "$base...$head", '--', 'rules'))
    $paths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($change in $changes) {
        if ($change -notmatch '^(A|M|D|T)\t(rules/[A-Za-z0-9_.-]+\.json)$') {
            throw 'Only top-level rule JSON files can be reviewed by this preflight.'
        }
        if ($Matches[1] -eq 'T') { throw 'Rule type changes are not supported.' }
        if ($Matches[1] -eq 'D') { Write-Host "Deleted rule $($Matches[2]): no historical query to test."; continue }
        $null = $paths.Add($Matches[2])
    }
    if ($paths.Count -gt 0) {
        if (-not $ConfirmCoverage) {
            throw 'Confirm that the test account can see complete data for the last 200 hours using -ConfirmCoverage.'
        }
        Import-Module (Join-Path $PSScriptRoot 'DefenderRules.psm1') -Force
        $rules = @(Read-DefenderRules -RulesPath (Join-Path $repo 'rules'))
        $byId = @{}
        foreach ($rule in $rules) { $byId[$rule.id] = $rule }
        $selected = @()
        foreach ($path in ($paths | Sort-Object)) {
            $file = Join-Path $repo ($path.Replace('/', '\'))
            $item = Get-Item -LiteralPath $file
            if ($item.LinkType) { throw 'Symbolic link rule files are not supported.' }
            $rule = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
            if (-not $byId.ContainsKey($rule.id)) { throw 'Changed rule did not pass validation.' }
            $null = New-HistoricalQuery -Query $rule.queryCondition.queryText -Start ([datetimeoffset]::UtcNow.AddHours(-4)) -End ([datetimeoffset]::UtcNow)
            $selected += $byId[$rule.id]
        }
        $token = & az account get-access-token --resource 'https://graph.microsoft.com' --query accessToken --output tsv --only-show-errors 2>$null
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
            throw 'Unable to obtain a Microsoft Graph token. Sign in with ThreatHunting.Read.All.'
        }
        try {
            $end = [datetimeoffset]::UtcNow
            foreach ($rule in $selected) { Test-HistoricalRule -Rule $rule -Token $token -End $end }
        } finally { $token = $null }
    } else {
        Write-Host 'No added or modified rules require a historical backtest.'
    }
    Assert-PrSnapshot -Head $head -Branch $branch -Base $base
    & gh pr create --base main "--head=$branch" "--title=$Title" "--body=$Body"
    if ($LASTEXITCODE -ne 0) { throw 'GitHub PR creation failed.' }
}

Export-ModuleMember -Function New-HistoricalQuery, Invoke-HuntingCount, Test-HistoricalRule, New-CheckedPullRequest
