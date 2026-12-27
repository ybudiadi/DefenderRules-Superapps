#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$module = Import-Module (Join-Path $root 'scripts\DefenderBacktest.psm1') -Force -PassThru
$rule = Get-Content (Join-Path $root 'rules\office-encoded-powershell.json') -Raw | ConvertFrom-Json -AsHashtable
$end = [datetimeoffset]'2026-12-25T12:00:00Z'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Assert-Throws {
    param([scriptblock]$Action, [string]$Message)
    $failed = $false
    try { $null = & $Action } catch { $failed = $true }
    Assert-True $failed $Message
}

$query = New-HistoricalQuery -Query $rule.queryCondition.queryText -Start $end.AddHours(-4) -End $end
Assert-True ($query.Contains('Timestamp >= datetime(2026-12-25T08:00:00.0000000Z)') -and
    $query.Contains('Timestamp < datetime(2026-12-25T12:00:00.0000000Z)') -and
    $query.EndsWith('| summarize CandidateCount = count()')) 'Query must use half-open bounds and a server-side count.'
foreach ($unsupported in @(
    'DeviceEvents | where Timestamp > ago(1h) | project Timestamp, DeviceId, ReportId',
    'DeviceEvents | take 1 | project Timestamp, DeviceId, ReportId',
    'DeviceEvents | join DeviceEvents on DeviceId | project Timestamp, DeviceId, ReportId',
    'DeviceEvents | where FileName == toscalar(DeviceEvents | count) | project Timestamp, DeviceId, ReportId',
    'DeviceEvents | project Timestamp, DeviceId',
    'DeviceEvents | project Timestamp, DeviceId, ReportId | where FileName == "test"'
)) {
    Assert-Throws { New-HistoricalQuery -Query $unsupported -Start $end.AddHours(-4) -End $end } 'Unsafe query must fail closed.'
}

& $module {
    function script:Invoke-HuntingCount {
        param($Query, $Start, $End, $Token)
        $script:Windows.Add(@{ Start = $Start; End = $End; Query = $Query })
        if ($script:FailureAt -eq $script:Windows.Count) { throw 'Mock hunting failure.' }
        if ($script:Windows.Count -eq 1) { return [long]$script:FirstCount }
        if ($script:Windows.Count -eq 5) { return [long]$script:LastCount }
        return [long]0
    }
}
foreach ($case in @(@{ First = 2; Last = 2; Fail = $false }, @{ First = 2; Last = 3; Fail = $true })) {
    & $module {
        param($First, $Last)
        $script:Windows = [System.Collections.Generic.List[hashtable]]::new()
        $script:FirstCount = $First
        $script:LastCount = $Last
        $script:FailureAt = 0
    } $case.First $case.Last
    if ($case.Fail) {
        Assert-Throws { Test-HistoricalRule -Rule $rule -Token 'test-token' -End $end } 'Five candidates must fail.'
    } else {
        $output = @(Test-HistoricalRule -Rule $rule -Token 'test-token' -End $end 6>&1)
        Assert-True ($output.Count -eq 1 -and "$($output[0])" -ceq "$($rule.id): 5/5 windows, 4 estimated alert candidates") 'Backtest must report five completed windows and the total.'
    }
    $windows = @(& $module { $script:Windows.ToArray() })
    Assert-True ($windows.Count -eq 5) 'All five windows must complete, including on threshold failure.'
    Assert-True ($windows[0].End -eq $end -and $windows[4].Start -eq $end.AddHours(-20)) 'Backtest must span exactly 20 hours.'
    for ($i = 0; $i -lt 5; $i++) {
        Assert-True (($windows[$i].End - $windows[$i].Start).TotalHours -eq 4) 'Each window must span four hours.'
        if ($i -lt 4) { Assert-True ($windows[$i].Start -eq $windows[$i + 1].End) 'Windows must be contiguous and non-overlapping.' }
    }
}
& $module { $script:Windows.Clear(); $script:FailureAt = 3 }
Assert-Throws { Test-HistoricalRule -Rule $rule -Token 'test-token' -End $end } 'Incomplete five-window backtest must fail.'
Assert-True ((& $module { $script:Windows.Count }) -eq 3) 'A failed window must stop the backtest.'

Remove-Module $module.Name
$module = Import-Module (Join-Path $root 'scripts\DefenderBacktest.psm1') -Force -PassThru
& $module {
    function script:Start-Sleep { param($Seconds) }
    function script:Invoke-WebRequest {
        param($Method, $Uri, $Headers, $ContentType, $Body, $TimeoutSec, $MaximumRedirection, [switch]$SkipHttpErrorCheck)
        $script:HttpCalls++
        $script:RequestBody = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -AsHashtable
        if ($script:Responses.Count -eq 0) { throw 'Unexpected request.' }
        return $script:Responses.Dequeue()
    }
}
function Set-HttpResponses {
    param([object[]]$Items)
    & $module {
        param($Items)
        $script:Responses = [System.Collections.Generic.Queue[object]]::new()
        $script:HttpCalls = 0
        foreach ($item in $Items) { $script:Responses.Enqueue($item) }
    } $Items
}
function New-HttpResponse {
    param([int]$Status, $Body)
    @{ StatusCode = $Status; Headers = @{}; Content = ($Body | ConvertTo-Json -Depth 10 -Compress) }
}
$valid = @{ schema = @(@{ name = 'CandidateCount'; type = 'Int64' }); results = @(@{ CandidateCount = 4 }) }
Set-HttpResponses @((New-HttpResponse 429 @{}), (New-HttpResponse 200 $valid))
$count = Invoke-HuntingCount -Query 'example' -Start $end.AddHours(-4) -End $end -Token 'test-token'
Assert-True ($count -eq 4 -and (& $module { $script:HttpCalls }) -eq 2) 'Throttled reads must retry and return the exact count.'
$request = & $module { $script:RequestBody }
Assert-True ($request.Query -eq 'example' -and $request.Timespan.Contains('/')) 'API request must contain query and explicit time bounds.'
foreach ($invalid in @(
    @{ schema = @(@{ name = 'CandidateCount' }); results = @() },
    @{ schema = @(@{ name = 'CandidateCount' }); results = @(@{ CandidateCount = '4' }) },
    @{ schema = @(@{ name = 'CandidateCount' }); results = @(@{ CandidateCount = 4 }); '@odata.nextLink' = 'unexpected' },
    @{ schema = @(@{ name = 'CandidateCount' }); results = @(@{ CandidateCount = 4 }); warning = 'partial data' },
    @{ schema = @(@{ name = 'CandidateCount' }); results = @(@{ CandidateCount = -1 }) }
)) {
    Set-HttpResponses @((New-HttpResponse 200 $invalid))
    Assert-Throws { Invoke-HuntingCount -Query 'example' -Start $end.AddHours(-4) -End $end -Token 'test-token' } 'Invalid or incomplete response must fail.'
}
Set-HttpResponses @((New-HttpResponse 403 @{}))
Assert-Throws { Invoke-HuntingCount -Query 'example' -Start $end.AddHours(-4) -End $end -Token 'test-token' } 'Permission failure must fail.'
Set-HttpResponses @((New-HttpResponse 429 @{}), (New-HttpResponse 429 @{}), (New-HttpResponse 429 @{}), (New-HttpResponse 429 @{}))
Assert-Throws { Invoke-HuntingCount -Query 'example' -Start $end.AddHours(-4) -End $end -Token 'test-token' } 'Exhausted throttling retries must fail.'

Remove-Module $module.Name
$module = Import-Module (Join-Path $root 'scripts\DefenderBacktest.psm1') -Force -PassThru
& $module {
    $script:GitRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:Head = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    $script:Base = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
    $script:PrCalls = 0
    $script:Backtests = 0
    $script:FailBacktest = $false
    $script:RemoteChanges = $false
    function script:Invoke-Git {
        param([string[]]$Arguments)
        if ($Arguments[0] -eq 'rev-parse' -and $Arguments[1] -eq '--show-toplevel') { return $script:GitRoot }
        if ($Arguments[0] -eq 'rev-parse' -and $Arguments[1] -eq 'HEAD') { return $script:Head }
        if ($Arguments[0] -eq 'rev-parse') { return $script:Base }
        if ($Arguments[0] -eq 'branch') { return 'feature/test-rule' }
        if ($Arguments[0] -eq 'fetch') { return }
        if ($Arguments[0] -in @('status', 'ls-files')) { return }
        if ($Arguments[0] -eq 'diff') { return "M`trules/office-encoded-powershell.json" }
        throw 'Unexpected Git call.'
    }
    function script:Get-RemoteCommit {
        param($Branch)
        if ($Branch -eq 'main') { return $script:Base }
        if ($script:RemoteChanges -and $script:Backtests -gt 0) { return 'cccccccccccccccccccccccccccccccccccccccc' }
        return $script:Head
    }
    function script:az { $global:LASTEXITCODE = 0; return 'test-token' }
    function script:Test-HistoricalRule {
        param($Rule, $Token, $End)
        $script:Backtests++
        if ($script:FailBacktest) { throw 'Backtest failed.' }
    }
    function script:gh { $script:PrCalls++; $global:LASTEXITCODE = 0 }
}
Assert-Throws { New-CheckedPullRequest -Title 'Title' -Body 'Body' } 'Coverage acknowledgment must be required.'
Assert-True ((& $module { $script:PrCalls }) -eq 0) 'No PR should be created without coverage acknowledgment.'
& $module { $script:FailBacktest = $true }
Assert-Throws { New-CheckedPullRequest -Title 'Title' -Body 'Body' -ConfirmCoverage } 'Failed backtest must block PR.'
Assert-True ((& $module { $script:PrCalls }) -eq 0) 'No PR should be created after a failure.'
& $module { $script:FailBacktest = $false; $script:Backtests = 0; $script:RemoteChanges = $true }
Assert-Throws { New-CheckedPullRequest -Title 'Title' -Body 'Body' -ConfirmCoverage } 'Remote branch changes must block PR.'
Assert-True ((& $module { $script:PrCalls }) -eq 0) 'No PR should be created for an untested commit.'
& $module { $script:Backtests = 0; $script:RemoteChanges = $false }
New-CheckedPullRequest -Title 'Title' -Body 'Body' -ConfirmCoverage
Assert-True ((& $module { $script:PrCalls -eq 1 -and $script:Backtests -eq 1 })) 'Passing preflight must create the PR once.'
Remove-Module $module.Name
Write-Host 'Historical preflight tests passed.'
