import base64
import json
import logging
import os
import threading
import time
from typing import Dict
from uuid import UUID

from fastapi import HTTPException

from jose import JWTError, jwt

import requests

from starlette.requests import HTTPConnection

logger = logging.getLogger(__name__)
_jwks_lock = threading.Lock()
_jwks_keys = {}
_jwks_tenant = None
_jwks_fetched_at = None
_jwks_attempted_at = None


class UserDetails:
    def __init__(self, user_details: Dict):
        self.user_principal_id = user_details.get("user_principal_id")
        self.user_name = user_details.get("user_name")
        self.auth_provider = user_details.get("auth_provider")
        self.auth_token = user_details.get("auth_token")
        self.tenant_id = user_details.get("tenant_id")

        # Get tenant ID if client principal exists
        client_principal_b64 = user_details.get("client_principal_b64")
        if (
            client_principal_b64
            and client_principal_b64 != "your_base_64_encoded_token"
        ):
            self.tenant_id = get_tenant_id(client_principal_b64)


def get_tenant_id(client_principal_b64: str) -> str:
    """Extract tenant ID from base64 encoded client principal."""
    try:
        decoded_bytes = base64.b64decode(client_principal_b64)
        decoded_string = decoded_bytes.decode("utf-8")
        user_info = json.loads(decoded_string)
        return user_info.get("tid", "")
    except Exception:
        logger.exception("Error decoding client principal")
        return ""


def _get_signing_key(tenant_id: str, kid: str) -> dict:
    """Refresh keys hourly, with at most one refresh per minute for unknown IDs."""
    global _jwks_keys, _jwks_tenant, _jwks_fetched_at, _jwks_attempted_at
    with _jwks_lock:
        if _jwks_tenant != tenant_id:
            _jwks_keys = {}
            _jwks_fetched_at = _jwks_attempted_at = None
            _jwks_tenant = tenant_id
        now = time.monotonic()
        stale = _jwks_fetched_at is None or now - _jwks_fetched_at >= 3600
        refresh_allowed = _jwks_attempted_at is None or now - _jwks_attempted_at >= 60
        if refresh_allowed and (stale or kid not in _jwks_keys):
            _jwks_attempted_at = now
            try:
                response = requests.get(
                    f"https://login.microsoftonline.com/{tenant_id}/discovery/v2.0/keys",
                    timeout=5,
                )
                response.raise_for_status()
                keys = response.json()["keys"]
                if not isinstance(keys, list):
                    raise ValueError("Invalid signing-key response")
                _jwks_keys = {key["kid"]: key for key in keys}
                _jwks_fetched_at = now
                stale = False
            except (requests.RequestException, ValueError, KeyError, TypeError) as exc:
                logger.exception("Unable to retrieve Entra signing keys")
                if stale:
                    raise HTTPException(
                        status_code=503, detail="Authentication service unavailable"
                    ) from exc
        if stale:
            raise HTTPException(
                status_code=503, detail="Authentication service unavailable"
            )
        key = _jwks_keys.get(kid)
        if key is None:
            raise JWTError("Unknown signing key")
        return key


def authenticate_token(token: str) -> UserDetails:
    """Validate a single-tenant Entra v2 delegated API access token."""
    try:
        tenant_id = str(UUID(os.environ["ENTRA_TENANT_ID"]))
        audience = str(UUID(os.environ["ENTRA_API_CLIENT_ID"]))
    except (KeyError, ValueError) as exc:
        logger.error("Backend Entra authentication is not configured")
        raise HTTPException(
            status_code=503, detail="Authentication is not configured"
        ) from exc
    try:
        header = jwt.get_unverified_header(token)
        if header.get("alg") != "RS256" or not isinstance(header.get("kid"), str):
            raise JWTError("Invalid signing algorithm or key ID")
        claims = jwt.decode(
            token,
            _get_signing_key(tenant_id, header["kid"]),
            algorithms=["RS256"],
            audience=audience,
            issuer=f"https://login.microsoftonline.com/{tenant_id}/v2.0",
            options={"require_exp": True, "require_nbf": True, "require_iat": True},
        )
        if claims.get("tid") != tenant_id or claims.get("ver") != "2.0":
            raise JWTError("Invalid tenant or token version")
        user_id = str(UUID(claims["oid"]))
        if "access_as_user" not in claims.get("scp", "").split():
            raise JWTError("Missing API access scope")
    except (JWTError, ValueError, KeyError, TypeError, AttributeError) as exc:
        logger.warning("Rejected invalid API access token")
        raise HTTPException(
            status_code=401,
            detail="Invalid access token",
            headers={"WWW-Authenticate": "Bearer"},
        ) from exc
    return UserDetails(
        {
            "user_principal_id": user_id,
            "tenant_id": tenant_id,
            "user_name": claims.get("preferred_username"),
            "auth_provider": "entra",
        }
    )


def get_authenticated_user(request: HTTPConnection) -> UserDetails:
    """Ignore principal headers; identity must come from a verified bearer token."""
    cached_user = getattr(request.state, "authenticated_user", None)
    if isinstance(cached_user, UserDetails):
        return cached_user
    scheme, _, token = request.headers.get("authorization", "").partition(" ")
    if scheme.lower() != "bearer" or not token.strip():
        raise HTTPException(
            status_code=401,
            detail="Bearer access token required",
            headers={"WWW-Authenticate": "Bearer"},
        )
    user = authenticate_token(token.strip())
    request.state.authenticated_user = user
    return user
