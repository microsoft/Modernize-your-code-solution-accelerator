#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
$script:applications = @{}
$script:savedValues = @{}
$script:updates = @()
$script:graphBodies = @()
$script:principals = @{}
$script:failUpdate = $false
$script:tenant = '11111111-1111-4111-8111-111111111111'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Get-Argument {
    param([object[]]$Arguments, [string]$Name)
    $index = [array]::IndexOf($Arguments, $Name)
    if ($index -lt 0) { return '' }
    return $Arguments[$index + 1]
}

function azd {
    $global:LASTEXITCODE = 0
    switch ($args[1]) {
        'get-values' { return '{}' }
        'get-value' {
            if ($script:savedValues.ContainsKey($args[2])) { return $script:savedValues[$args[2]] }
            $global:LASTEXITCODE = 1
            return ''
        }
        'set' { $script:savedValues[$args[2]] = $args[3]; return }
        default { throw "Unexpected azd invocation: $args" }
    }
}

function az {
    $global:LASTEXITCODE = 0
    $arguments = @($args)
    $command = $arguments[0..([Math]::Min(2, $arguments.Count - 1))] -join ' '
    if ($command -like 'account show*') { return @{ tenantId = $script:tenant; id = 'subscription' } | ConvertTo-Json }
    if ($command -like 'cloud show*') { return 'AzureCloud' }
    if ($command -eq 'containerapp list --resource-group') {
        return @(@{ name = 'ca-backend-test' }, @{ name = 'ca-frontend-test' }) | ConvertTo-Json
    }
    if ($command -eq 'containerapp show --resource-group') {
        $name = Get-Argument $arguments '--name'
        $containerName = if ($name -eq 'ca-backend-test') { 'cmsabackend' } else { 'cmsafrontend' }
        return @{
            properties = @{
                template = @{ containers = @(@{ name = $containerName; env = @() }) }
                configuration = @{ ingress = @{ fqdn = "$name.azurecontainerapps.io" } }
            }
        } | ConvertTo-Json -Depth 10
    }
    if ($command -eq 'containerapp update --resource-group') {
        if ($script:failUpdate) { $global:LASTEXITCODE = 1; return }
        $script:updates += ,$arguments
        return
    }
    if ($command -eq 'ad app list') {
        $name = Get-Argument $arguments '--display-name'
        $matches = @($script:applications.Values | Where-Object { $_.displayName -eq $name })
        return ConvertTo-Json -InputObject $matches -Depth 20
    }
    if ($command -eq 'ad app show') {
        $id = Get-Argument $arguments '--id'
        return $script:applications[$id] | ConvertTo-Json -Depth 20
    }
    if ($command -eq 'ad app create') {
        $clientId = [guid]::NewGuid().ToString()
        $application = @{
            id = [guid]::NewGuid().ToString()
            appId = $clientId
            displayName = Get-Argument $arguments '--display-name'
            signInAudience = 'AzureADMyOrg'
            identifierUris = @()
            api = @{ oauth2PermissionScopes = @(); preAuthorizedApplications = @() }
            spa = @{ redirectUris = @() }
            requiredResourceAccess = @()
        }
        $script:applications[$clientId] = $application
        return $application | ConvertTo-Json -Depth 20
    }
    if ($command -like 'rest --method patch') {
        $bodyFile = (Get-Argument $arguments '--body').Substring(1)
        $body = Get-Content -LiteralPath $bodyFile -Raw | ConvertFrom-Json -AsHashtable
        $script:graphBodies += $body
        $objectId = (Get-Argument $arguments '--uri').Split('/')[-1]
        $application = @($script:applications.Values | Where-Object { $_.id -eq $objectId })[0]
        foreach ($key in $body.Keys) { $application[$key] = $body[$key] }
        return
    }
    if ($command -eq 'ad sp list') {
        $id = (Get-Argument $arguments '--filter').Split("'")[1]
        if ($script:principals.ContainsKey($id)) { return '[{"id":"principal"}]' }
        return '[]'
    }
    if ($command -eq 'ad sp create') {
        $script:principals[(Get-Argument $arguments '--id')] = $true
        return
    }
    throw "Unexpected Azure CLI invocation: $arguments"
}

$environmentKeys = @(
    'AZURE_RESOURCE_GROUP', 'BACKEND_CONTAINER_APP_NAME', 'FRONTEND_CONTAINER_APP_NAME',
    'WEB_APP_URL', 'AZURE_ENV_ENTRA_TENANT_ID', 'AZURE_ENV_ENTRA_API_CLIENT_ID',
    'AZURE_ENV_ENTRA_SPA_CLIENT_ID'
)
$originalEnvironment = @{}
try {
    foreach ($key in $environmentKeys) {
        $originalEnvironment[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, $null)
    }
    . (Join-Path $PSScriptRoot '..\..\scripts\configure_auth.ps1') -ResourceGroupName 'test-rg'
    Invoke-ConfigureAuth
    Assert-True ($script:applications.Count -eq 2) 'Expected exactly two registrations.'
    Assert-True ($script:savedValues['AZURE_ENV_ENTRA_TENANT_ID'] -eq $script:tenant) 'Tenant was not saved.'
    $api = $script:applications[$script:savedValues['AZURE_ENV_ENTRA_API_CLIENT_ID']]
    $spa = $script:applications[$script:savedValues['AZURE_ENV_ENTRA_SPA_CLIENT_ID']]
    $scopeId = $api.api.oauth2PermissionScopes[0].id
    Assert-True ($api.api.requestedAccessTokenVersion -eq 2) 'API must request v2 access tokens.'
    Assert-True ($api.api.oauth2PermissionScopes[0].value -eq 'access_as_user') 'API scope is missing.'
    Assert-True ($api.api.preAuthorizedApplications[0].appId -eq $spa.appId) 'SPA must be preauthorized.'
    Assert-True ($spa.requiredResourceAccess[0].resourceAccess[0].id -eq $scopeId) 'SPA permission is missing.'
    Assert-True ($spa.spa.redirectUris[0] -eq 'https://ca-frontend-test.azurecontainerapps.io/') 'Incorrect redirect URI.'
    Assert-True ($script:updates.Count -eq 2) 'Both Container Apps must be configured.'
    Assert-True ($script:updates[0] -contains "ENTRA_API_CLIENT_ID=$($api.appId)") 'Backend API ID is missing.'
    Assert-True ($script:updates[1] -contains "REACT_APP_API_SCOPE=api://$($api.appId)/access_as_user") 'Frontend API scope is missing.'
    Assert-True ($script:principals.Count -eq 2) 'Both service principals must exist.'

    $api.api.oauth2PermissionScopes += @{ id = 'other-scope'; value = 'other'; isEnabled = $true }
    $api.api.preAuthorizedApplications += @{ appId = 'other-client'; delegatedPermissionIds = @('other-scope') }
    $spa.spa.redirectUris += 'https://other.example/'
    $spa.requiredResourceAccess += @{ resourceAppId = 'other-api'; resourceAccess = @(@{ id = 'other-permission'; type = 'Scope' }) }
    Invoke-ConfigureAuth
    Assert-True ($script:applications.Count -eq 2) 'Rerun created duplicate registrations.'
    Assert-True ($api.api.oauth2PermissionScopes.Count -eq 2) 'Rerun changed existing scopes.'
    Assert-True ($api.api.oauth2PermissionScopes[0].id -eq $scopeId) 'Rerun recreated the scope.'
    Assert-True ($api.api.preAuthorizedApplications.Count -eq 2) 'Rerun discarded other preauthorizations.'
    Assert-True ($spa.spa.redirectUris.Count -eq 2) 'Rerun discarded/duplicated redirect URIs.'
    Assert-True ($spa.requiredResourceAccess.Count -eq 2) 'Rerun discarded/duplicated API permissions.'

    $script:savedValues['AZURE_ENV_ENTRA_TENANT_ID'] = 'different-tenant'
    $before = $script:updates.Count
    $denied = $false
    try { Invoke-ConfigureAuth } catch { $denied = $_.Exception.Message -like '*different Entra tenant*' }
    Assert-True $denied 'Mismatched tenant must be rejected.'
    Assert-True ($script:updates.Count -eq $before) 'Mismatched tenant mutated Container Apps.'
    $script:savedValues['AZURE_ENV_ENTRA_TENANT_ID'] = $script:tenant
    $script:failUpdate = $true
    $failed = $false
    try { Invoke-ConfigureAuth } catch { $failed = $_.Exception.Message -like '*Azure CLI failed*' }
    Assert-True $failed 'CLI update failure must not be reported as success.'
    $script:failUpdate = $false
    $SkipAzdPersistence = $true
    Invoke-ConfigureAuth
    Assert-True ($script:applications.Count -eq 2) 'Resource-group-only rerun created duplicate registrations.'
    $FrontendUrl = 'http://frontend.example/'
    $before = $script:updates.Count
    $denied = $false
    try { Invoke-ConfigureAuth } catch { $denied = $_.Exception.Message -like '*absolute HTTPS URL*' }
    Assert-True $denied 'Non-HTTPS production redirect must be rejected.'
    Assert-True ($script:updates.Count -eq $before) 'Invalid redirect mutated Container Apps.'
    $FrontendUrl = ''
    $duplicate = $api.Clone()
    $duplicate.appId = [guid]::NewGuid().ToString()
    $script:applications[$duplicate.appId] = $duplicate
    $denied = $false
    try { Invoke-ConfigureAuth } catch { $denied = $_.Exception.Message -like '*Multiple registrations*' }
    Assert-True $denied 'Ambiguous registration discovery must not guess a client ID.'
    Assert-True ($script:updates.Count -eq $before) 'Ambiguous registration mutated Container Apps.'
    Write-Host 'PASS: automatic setup, ID persistence, idempotent rerun, preserved settings, resource-group-only setup, tenant/redirect isolation and explicit failures.'
}
finally {
    foreach ($key in $environmentKeys) {
        [Environment]::SetEnvironmentVariable($key, $originalEnvironment[$key])
    }
}
