#Requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$previousExitCode = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
$previousExitCodeValue = if ($null -ne $previousExitCode) { $previousExitCode.Value } else { $null }
$scriptPath = Join-Path $PSScriptRoot '..\scripts\Grant-GraphPermission.ps1'
$principal = [guid]'11111111-1111-1111-1111-111111111111'
$resourceId = '22222222-2222-2222-2222-222222222222'
$roleId = '33333333-3333-3333-3333-333333333333'
$state = @{ Responses = $null; Calls = $null }
$graph = @{
    value = @(@{
        id = $resourceId
        appRoles = @(@{
            id = $roleId; value = 'CustomDetection.ReadWrite.All'
            isEnabled = $true; allowedMemberTypes = @('Application')
        })
    })
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Set-Responses {
    param([object[]]$Items)
    $state.Responses = [System.Collections.Generic.Queue[object]]::new()
    $state.Calls = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($item in $Items) { $state.Responses.Enqueue($item) }
}

function New-Response {
    param($Value, [string]$ErrorText = '')
    @{ Value = $Value; ErrorText = $ErrorText }
}

Set-Item -Path Function:az -Value ({
    $method = $args[[array]::IndexOf($args, '--method') + 1]
    $call = @{ Method = $method }
    if ($method -eq 'POST') {
        $bodyArgument = $args[[array]::IndexOf($args, '--body') + 1]
        if (-not $bodyArgument.StartsWith('@')) { throw 'POST must use a JSON file, not inline JSON.' }
        $call.File = $bodyArgument.Substring(1)
        $call.Body = Get-Content -LiteralPath $call.File -Raw | ConvertFrom-Json -AsHashtable
        if ($args -notcontains 'Content-Type=application/json') { throw 'POST must set JSON content type.' }
    }
    $state.Calls.Add($call)
    if ($state.Responses.Count -eq 0) { throw 'Unexpected Azure CLI call.' }
    $response = $state.Responses.Dequeue()
    $global:LASTEXITCODE = if ($response.ErrorText) { 1 } else { 0 }
    if ($response.ErrorText) {
        Write-Error $response.ErrorText -ErrorAction Continue
    } else {
        ConvertTo-Json $response.Value -Depth 10 -Compress
    }
}.GetNewClosure())

try {
    Set-Responses @((New-Response $graph), (New-Response @{ value = @() }), (New-Response @{}))
    & $scriptPath -PrincipalId $principal
    Assert-True ($state.Calls.Count -eq 3 -and $state.Calls[2].Method -eq 'POST') 'Missing permission must be assigned.'
    $post = $state.Calls[2]
    Assert-True ($post.Body.principalId -eq "$principal" -and $post.Body.resourceId -eq $resourceId -and
        $post.Body.appRoleId -eq $roleId) 'Assignment body must retain all three IDs.'
    Assert-True (-not (Test-Path -LiteralPath $post.File)) 'Temporary JSON body must be cleaned up.'

    Set-Responses @((New-Response $graph), (New-Response @{ value = @() }))
    & $scriptPath -PrincipalId $principal -WhatIf
    Assert-True ($state.Calls.Count -eq 2) 'WhatIf must execute reads but never POST.'

    Set-Responses @((New-Response $graph), (New-Response @{
        value = @(@{ resourceId = $resourceId; appRoleId = $roleId })
    }))
    & $scriptPath -PrincipalId $principal
    Assert-True ($state.Calls.Count -eq 2) 'Existing permission must not be assigned twice.'

    foreach ($case in @(
        @{ Error = 'ERROR: Authorization_RequestDenied private-response-marker'; Expected = 'authorization denied' },
        @{ Error = 'ERROR: Request_BadRequest private-response-marker'; Expected = 'invalid request' },
        @{ Error = 'ERROR: Please run az login private-response-marker'; Expected = 'authentication required' }
    )) {
        Set-Responses @((New-Response $graph), (New-Response @{ value = @() }), (New-Response $null $case.Error))
        $message = ''
        try { & $scriptPath -PrincipalId $principal } catch { $message = $_.Exception.Message }
        Assert-True ($message.Contains($case.Expected) -and $message.Contains('Graph POST failed')) 'Failure must identify operation and safe diagnostic.'
        Assert-True (-not $message.Contains('private-response-marker')) 'Raw Azure CLI errors must not be exposed.'
        Assert-True (-not (Test-Path -LiteralPath $state.Calls[2].File)) 'Failed POST must clean up its JSON body.'
    }
    Write-Host 'All 6 Graph permission setup cases passed.'
} finally {
    Remove-Item -Path Function:az
    if ($null -ne $previousExitCode) {
        Set-Variable -Name LASTEXITCODE -Scope Global -Value $previousExitCodeValue
    } else {
        Remove-Variable -Name LASTEXITCODE -Scope Global
    }
}
