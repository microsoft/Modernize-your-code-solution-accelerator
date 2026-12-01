#Requires -Version 7.0

<#
.SYNOPSIS
Creates or reuses Entra API/SPA registrations and configures both Container Apps.
.DESCRIPTION
Run after provisioning. Resolves deployment values from parameters, process
environment, or the selected azd environment. No secrets or implicit grants are
created. Registration IDs are saved to azd for reuse on subsequent deployments.
.EXAMPLE
.\scripts\configure_auth.ps1
.EXAMPLE
.\scripts\configure_auth.ps1 -ResourceGroupName rg-modernize -SkipAzdPersistence
#>
[CmdletBinding()]
param(
    [string]$ResourceGroupName,
    [string]$BackendContainerAppName,
    [string]$FrontendContainerAppName,
    [string]$ApiClientId,
    [string]$SpaClientId,
    [string]$FrontendUrl,
    [switch]$SkipAzdPersistence
)

$ErrorActionPreference = 'Stop'

function Invoke-Az {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = az @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI failed: az $($Arguments[0..([Math]::Min(2, $Arguments.Count - 1))] -join ' '). Resolve the CLI error and rerun this script."
    }
    return ($output | Out-String).Trim()
}

function Resolve-Value {
    param([string]$Value, [string[]]$Keys)
    if (-not [string]::IsNullOrWhiteSpace($Value)) { return $Value.Trim() }
    foreach ($key in $Keys) {
        $value = [Environment]::GetEnvironmentVariable($key)
        if (-not [string]::IsNullOrWhiteSpace($value)) { return $value.Trim() }
        if (-not $SkipAzdPersistence) {
            $value = azd env get-value $key 2>$null
            if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace(($value | Out-String))) {
                return ($value | Out-String).Trim()
            }
        }
    }
    return ''
}

function Save-AzdValue {
    param([string]$Key, [string]$Value)
    if (-not $SkipAzdPersistence) {
        azd env set $Key $Value
        if ($LASTEXITCODE -ne 0) { throw "Failed to save $Key to the selected azd environment." }
    }
}

function Set-GraphApplication {
    param([string]$ObjectId, [hashtable]$Body)
    $tempFile = New-TemporaryFile
    try {
        $Body | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $tempFile.FullName -Encoding utf8
        Invoke-Az @(
            'rest', '--method', 'patch', '--uri', "https://graph.microsoft.com/v1.0/applications/$ObjectId",
            '--headers', 'Content-Type=application/json', '--body', "@$($tempFile.FullName)", '--output', 'none'
        ) | Out-Null
    }
    finally {
        Remove-Item -LiteralPath $tempFile.FullName -Force
    }
}

function Get-Registration {
    param([string]$ClientId, [string]$DisplayName, [string]$EnvironmentKey)
    if ($ClientId) {
        $parsedId = [guid]::Empty
        if (-not [guid]::TryParse($ClientId, [ref]$parsedId) -or $parsedId -eq [guid]::Empty) {
            throw "Invalid $EnvironmentKey client ID."
        }
        $application = Invoke-Az @('ad', 'app', 'show', '--id', $ClientId, '--output', 'json') |
            ConvertFrom-Json -AsHashtable
    }
    else {
        $matches = @(Invoke-Az @('ad', 'app', 'list', '--display-name', $DisplayName, '--output', 'json') |
            ConvertFrom-Json -AsHashtable | Where-Object { $_.displayName -eq $DisplayName })
        if ($matches.Count -gt 1) {
            throw "Multiple registrations named '$DisplayName'. Supply an explicit client ID."
        }
        if ($matches.Count -eq 1) {
            $application = $matches[0]
        }
        else {
            $application = Invoke-Az @(
                'ad', 'app', 'create', '--display-name', $DisplayName,
                '--sign-in-audience', 'AzureADMyOrg', '--output', 'json'
            ) | ConvertFrom-Json -AsHashtable
        }
    }
    if ($application.signInAudience -ne 'AzureADMyOrg') {
        throw "Registration '$($application.appId)' must be single-tenant."
    }
    # Save immediately so a partial setup can be rerun without creating duplicates.
    Save-AzdValue $EnvironmentKey $application.appId
    return $application
}

function Ensure-ServicePrincipal {
    param([string]$ClientId)
    $principals = @(Invoke-Az @(
        'ad', 'sp', 'list', '--filter', "appId eq '$ClientId'", '--output', 'json'
    ) | ConvertFrom-Json)
    if ($principals.Count -eq 0) {
        Invoke-Az @('ad', 'sp', 'create', '--id', $ClientId, '--output', 'none') | Out-Null
    }
}

function Invoke-ConfigureAuth {
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI is required. Run az login first.' }
    if (-not $SkipAzdPersistence) {
        if (-not (Get-Command azd -ErrorAction SilentlyContinue)) {
            throw 'azd is required to save registration IDs. Alternatively pass -SkipAzdPersistence with -ResourceGroupName.'
        }
        azd env get-values | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Select the deployment azd environment first, or pass -SkipAzdPersistence.' }
    }
    $account = Invoke-Az @('account', 'show', '--output', 'json') | ConvertFrom-Json
    $cloud = Invoke-Az @('cloud', 'show', '--query', 'name', '--output', 'tsv')
    if ($cloud -ne 'AzureCloud') { throw 'The backend Entra validator currently supports Azure public cloud only.' }
    $tenantId = $account.tenantId
    $resourceGroup = Resolve-Value $ResourceGroupName @('AZURE_RESOURCE_GROUP')
    if (-not $resourceGroup) { throw 'Pass -ResourceGroupName or select an azd deployment environment with AZURE_RESOURCE_GROUP.' }
    $backendName = Resolve-Value $BackendContainerAppName @('BACKEND_CONTAINER_APP_NAME')
    $frontendName = Resolve-Value $FrontendContainerAppName @('FRONTEND_CONTAINER_APP_NAME')
    if (-not $backendName -or -not $frontendName) {
        $apps = @(Invoke-Az @('containerapp', 'list', '--resource-group', $resourceGroup, '--output', 'json') | ConvertFrom-Json)
        if (-not $backendName) {
            $matches = @($apps | Where-Object { $_.name -like 'ca-backend-*' })
            if ($matches.Count -ne 1) { throw 'Cannot uniquely discover backend. Pass -BackendContainerAppName.' }
            $backendName = $matches[0].name
        }
        if (-not $frontendName) {
            $matches = @($apps | Where-Object { $_.name -like 'ca-frontend-*' })
            if ($matches.Count -ne 1) { throw 'Cannot uniquely discover frontend. Pass -FrontendContainerAppName.' }
            $frontendName = $matches[0].name
        }
    }
    if ($backendName -eq $frontendName) { throw 'Backend and frontend must be different Container Apps.' }
    $backendApp = Invoke-Az @('containerapp', 'show', '--resource-group', $resourceGroup, '--name', $backendName, '--output', 'json') | ConvertFrom-Json
    $frontendApp = Invoke-Az @('containerapp', 'show', '--resource-group', $resourceGroup, '--name', $frontendName, '--output', 'json') | ConvertFrom-Json
    $backendContainers = @($backendApp.properties.template.containers | Where-Object { $_.name -eq 'cmsabackend' })
    $frontendContainers = @($frontendApp.properties.template.containers | Where-Object { $_.name -eq 'cmsafrontend' })
    if ($backendContainers.Count -ne 1 -or $frontendContainers.Count -ne 1) {
        throw 'Expected cmsabackend and cmsafrontend containers. Verify the selected deployment.'
    }
    $backendEnv = $backendContainers[0].env
    $frontendEnv = $frontendContainers[0].env
    $configuredTenant = @($backendEnv | Where-Object { $_.name -eq 'ENTRA_TENANT_ID' }).value
    if ($configuredTenant -and $configuredTenant -ne $tenantId) {
        throw "Signed-in tenant differs from backend ENTRA_TENANT_ID. Run az login --tenant $configuredTenant."
    }
    $savedTenant = Resolve-Value '' @('AZURE_ENV_ENTRA_TENANT_ID')
    if ($savedTenant -and $savedTenant -ne $tenantId) { throw 'Selected azd environment belongs to a different Entra tenant.' }
    Save-AzdValue 'AZURE_ENV_ENTRA_TENANT_ID' $tenantId
    $apiId = Resolve-Value $ApiClientId @('AZURE_ENV_ENTRA_API_CLIENT_ID')
    $spaId = Resolve-Value $SpaClientId @('AZURE_ENV_ENTRA_SPA_CLIENT_ID')
    if (-not $apiId) { $apiId = @($backendEnv | Where-Object { $_.name -eq 'ENTRA_API_CLIENT_ID' }).value }
    if (-not $spaId) { $spaId = @($frontendEnv | Where-Object { $_.name -eq 'REACT_APP_MSAL_AUTH_CLIENTID' }).value }
    $url = Resolve-Value $FrontendUrl @('WEB_APP_URL')
    if (-not $url) { $url = "https://$($frontendApp.properties.configuration.ingress.fqdn)" }
    $uri = $null
    if (-not [uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -or
        $uri.Scheme -ne 'https' -or -not $uri.Host -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) {
        throw 'FrontendUrl must be an absolute HTTPS URL without credentials, query, or fragment.'
    }
    $redirectUri = $uri.AbsoluteUri.TrimEnd('/') + '/'
    Write-Host "Configuring tenant $tenantId, resource group $resourceGroup, backend $backendName, frontend $frontendName."
    $apiApp = Get-Registration $apiId "$backendName-api" 'AZURE_ENV_ENTRA_API_CLIENT_ID'
    $spaApp = Get-Registration $spaId "$frontendName-spa" 'AZURE_ENV_ENTRA_SPA_CLIENT_ID'
    if ($apiApp.appId -eq $spaApp.appId) { throw 'Use separate API and SPA registrations.' }
    $apiSettings = $apiApp.api
    if (-not $apiSettings) { $apiSettings = @{} }
    $scopes = @($apiSettings.oauth2PermissionScopes | Where-Object { $_ })
    $scope = @($scopes | Where-Object { $_.value -eq 'access_as_user' })
    if ($scope.Count -gt 1) { throw 'API contains duplicate access_as_user scopes.' }
    if ($scope.Count -eq 1) {
        $scope = $scope[0]
        if (-not $scope.isEnabled) { throw 'Enable the existing access_as_user scope before rerunning.' }
    }
    else {
        $scope = @{
            id = [guid]::NewGuid().ToString()
            value = 'access_as_user'
            type = 'User'
            isEnabled = $true
            adminConsentDisplayName = 'Access the Modernize Your Code API'
            adminConsentDescription = 'Access the API on behalf of the signed-in user.'
            userConsentDisplayName = 'Access the Modernize Your Code API'
            userConsentDescription = 'Allow this application to access the API on your behalf.'
        }
        $scopes += $scope
    }
    $apiSettings.oauth2PermissionScopes = $scopes
    $apiSettings.requestedAccessTokenVersion = 2
    $identifierUris = @(@($apiApp.identifierUris) + "api://$($apiApp.appId)" | Where-Object { $_ } | Sort-Object -Unique)
    Set-GraphApplication $apiApp.id @{ api = $apiSettings; identifierUris = $identifierUris }
    # Preauthorization can reference the scope only after it has been created.
    $existingAuthorization = @($apiSettings.preAuthorizedApplications | Where-Object { $_.appId -eq $spaApp.appId })
    $permissionIds = @(@($existingAuthorization.delegatedPermissionIds) + $scope.id | Where-Object { $_ } | Sort-Object -Unique)
    $apiSettings.preAuthorizedApplications = @($apiSettings.preAuthorizedApplications | Where-Object { $_ -and $_.appId -ne $spaApp.appId }) + @{
        appId = $spaApp.appId
        delegatedPermissionIds = $permissionIds
    }
    Set-GraphApplication $apiApp.id @{ api = $apiSettings }
    $spaSettings = $spaApp.spa
    if (-not $spaSettings) { $spaSettings = @{} }
    $spaSettings.redirectUris = @(@($spaSettings.redirectUris) + $redirectUri | Where-Object { $_ } | Sort-Object -Unique)
    $permissions = @($spaApp.requiredResourceAccess | Where-Object { $_ -and $_.resourceAppId -ne $apiApp.appId })
    $existingPermissions = @($spaApp.requiredResourceAccess | Where-Object { $_.resourceAppId -eq $apiApp.appId })
    $access = @($existingPermissions.resourceAccess | Where-Object { $_ -and $_.id -ne $scope.id })
    $access += @{ id = $scope.id; type = 'Scope' }
    $permissions += @{ resourceAppId = $apiApp.appId; resourceAccess = $access }
    Set-GraphApplication $spaApp.id @{ spa = $spaSettings; requiredResourceAccess = $permissions }
    Ensure-ServicePrincipal $apiApp.appId
    Ensure-ServicePrincipal $spaApp.appId
    Invoke-Az @(
        'containerapp', 'update', '--resource-group', $resourceGroup, '--name', $backendName,
        '--container-name', 'cmsabackend', '--set-env-vars',
        "ENTRA_TENANT_ID=$tenantId", "ENTRA_API_CLIENT_ID=$($apiApp.appId)", '--output', 'none'
    ) | Out-Null
    Invoke-Az @(
        'containerapp', 'update', '--resource-group', $resourceGroup, '--name', $frontendName,
        '--container-name', 'cmsafrontend', '--set-env-vars', 'ENABLE_AUTH=true',
        "REACT_APP_MSAL_AUTH_CLIENTID=$($spaApp.appId)",
        "REACT_APP_MSAL_AUTH_AUTHORITY=https://login.microsoftonline.com/$tenantId",
        'REACT_APP_MSAL_REDIRECT_URL=/', 'REACT_APP_MSAL_POST_REDIRECT_URL=/',
        "REACT_APP_API_SCOPE=api://$($apiApp.appId)/access_as_user", '--output', 'none'
    ) | Out-Null
    Write-Host "Authentication configured. API client ID: $($apiApp.appId); SPA client ID: $($spaApp.appId)."
    Write-Host "Sign in at $redirectUri after deploying both patched application images. Verify traffic targets the secured revisions."
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        Invoke-ConfigureAuth
    }
    catch {
        Write-Error -ErrorAction Continue "Authentication setup failed: $($_.Exception.Message)"
        exit 1
    }
}
