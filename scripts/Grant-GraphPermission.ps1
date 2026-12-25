#Requires -Version 7.4
[CmdletBinding(SupportsShouldProcess)]
param([Parameter(Mandatory)][guid]$PrincipalId)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-AdminGraph {
    param([string]$Method, [string]$Uri, [hashtable]$Body)
    $WhatIfPreference = $false
    $argsList = @('rest', '--method', $Method, '--url', $Uri, '--only-show-errors', '--output', 'json')
    $errorFile = [IO.Path]::GetTempFileName()
    $bodyFile = $null
    try {
        if ($Body) {
            # A file avoids JSON quote loss when PowerShell invokes az.cmd on Windows.
            $bodyFile = [IO.Path]::GetTempFileName()
            ConvertTo-Json $Body -Compress | Set-Content -LiteralPath $bodyFile -Encoding utf8NoBOM
            $argsList += @('--headers', 'Content-Type=application/json', '--body', "@$bodyFile")
        }
        $PSNativeCommandUseErrorActionPreference = $false
        $json = & az @argsList 2>$errorFile
        if ($LASTEXITCODE -ne 0) {
            $detail = Get-Content -LiteralPath $errorFile -Raw
            $diagnostic = 'unclassified Azure CLI failure'
            $guidance = 'Check Azure CLI authentication, network access, and service health.'
            if ($detail -match 'AADSTS[0-9]+') {
                $diagnostic = $Matches[0]
                $guidance = 'Sign in again with az login --tenant <tenant-id>; satisfy any MFA or Conditional Access requirements.'
            } elseif ($detail -match 'Authorization_RequestDenied|Insufficient privileges|Forbidden') {
                $diagnostic = 'authorization denied'
                $guidance = 'Use an authorized tenant administrator. Activate Privileged Role Administrator or Global Administrator in PIM if required, then sign in again.'
            } elseif ($detail -match 'InvalidAuthenticationToken|Authentication_MissingOrMalformed|az login|expired') {
                $diagnostic = 'authentication required'
                $guidance = 'Sign in again with az login --tenant <tenant-id> in the identity tenant.'
            } elseif ($detail -match 'Request_ResourceNotFound|ResourceNotFound|Not Found') {
                $diagnostic = 'service principal not found'
                $guidance = 'Use the managed identity principal/object ID, not its client ID. Check the tenant and allow identity propagation.'
            } elseif ($detail -match 'Request_BadRequest|Bad Request|Invalid JSON|Failed to parse') {
                $diagnostic = 'invalid request'
                $guidance = 'Check the principal/object ID and Graph application permission assignment; JSON is sent through a UTF-8 file.'
            }
            throw "Graph $Method failed ($diagnostic). $guidance"
        }
        if ($json) { ConvertFrom-Json ($json -join "`n") -AsHashtable }
    } finally {
        if ($bodyFile) { Remove-Item -LiteralPath $bodyFile -Force }
        Remove-Item -LiteralPath $errorFile -Force
    }
}

$graph = Invoke-AdminGraph GET "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId%20eq%20'00000003-0000-0000-c000-000000000000'"
if ($graph.value.Count -ne 1) { throw 'Microsoft Graph service principal not found.' }
$resource = $graph.value[0]
$roles = @($resource.appRoles | Where-Object {
    $_.value -eq 'CustomDetection.ReadWrite.All' -and $_.isEnabled -and 'Application' -in $_.allowedMemberTypes
})
if ($roles.Count -ne 1) { throw 'CustomDetection.ReadWrite.All application permission not available.' }
$uri = "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalId/appRoleAssignments"
$next = $uri
do {
    $assignments = Invoke-AdminGraph GET $next
    if (@($assignments.value | Where-Object { $_.resourceId -eq $resource.id -and $_.appRoleId -eq $roles[0].id }).Count -gt 0) {
        Write-Host 'Graph permission already assigned.'
        return
    }
    $next = $assignments['@odata.nextLink']
    if ($next -and -not $next.StartsWith("$uri`?")) { throw 'Unexpected Graph pagination endpoint.' }
} while ($next)
if ($PSCmdlet.ShouldProcess("$PrincipalId", 'Assign Microsoft Graph CustomDetection.ReadWrite.All application permission')) {
    $null = Invoke-AdminGraph POST $uri @{
        principalId = "$PrincipalId"; resourceId = $resource.id; appRoleId = $roles[0].id
    }
    Write-Host 'CustomDetection.ReadWrite.All assigned. Allow time for propagation before deployment.'
}
