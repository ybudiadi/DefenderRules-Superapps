#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$module = Import-Module (Join-Path $PSScriptRoot '..\scripts\DefenderRules.psm1') -Force -PassThru
$rules = @(Read-DefenderRules (Join-Path $PSScriptRoot '..\rules'))
$rule = $rules[0]
$rules = @($rule)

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

& $module {
    function script:Start-Sleep { param($Seconds) }
    function script:Invoke-WebRequest {
        param($Uri, $Method, $Headers, $ContentType, $TimeoutSec, $MaximumRedirection, $SkipHttpErrorCheck, $Body)
        $script:Calls.Add(@{ Method = $Method; Uri = $Uri; Body = $Body })
        if ($script:Responses.Count -eq 0) { throw 'Unexpected HTTP call.' }
        return $script:Responses.Dequeue()
    }
}

function Set-Responses {
    param([object[]]$Responses)
    & $module {
        param($Items)
        $script:Calls = [System.Collections.Generic.List[hashtable]]::new()
        $script:Responses = [System.Collections.Generic.Queue[object]]::new()
        foreach ($item in $Items) { $script:Responses.Enqueue($item) }
    } $Responses
}

function New-Response {
    param([int]$Status, $Content)
    @{
        StatusCode = $Status
        Content = if ($null -eq $Content) { '' } else { ConvertTo-Json $Content -Depth 30 }
        Headers = @{}
    }
}

Set-Responses @((New-Response 404 $null), (New-Response 201 $rule), (New-Response 200 $rule))
Publish-DefenderRules -Rules $rules -Token 'test-token'
$calls = & $module { $script:Calls.ToArray() }
Assert-True ($calls.Count -eq 3 -and $calls[1].Method -eq 'POST') 'Missing rule should be created and verified.'

$changed = ConvertFrom-Json (ConvertTo-Json $rule -Depth 30) -AsHashtable
$changed.displayName = 'Old name'
Set-Responses @((New-Response 200 $changed), (New-Response 200 $rule), (New-Response 200 $rule))
Publish-DefenderRules -Rules $rules -Token 'test-token'
$calls = & $module { $script:Calls.ToArray() }
$patch = ConvertFrom-Json $calls[1].Body -AsHashtable
Assert-True ($calls[1].Method -eq 'PATCH' -and -not $patch.ContainsKey('id')) 'Update must omit immutable ID.'

$withMetadata = ConvertFrom-Json (ConvertTo-Json $rule -Depth 30) -AsHashtable
$withMetadata['createdDateTime'] = '2026-01-01T00:00:00Z'
Set-Responses @((New-Response 200 $withMetadata))
Publish-DefenderRules -Rules $rules -Token 'test-token'
Assert-True ((& $module { $script:Calls.Count }) -eq 1) 'Unchanged rule must not be written.'

Set-Responses @((New-Response 404 $null))
Publish-DefenderRules -Rules $rules -Token 'test-token' -Plan
Assert-True ((& $module { $script:Calls.Count }) -eq 1) 'Plan must never mutate rules.'

Set-Responses @((New-Response 403 $null))
Assert-Throws { Publish-DefenderRules -Rules $rules -Token 'test-token' } 'Authorization failure must fail deployment.'
Assert-True ((& $module { $script:Calls.Count }) -eq 1) 'Authorization failure must not create a rule.'

Set-Responses @((New-Response 429 $null), (New-Response 200 $rule))
Publish-DefenderRules -Rules $rules -Token 'test-token'
Assert-True ((& $module { $script:Calls.Count }) -eq 2) 'Throttled reads must retry.'

Set-Responses @((New-Response 404 $null), (New-Response 503 $null))
Assert-Throws { Publish-DefenderRules -Rules $rules -Token 'test-token' } 'Ambiguous create failure must fail.'
Assert-True ((& $module { $script:Calls.Count }) -eq 2) 'Create must not retry automatically.'

Set-Responses @((New-Response 200 $changed), (New-Response 200 $rule),
    (New-Response 200 $changed), (New-Response 200 $changed), (New-Response 200 $changed), (New-Response 200 $changed))
Assert-Throws { Publish-DefenderRules -Rules $rules -Token 'test-token' } 'Read-back mismatch must fail.'

$temp = Join-Path ([IO.Path]::GetTempPath()) ("defender-rule-tests-" + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $temp
try {
    Assert-Throws { Read-DefenderRules $temp } 'Empty rule folder must fail.'
    $first = Join-Path $temp 'first.json'
    $second = Join-Path $temp 'second.json'
    $rule | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $first
    Copy-Item -LiteralPath $first -Destination $second
    Assert-Throws { Read-DefenderRules $temp } 'Duplicate IDs must fail validation.'
    Remove-Item -LiteralPath $second
    $invalid = ConvertFrom-Json (ConvertTo-Json $rule -Depth 30) -AsHashtable
    $invalid.status = 'unsupported'
    $invalid | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $first
    Assert-Throws { Read-DefenderRules $temp } 'Invalid status must fail validation.'
    $invalid.status = 'disabled'
    $invalid['isEnabled'] = $true
    $invalid | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $first
    Assert-Throws { Read-DefenderRules $temp } 'Deprecated or unknown properties must fail validation.'
} finally {
    Remove-Item -LiteralPath (Join-Path $temp 'first.json') -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $temp 'second.json') -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $temp
    Remove-Module $module.Name
}
Write-Host 'All 12 offline deployment and validation cases passed.'
