# Required backend and frontend authentication

Every backend API operation now requires an Entra access token. The backend
validates its RS256 signature, configured tenant/issuer/audience, timestamps,
v2 token version and `access_as_user` delegated scope. Identity comes from the
verified `oid` claim. Browser principal headers and the sample user cannot
authenticate requests, including in local development.

## Automated setup (recommended)

You do not need to create registrations or copy client IDs manually. After
provisioning, run the setup script from the repository root using **PowerShell 7**
(available on Windows, Linux and macOS):

```powershell
az login
az account set --subscription "<deployment subscription ID>"
azd env select "<deployment environment>"
pwsh -File .\scripts\configure_auth.ps1
```

The script:
- Gets the tenant ID from the Azure CLI account and discovers the Container Apps.
- Creates or reuses separate single-tenant API and SPA registrations.
- Exposes `api://<API client ID>/access_as_user` with v2 access tokens.
- Adds the SPA's API permission and preauthorizes only that SPA for this scope.
- Adds the deployed frontend URL as a SPA redirect URI.
- Creates the service principals if needed, without creating client secrets.
- Sets backend and frontend Container App environment variables automatically.
- Saves `AZURE_ENV_ENTRA_TENANT_ID`, `AZURE_ENV_ENTRA_API_CLIENT_ID` and
  `AZURE_ENV_ENTRA_SPA_CLIENT_ID` in the selected azd environment for future runs.

You need permission to manage the app registrations/service principals in your
tenant and update the Container Apps. Subscription Contributor alone does not
grant Entra application-management permissions. Ask your tenant administrator if
application creation or preauthorization is restricted; the script does not
assign directory roles or grant tenant-wide consent to other APIs.

### New deployment

```powershell
azd up
pwsh -File .\scripts\configure_auth.ps1
.\scripts\build_and_push_images.ps1
```

Authentication remains mandatory: until registration settings are configured, the
patched backend fails closed with 503. Initial provisioning accepts empty IDs;
there is no anonymous/sample-user mode. The post-provision hook prints the setup
command but does not execute it automatically.

### Existing deployment

Use the existing azd environment and run the setup command, then redeploy both
patched images. Do not create a new resource group to apply this patch.
Without an azd environment, supply the resource group:

```powershell
pwsh -File .\scripts\configure_auth.ps1 -ResourceGroupName "<resource group>" -SkipAzdPersistence
.\scripts\build_and_push_images.ps1 -ResourceGroupName "<resource group>"
```

The script reuses client IDs from Container App settings or uniquely named
registrations on reruns. `-SkipAzdPersistence` skips azd reads/writes; rerun setup
after provisioning if you do not persist IDs.

Optional overrides are `-BackendContainerAppName`, `-FrontendContainerAppName`,
`-ApiClientId`, `-SpaClientId` and `-FrontendUrl` (for an HTTPS custom domain).
Ambiguous discovery or a tenant mismatch stops setup rather than guessing.
Existing scopes, API permissions and redirect URIs are preserved. If a transient
Entra replication error occurs, rerun the script; saved registration IDs prevent
duplicate creation. Rerun after each provisioning operation, especially if the
frontend hostname changes. Verify traffic targets the new secured revisions.

For Bash terminals with PowerShell 7 installed:

```bash
bash scripts/configure_auth.sh
bash scripts/build_and_push_images.sh
```

The Bash launcher uses the same PowerShell implementation and selected azd
environment. It forwards all PowerShell parameters unchanged. Without an azd
environment, use:

```bash
bash scripts/configure_auth.sh -ResourceGroupName "<resource group>" -SkipAzdPersistence
bash scripts/build_and_push_images.sh "<resource group>"
```

### Local development

Reuse the IDs printed/saved by the script with the local environment variables
below. Add `http://localhost:5173` or `http://localhost:3000` to the SPA redirect
URIs when needed; local HTTP redirect URLs are not added to production by default.

## Manual setup (alternative)

1. Create a **single-tenant** Entra app registration for the backend API. Save its
   Directory (tenant) ID and Application (client) ID.
2. In **Expose an API**, set the Application ID URI to `api://<API client ID>`
   and add an enabled delegated scope named `access_as_user`.
3. Set `api.requestedAccessTokenVersion` to `2` in the API registration manifest.
   The backend accepts v2 tokens with the API client ID as audience, not Graph
   tokens or ID tokens.
4. Create a separate single-tenant SPA registration using the steps below.
   Add the backend's delegated `access_as_user` permission to its **API
   permissions**, and grant consent according to your tenant policy.
5. Before `azd up`, set:

   ```powershell
   azd env set AZURE_ENV_ENTRA_TENANT_ID "<tenant ID>"
   azd env set AZURE_ENV_ENTRA_API_CLIENT_ID "<API client ID>"
   azd env set AZURE_ENV_ENTRA_SPA_CLIENT_ID "<SPA client ID>"
   ```

Both default and WAF parameter sets reuse these settings when supplied. They configure
backend `ENTRA_TENANT_ID` / `ENTRA_API_CLIENT_ID` and frontend authentication.
After provisioning, add the frontend HTTPS URL to the SPA redirect URIs.
No client secret is required.

The backend retains public HTTPS ingress because the SPA calls it directly.
Backend token validation is the security boundary, not frontend sign-in or
the WAF. Missing/invalid credentials return 401; missing backend configuration
or unavailable signing keys fail closed with 503. Nonowned resources return 404.

## Retrieve necessary pre-requisite information
1. Navigate to the resource group containing the solution
2. Open the frontend container application

   ![ContainerApp](images/add_authentication/front_end.png)

3. Copy the Application Uri from the app and save it for later use

## Add and configure an Entra App Identity for the Application
1. In the Azure Portal, Click on `Microsoft Entra ID` from the Azure services bar at the top of the window.

   ![App Registration](images/add_authentication/app_reg_1.png)

2. Click on `App registrations` then click on the 'New registration' button to start creating the registration.

   ![New Registration](images/add_authentication/app_reg_2.png)

3. Fill in the display name for your app registration and press the 'Register' button.

   This returns you to the main app registration page.
 
   ![App Registration](images/add_authentication/app_reg_3.png)

4. Click to 'Add a Redirect URI'

   ![Add URL](images/add_authentication/platform_config.png)

5. Click to 'Add a platform'

    ![Add platform](images/add_authentication/single_page.png)

6. Select 'Single Page Application'

    ![Single Page App](images/add_authentication/single_page_2.png)

9. Copy the Application Uri you saved into the 'Redirect URIs' text box
   Press 'Configure'. Leave implicit access-token and ID-token grants disabled;
   MSAL uses authorization code flow with PKCE.

   For local development, add SPA redirect URIs `http://localhost:5173` and
   `http://localhost:3000`.

   When finished you will be back on the authentication page of the app identity

10. Fill in the Front-channel logout URL with the application URI and click the 'Save' button

     ![App Auth](images/add_authentication/app_auth.png)

11. Press 'Overview' on the top left view.  Copy the Client ID for later use


     ![Client Id](images/add_authentication/client_id.png)

## Add Environment Variables to the front end Container App
Follow the [directions in the documentation ](https://learn.microsoft.com/en-us/azure/container-apps/environment-variables?tabs=portal#add-environment-variables-on-existing-container-apps)to add environment variables on existing container apps, to add the following environment variables and values to your front end container.

      ```
      REACT_APP_MSAL_AUTH_CLIENTID="<which you copied from above step>"
      REACT_APP_MSAL_AUTH_AUTHORITY="https://login.microsoftonline.com/<your tenant ID>"
      REACT_APP_MSAL_REDIRECT_URL="/"
      REACT_APP_MSAL_POST_REDIRECT_URL="/"
      ENABLE_AUTH=true
      REACT_APP_API_SCOPE="api://<API client ID>/access_as_user"
      ```

      For local debugging, configure your local variables as follows:

      ```
      VITE_APP_MSAL_AUTH_CLIENTID="<which you copied from above step>"
      VITE_APP_MSAL_AUTH_AUTHORITY="https://login.microsoftonline.com/<your tenant ID>"
      VITE_APP_MSAL_REDIRECT_URL="/"
      VITE_APP_MSAL_POST_REDIRECT_URL="/"
      VITE_APP_API_SCOPE="api://<API client ID>/access_as_user"
      ```

## Existing deployments and local development

Redeploy both application images with the registration settings above.
Frontend-only authentication does not protect an old backend. On an existing
backend Container App, or in the backend local environment, set:

```text
ENTRA_TENANT_ID=<tenant ID>
ENTRA_API_CLIENT_ID=<API client ID>
```

On the frontend Container App or local frontend server, use the `REACT_APP_*`
variables above, including `REACT_APP_API_SCOPE` and `ENABLE_AUTH=true`.
When running Vite directly, its fallback configuration uses the `VITE_APP_*`
variables and requires authentication.

HTTP clients send `Authorization: Bearer <API access token>`. Browser WebSocket
clients offer `["access_token", "<API access token>"]` as subprotocols over
`wss://` in deployment. The backend validates the token and batch ownership
before accepting and selects only `access_token` as the response subprotocol.
Do not put tokens in URLs or log the `Authorization` or
`Sec-WebSocket-Protocol` request headers.

Downloads, file reports, processing and deletion require ownership. Delete-all
enumerates only caller-owned batches/files instead of the shared blob container.
A second socket for the same batch is rejected without replacing the original.