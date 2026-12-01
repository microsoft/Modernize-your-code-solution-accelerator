// src/config.js
import { InteractionRequiredAuthError } from '@azure/msal-browser';
import { getMsalInstance } from '../msal-auth/msalInstance';

export let API_URL = null;
export let USER_ID = null;

export let config = {
  API_URL: import.meta.env.VITE_API_URL || "http://localhost:8000",
  REACT_APP_MSAL_AUTH_CLIENTID: import.meta.env.VITE_APP_MSAL_AUTH_CLIENTID || "",
  REACT_APP_MSAL_AUTH_AUTHORITY: import.meta.env.VITE_APP_MSAL_AUTH_AUTHORITY || "",
  REACT_APP_MSAL_REDIRECT_URL: import.meta.env.VITE_APP_MSAL_REDIRECT_URL || "/",
  REACT_APP_MSAL_POST_REDIRECT_URL: import.meta.env.VITE_APP_MSAL_POST_REDIRECT_URL || "/",
  REACT_APP_API_SCOPE: import.meta.env.VITE_APP_API_SCOPE || "",
  ENABLE_AUTH: true,
};

export function setApiUrl(url) {
  if (url) {
    API_URL = `${url}/api`;
  }
}

export function setEnvData(configData) {
  if (configData) {
    config.API_URL = configData.API_URL || "";
    config.REACT_APP_MSAL_AUTH_CLIENTID = configData.REACT_APP_MSAL_AUTH_CLIENTID || "";
    config.REACT_APP_MSAL_AUTH_AUTHORITY = configData.REACT_APP_MSAL_AUTH_AUTHORITY || "";
    config.REACT_APP_MSAL_REDIRECT_URL = configData.REACT_APP_MSAL_REDIRECT_URL || "";
    config.REACT_APP_MSAL_POST_REDIRECT_URL = configData.REACT_APP_MSAL_POST_REDIRECT_URL || "";
    config.REACT_APP_API_SCOPE = configData.REACT_APP_API_SCOPE || "";
    config.ENABLE_AUTH = configData.ENABLE_AUTH || false;
  }
}

export function getConfigData() {
  if (!config.REACT_APP_MSAL_AUTH_CLIENTID || !config.REACT_APP_MSAL_AUTH_AUTHORITY || !config.REACT_APP_MSAL_REDIRECT_URL || !config.REACT_APP_MSAL_POST_REDIRECT_URL) {
    // Check if window.appConfig exists
    if (window.appConfig) {
      setEnvData(window.appConfig);
    }
  }

  return { ...config };
}

export function getApiUrl() {
  if (!API_URL) {
    // Check if window.appConfig exists
    if (window.appConfig && window.appConfig.API_URL) {
      setApiUrl(window.appConfig.API_URL);
    }
  }

  if (!API_URL) {
    console.warn('API URL not yet configured');
    return null;
  }

  return API_URL;
}

export function getUserId() {
  USER_ID = window.activeUserId;
  const userId = USER_ID ?? "00000000-0000-0000-0000-000000000000";
  return userId;
}

export function getApiScopes() {
  const scope = getConfigData().REACT_APP_API_SCOPE;
  if (!scope) throw new Error('Backend API scope is not configured');
  return [scope];
}

export async function getAccessToken() {
  const instance = getMsalInstance();
  const account = instance?.getActiveAccount() || instance?.getAllAccounts()[0];
  if (!instance || !account) throw new Error('Sign in before accessing the API');
  const request = { scopes: getApiScopes(), account };
  try {
    const result = await instance.acquireTokenSilent(request);
    return result.accessToken;
  } catch (error) {
    if (error instanceof InteractionRequiredAuthError) {
      await instance.acquireTokenRedirect(request);
    }
    throw error;
  }
}

export async function headerBuilder(headers) {
  return { ...headers, Authorization: `Bearer ${await getAccessToken()}` };
}

export default {
  setApiUrl,
  getApiUrl,
  getUserId,
  getConfigData,
  setEnvData,
  config,
  USER_ID,
  API_URL
};