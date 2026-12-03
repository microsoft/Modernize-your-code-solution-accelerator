"""Tests for auth_utils module."""

import base64
import json
import time
from unittest.mock import AsyncMock, MagicMock, patch

from backend.api.auth.auth_utils import (
    UserDetails,
    authenticate_token,
    get_authenticated_user,
    get_tenant_id,
)

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

from fastapi import FastAPI, HTTPException
from fastapi.testclient import TestClient

from jose import JWTError, jwk, jwt

import pytest

import requests

from starlette.requests import Request
from starlette.websockets import WebSocketDisconnect


class TestUserDetails:
    """Tests for UserDetails class."""

    def test_user_details_initialization(self):
        """Test UserDetails initialization with basic data."""
        user_data = {
            "user_principal_id": "test-user-id",
            "user_name": "Test User",
            "auth_provider": "azure",
            "auth_token": "test-token",
        }

        user = UserDetails(user_data)

        assert user.user_principal_id == "test-user-id"
        assert user.user_name == "Test User"
        assert user.auth_provider == "azure"
        assert user.auth_token == "test-token"
        assert user.tenant_id is None

    def test_user_details_with_client_principal(self):
        """Test UserDetails initialization with client principal."""
        tenant_id = "test-tenant-id"
        client_principal = base64.b64encode(
            json.dumps({"tid": tenant_id}).encode()
        ).decode()

        user_data = {
            "user_principal_id": "test-user-id",
            "client_principal_b64": client_principal,
        }

        user = UserDetails(user_data)

        assert user.user_principal_id == "test-user-id"
        assert user.tenant_id == tenant_id

    def test_user_details_with_placeholder_principal(self):
        """Test UserDetails with placeholder client principal."""
        user_data = {
            "user_principal_id": "test-user-id",
            "client_principal_b64": "your_base_64_encoded_token",
        }

        user = UserDetails(user_data)

        assert user.tenant_id is None

    def test_user_details_missing_fields(self):
        """Test UserDetails with missing fields."""
        user_data = {}

        user = UserDetails(user_data)

        assert user.user_principal_id is None
        assert user.user_name is None
        assert user.auth_provider is None


class TestGetTenantId:
    """Tests for get_tenant_id function."""

    def test_get_tenant_id_success(self):
        """Test successful tenant ID extraction."""
        tenant_id = "my-tenant-id"
        encoded = base64.b64encode(json.dumps({"tid": tenant_id}).encode()).decode()

        result = get_tenant_id(encoded)

        assert result == tenant_id

    def test_get_tenant_id_missing_tid(self):
        """Test extraction when tid is missing."""
        encoded = base64.b64encode(json.dumps({"other": "data"}).encode()).decode()

        result = get_tenant_id(encoded)

        assert result == ""

    def test_get_tenant_id_invalid_base64(self):
        """Test extraction with invalid base64."""
        result = get_tenant_id("not-valid-base64!!!")

        assert result == ""

    def test_get_tenant_id_invalid_json(self):
        """Test extraction with invalid JSON."""
        encoded = base64.b64encode(b"not valid json").decode()

        result = get_tenant_id(encoded)

        assert result == ""


TENANT_ID = "11111111-1111-4111-8111-111111111111"
API_ID = "22222222-2222-4222-8222-222222222222"
USER_ID = "33333333-3333-4333-8333-333333333333"


@pytest.fixture
def signed_token(monkeypatch):
    """Generate signed tokens locally without contacting Entra."""
    monkeypatch.setenv("ENTRA_TENANT_ID", TENANT_ID)
    monkeypatch.setenv("ENTRA_API_CLIENT_ID", API_ID)
    private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    private_pem = private_key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    )
    public_pem = private_key.public_key().public_bytes(
        serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo,
    )
    key = jwk.construct(public_pem.decode(), "RS256").to_dict()
    key["kid"] = "test-key"
    response = MagicMock()
    response.json.return_value = {"keys": [key]}
    monkeypatch.setattr(requests, "get", MagicMock(return_value=response))
    # The existing tests and routes use both backend.* and top-level imports.
    for module in ("backend.api.auth.auth_utils", "api.auth.auth_utils"):
        for name, value in {
            "_jwks_keys": {}, "_jwks_tenant": None,
            "_jwks_fetched_at": None, "_jwks_attempted_at": None,
        }.items():
            monkeypatch.setattr(f"{module}.{name}", value)

    def sign(overrides=None):
        now = int(time.time())
        claims = {
            "iss": f"https://login.microsoftonline.com/{TENANT_ID}/v2.0",
            "aud": API_ID, "tid": TENANT_ID, "ver": "2.0", "oid": USER_ID,
            "scp": "access_as_user", "iat": now, "nbf": now - 1, "exp": now + 300,
        }
        claims.update(overrides or {})
        return jwt.encode(claims, private_pem, algorithm="RS256", headers={"kid": "test-key"})

    return sign


@pytest.mark.parametrize("headers", [
    [], [(b"x-ms-client-principal-id", USER_ID.encode())],
    [(b"authorization", b"Basic forged")], [(b"authorization", b"Bearer ")],
])
def test_missing_token_rejected(headers):
    with pytest.raises(HTTPException) as error:
        get_authenticated_user(Request({"type": "http", "headers": headers}))
    assert error.value.status_code == 401


def test_identity_comes_from_signed_token(signed_token):
    request = Request({"type": "http", "headers": [
        (b"authorization", f"Bearer {signed_token()}".encode()),
        (b"x-ms-client-principal-id", b"victim"),
    ]})
    user = get_authenticated_user(request)
    assert user.user_principal_id == USER_ID
    assert user.tenant_id == TENANT_ID


@pytest.mark.parametrize("claims", [
    {"aud": "https://graph.microsoft.com"}, {"iss": "https://attacker.invalid"},
    {"tid": "44444444-4444-4444-8444-444444444444"}, {"exp": 1},
    {"nbf": 4102444800}, {"scp": "User.Read"}, {"scp": None},
    {"oid": None}, {"ver": "1.0"}, {"exp": None}, {"nbf": None},
])
def test_invalid_claims_rejected(signed_token, claims):
    with pytest.raises(HTTPException) as error:
        authenticate_token(signed_token(claims))
    assert error.value.status_code == 401


def test_signature_tampering_rejected(signed_token):
    header, payload, signature = signed_token().split(".")
    claims = json.loads(base64.urlsafe_b64decode(payload + "=="))
    claims["oid"] = "44444444-4444-4444-8444-444444444444"
    forged = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    with pytest.raises(HTTPException) as error:
        authenticate_token(f"{header}.{forged}.{signature}")
    assert error.value.status_code == 401


def test_missing_configuration_fails_closed(monkeypatch):
    monkeypatch.delenv("ENTRA_TENANT_ID", raising=False)
    with pytest.raises(HTTPException) as error:
        authenticate_token("forged")
    assert error.value.status_code == 503


def test_unknown_key_requests_are_refresh_limited(monkeypatch):
    import backend.api.auth.auth_utils as auth
    for name, value in {
        "_jwks_keys": {}, "_jwks_tenant": TENANT_ID,
        "_jwks_fetched_at": None, "_jwks_attempted_at": None,
    }.items():
        monkeypatch.setattr(auth, name, value)
    response = MagicMock()
    response.json.return_value = {"keys": [{"kid": "known"}]}
    with patch.object(auth.requests, "get", return_value=response) as fetch, patch.object(
        auth.time, "monotonic", return_value=100
    ):
        for kid in ["forged-1", "forged-2"]:
            with pytest.raises(JWTError):
                auth._get_signing_key(TENANT_ID, kid)
        fetch.assert_called_once()
    with patch.object(auth.requests, "get", return_value=response) as fetch, patch.object(
        auth.time, "monotonic", return_value=161
    ):
        with pytest.raises(JWTError):
            auth._get_signing_key(TENANT_ID, "forged-3")
        fetch.assert_called_once()


def test_signing_key_outage_fails_closed_and_limits_retries(monkeypatch):
    import backend.api.auth.auth_utils as auth
    for name, value in {
        "_jwks_keys": {}, "_jwks_tenant": TENANT_ID,
        "_jwks_fetched_at": None, "_jwks_attempted_at": None,
    }.items():
        monkeypatch.setattr(auth, name, value)
    with patch.object(auth.requests, "get", side_effect=requests.RequestException) as fetch, patch.object(
        auth.time, "monotonic", return_value=100
    ):
        for _ in range(2):
            with pytest.raises(HTTPException) as error:
                auth._get_signing_key(TENANT_ID, "key")
            assert error.value.status_code == 503
        fetch.assert_called_once()


def test_wrong_algorithm_rejected_without_key_lookup(signed_token):
    token = jwt.encode({"oid": USER_ID}, "forged-secret", algorithm="HS256", headers={"kid": "test-key"})
    with pytest.raises(HTTPException) as error:
        authenticate_token(token)
    assert error.value.status_code == 401
    requests.get.assert_not_called()


@pytest.fixture
def api_client():
    from backend.api.api_routes import router
    app = FastAPI()
    app.include_router(router, prefix="/api")
    with TestClient(app) as client:
        yield client


@pytest.mark.parametrize("method,path", [
    ("GET", "/batch-history"), ("GET", f"/batch-summary/{USER_ID}"),
    ("GET", f"/batch-story/{USER_ID}"), ("GET", f"/file/{USER_ID}"),
    ("GET", f"/download/x?batch_id={USER_ID}"), ("DELETE", "/delete_all"),
    ("DELETE", f"/delete-file/{USER_ID}"), ("DELETE", f"/delete-batch/{USER_ID}"),
    ("POST", "/start-processing"), ("POST", "/upload"),
])
def test_http_routes_reject_forged_identity_before_services(api_client, method, path):
    with patch("backend.api.api_routes.BatchService") as service:
        response = api_client.request(method, "/api" + path, headers={
            "x-ms-client-principal-id": USER_ID,
        })
    assert response.status_code == 401
    service.assert_not_called()


def test_processing_requires_batch_ownership(api_client, signed_token):
    with patch("backend.api.api_routes.BatchService") as factory, patch(
        "backend.api.api_routes.process_batch_async", new_callable=AsyncMock
    ) as process:
        service = AsyncMock()
        service.is_valid_uuid = MagicMock(return_value=True)
        service.get_batch.return_value = None
        factory.return_value = service
        response = api_client.post("/api/start-processing", json={
            "batch_id": USER_ID, "translate_from": "informix", "translate_to": "tsql",
        }, headers={"Authorization": f"Bearer {signed_token()}"})
    assert response.status_code == 404
    process.assert_not_awaited()


@pytest.mark.parametrize("credentials,owned", [("missing", True), ("invalid", True), ("valid", False)])
def test_websocket_denies_unauthorized_handshake(api_client, signed_token, credentials, owned):
    from backend.api.api_routes import app_connection_manager
    with patch("backend.api.api_routes.BatchService") as factory:
        service = AsyncMock()
        service.is_valid_uuid = MagicMock(return_value=True)
        service.get_batch.return_value = {"batch": {}} if owned else None
        factory.return_value = service
        protocols = [] if credentials == "missing" else [
            "access_token", signed_token() if credentials == "valid" else "forged",
        ]
        with pytest.raises(WebSocketDisconnect):
            with api_client.websocket_connect(f"/api/socket/{USER_ID}", subprotocols=protocols):
                pytest.fail("Unauthorized handshake was accepted")
        assert app_connection_manager.get_connection(USER_ID) is None


def test_duplicate_websocket_preserves_original(api_client, signed_token):
    from backend.api.api_routes import app_connection_manager
    protocols = ["access_token", signed_token()]
    with patch("backend.api.api_routes.BatchService") as factory:
        service = AsyncMock()
        service.is_valid_uuid = MagicMock(return_value=True)
        service.get_batch.return_value = {"batch": {}}
        factory.return_value = service
        with api_client.websocket_connect(f"/api/socket/{USER_ID}", subprotocols=protocols) as first:
            assert first.accepted_subprotocol == "access_token"
            original = app_connection_manager.get_connection(USER_ID)
            with pytest.raises(WebSocketDisconnect):
                with api_client.websocket_connect(f"/api/socket/{USER_ID}", subprotocols=protocols):
                    pytest.fail("Duplicate subscription was accepted")
            assert app_connection_manager.get_connection(USER_ID) is original
    assert app_connection_manager.get_connection(USER_ID) is None
