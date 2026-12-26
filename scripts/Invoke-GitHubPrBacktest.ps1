#Requires -Version 7.4
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repository = $env:GITHUB_REPOSITORY
$prNumber = $env:PR_NUMBER
$headSha = $env:PR_HEAD_SHA
$baseSha = $env:PR_BASE_SHA
$githubToken = $env:GITHUB_TOKEN

if ($repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or
    $prNumber -notmatch '^[1-9][0-9]*$' -or
    $headSha -notmatch '^[a-f0-9]{40}$' -or
    $baseSha -notmatch '^[a-f0-9]{40}$' -or
    [string]::IsNullOrWhiteSpace($githubToken)) {
    throw 'Missing or invalid GitHub PR context.'
}

$repoPath = "/repos/$repository"

function Get-GitHubJson {
    param([Parameter(Mandatory)][string]$Path)

    try {
        $response = Invoke-WebRequest `
            -Uri "https://api.github.com$Path" `
            -Headers @{
                Authorization          = "Bearer $githubToken"
                Accept                 = 'application/vnd.github+json'
                'X-GitHub-Api-Version' = '2022-11-28'
                'User-Agent'           = 'Defender-PR-Backtest'
            } `
            -MaximumRedirection 0 `
            -TimeoutSec 60 `
            -ErrorAction Stop

        $data = ConvertFrom-Json `
            -InputObject $response.Content `
            -AsHashtable `
            -NoEnumerate `
            -ErrorAction Stop

        return ,$data
    }
    catch {
        throw 'GitHub API request failed or returned invalid JSON.'
    }
}

function Assert-PrSnapshot {
    $pr = Get-GitHubJson "$repoPath/pulls/$prNumber"

    if ($pr.state -ne 'open' -or
        $pr.base.ref -cne 'main' -or
        $pr.head.sha -cne $headSha -or
        $pr.base.sha -cne $baseSha) {
        throw 'The PR head or base changed. Rerun the check.'
    }

    return $pr
}

function Assert-GitSha {
    param([string]$Value)

    if ($Value -notmatch '^[a-f0-9]{40}$') {
        throw 'GitHub returned an invalid object SHA.'
    }
}

# Check the event refers to the current PR revision.
$pr = Assert-PrSnapshot

$changedCount = [int]$pr.changed_files
if ($changedCount -lt 0 -or $changedCount -ge 3000) {
    throw 'Unsupported PR size; cannot verify the complete file list.'
}

# Retrieve every changed file, not just the first API page.
$changedFiles = [System.Collections.Generic.List[object]]::new()

for ($page = 1; $changedFiles.Count -lt $changedCount; $page++) {
    $items = Get-GitHubJson `
        "$repoPath/pulls/$prNumber/files?per_page=100&page=$page"

    if ($items -isnot [array] -or $items.Count -eq 0) {
        throw 'GitHub returned an incomplete PR file list.'
    }

    $expectedPageCount = [Math]::Min(
        100,
        $changedCount - $changedFiles.Count
    )

    if ($items.Count -ne $expectedPageCount) {
        throw 'GitHub returned an incomplete PR file page.'
    }

    foreach ($item in $items) {
        $changedFiles.Add($item)
    }
}

# Select added or modified top-level rule JSON files.
$selected = [System.Collections.Generic.Dictionary[string,string]]::new(
    [StringComparer]::OrdinalIgnoreCase
)

foreach ($file in $changedFiles) {
    $path = [string]$file.filename

    if ($path -notmatch '^(?i:rules)/') {
        continue
    }

    if ($path -cnotmatch '^rules/[A-Za-z0-9_.-]+\.json$') {
        throw 'Unsupported path under rules/.'
    }

    if ($file.status -eq 'removed') {
        continue
    }

    if ($file.status -notin @('added', 'modified', 'renamed', 'copied')) {
        throw 'Unsupported changed-rule status.'
    }

    $blobSha = [string]$file.sha
    Assert-GitSha $blobSha

    if ($selected.ContainsKey($path)) {
        throw 'Duplicate rule path in PR.'
    }

    $selected.Add($path, $blobSha)
}

# PRs without added or modified rules do not need a hunting query.
if ($selected.Count -eq 0) {
    $null = Assert-PrSnapshot
    Write-Host 'No added or modified rules require a backtest.'
    return
}

# Resolve the exact head commit's rules tree.
$commit = Get-GitHubJson "$repoPath/git/commits/$headSha"
$rootTreeSha = [string]$commit.tree.sha
Assert-GitSha $rootTreeSha

$rootTree = Get-GitHubJson "$repoPath/git/trees/$rootTreeSha"
if ($rootTree.truncated -ne $false) {
    throw 'GitHub returned an incomplete root tree.'
}

$rulesDirectory = @(
    $rootTree.tree | Where-Object {
        $_.path -ceq 'rules' -and
        $_.type -ceq 'tree' -and
        $_.mode -ceq '040000'
    }
)

if ($rulesDirectory.Count -ne 1) {
    throw 'The PR head does not contain a valid rules directory.'
}

$rulesTreeSha = [string]$rulesDirectory[0].sha
Assert-GitSha $rulesTreeSha

$rulesTree = Get-GitHubJson "$repoPath/git/trees/$rulesTreeSha"
if ($rulesTree.truncated -ne $false) {
    throw 'GitHub returned an incomplete rules tree.'
}

$schema = Join-Path $PSScriptRoot '..\schemas\rule.schema.json'
$backtestModule = Join-Path $PSScriptRoot 'DefenderBacktest.psm1'

Import-Module $backtestModule -Force

$rules = [System.Collections.Generic.List[hashtable]]::new()
$ids = [System.Collections.Generic.HashSet[string]]::new(
    [StringComparer]::OrdinalIgnoreCase
)

foreach ($path in ($selected.Keys | Sort-Object)) {
    $fileName = $path.Substring('rules/'.Length)

    $entry = @(
        $rulesTree.tree | Where-Object {
            $_.path -ceq $fileName
        }
    )

    if ($entry.Count -ne 1 -or
        $entry[0].type -cne 'blob' -or
        $entry[0].mode -cnotin @('100644', '100755') -or
        $entry[0].sha -cne $selected[$path]) {
        throw 'Changed rule is not a regular file at the expected PR SHA.'
    }

    if ([long]$entry[0].size -gt 1MB) {
        throw 'Rule file exceeds the 1 MB limit.'
    }

    $blob = Get-GitHubJson "$repoPath/git/blobs/$($selected[$path])"

    if ($blob.encoding -cne 'base64' -or
        [long]$blob.size -ne [long]$entry[0].size) {
        throw 'GitHub returned an invalid rule blob.'
    }

    try {
        $bytes = [Convert]::FromBase64String($blob.content)

        if ($bytes.Length -ne [long]$blob.size) {
            throw 'Unexpected blob size.'
        }

        $utf8 = [System.Text.UTF8Encoding]::new($false, $true)
        $json = $utf8.GetString($bytes).TrimStart([char]0xFEFF)

        if (-not (Test-Json -Json $json -SchemaFile $schema -ErrorAction Stop)) {
            throw 'Schema validation failed.'
        }

        $rule = ConvertFrom-Json -InputObject $json -AsHashtable
    }
    catch {
        throw 'A changed rule is not valid UTF-8 JSON matching the trusted schema.'
    }

    if ([string]::IsNullOrWhiteSpace($rule.displayName) -or
        [string]::IsNullOrWhiteSpace($rule.queryCondition.queryText)) {
        throw 'A changed rule has an empty name or query.'
    }

    if (-not $ids.Add($rule.id)) {
        throw 'Changed rules contain duplicate IDs.'
    }

    # Reject unsupported KQL before obtaining a hunting token.
    $now = [datetimeoffset]::UtcNow
    $null = New-HistoricalQuery `
        -Query $rule.queryCondition.queryText `
        -Start $now.AddHours(-4) `
        -End $now

    $rules.Add($rule)
}

# Recheck before accessing Defender data.
$null = Assert-PrSnapshot

$token = & az account get-access-token `
    --resource 'https://graph.microsoft.com' `
    --query accessToken `
    --output tsv `
    --only-show-errors 2>$null

if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($token)) {
    throw 'Unable to obtain a Microsoft Graph token.'
}

try {
    # The same fixed end time is used for every changed rule.
    $end = [datetimeoffset]::UtcNow

    foreach ($rule in $rules) {
        Test-HistoricalRule -Rule $rule -Token $token -End $end
    }
}
finally {
    $token = $null
}

# Do not report success for a PR that changed during the test.
$null = Assert-PrSnapshot

Write-Host 'All changed rules passed the historical preflight.'