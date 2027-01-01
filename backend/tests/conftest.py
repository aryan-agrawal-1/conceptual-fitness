from __future__ import annotations

import os
import base64
import time
from collections.abc import Generator
from dataclasses import dataclass
from datetime import timedelta
from pathlib import Path

import httpx
import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from fastapi.testclient import TestClient
from sqlalchemy import event


APPLE_TEST_KEY = ec.generate_private_key(ec.SECP256R1())
TEST_WORKER = os.environ.get("PYTEST_XDIST_WORKER", "main")
TEST_DATABASE = Path(__file__).with_name(f"{TEST_WORKER}.sqlite3")

os.environ.update(
    {
        "TZ": "UTC",
        "APPLE_CLIENT_ID": "com.example.conceptualfitness",
        "APPLE_TEAM_ID": "TEAMID1234",
        "APPLE_KEY_ID": "KEYID12345",
        "APPLE_PRIVATE_KEY": APPLE_TEST_KEY.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        ).decode(),
        "APP_ENV": "test",
        "IOS_DEEP_LINK_REDIRECT": "healthapp://auth/callback",
        "DATABASE_URL": f"sqlite:///{TEST_DATABASE}",
        "REDIS_URL": "redis://localhost:6379/15",
        "GOOGLE_HEALTH_CLIENT_ID": "test-client-id.apps.googleusercontent.com",
        "GOOGLE_HEALTH_CLIENT_SECRET": "test-client-secret",
        "GOOGLE_HEALTH_REDIRECT_URI": "http://localhost:8000/auth/google/callback",
        "GOOGLE_HEALTH_API_TIMEOUT_SECONDS": "30",
        "TOKEN_ENCRYPTION_KEY": "YWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWE=",
        "JOURNAL_ENCRYPTION_KEY": "YmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmI=",
        "SESSION_SECRET_KEY": "test-session-secret",
        "ACCESS_TOKEN_TTL_MINUTES": "15",
        "REFRESH_TOKEN_TTL_DAYS": "30",
        "APP_AUTH_CODE_TTL_MINUTES": "5",
        "CELERY_TIMEZONE": "UTC",
        "CELERY_SYNC_HOUR": "*",
        "CELERY_SYNC_MINUTE": "0",
        "GOOGLE_HEALTH_SYNC_FRESHNESS_MINUTES": "15",
        "FOODDATA_CENTRAL_API_KEY": "test-usda-key",
    }
)
time.tzset()

from app.core.security import generate_app_token, token_digest, utcnow  # noqa: E402
from app.db.session import Base, SessionLocal, engine  # noqa: E402
from app.main import app  # noqa: E402
from app.models import SensitiveActionGrant, SignInIdentity, User, UserProfile  # noqa: E402
from app.services.app_auth import create_app_auth_code, exchange_auth_code  # noqa: E402


@dataclass
class TestDeviceKey:
    private_key: ec.EllipticCurvePrivateKey

    @property
    def public_key(self) -> str:
        raw = self.private_key.public_key().public_bytes(
            serialization.Encoding.X962,
            serialization.PublicFormat.UncompressedPoint,
        )
        return base64.b64encode(raw).decode("ascii")

    def sign(self, transcript: bytes) -> str:
        signature = self.private_key.sign(transcript, ec.ECDSA(hashes.SHA256()))
        return base64.b64encode(signature).decode("ascii")


@event.listens_for(engine, "connect")
def skip_disk_flushes(dbapi_connection, connection_record) -> None:
    del connection_record
    dbapi_connection.execute("PRAGMA synchronous=OFF")
    dbapi_connection.execute("PRAGMA journal_mode=MEMORY")


@pytest.fixture(scope="session")
def database_tables() -> Generator[None, None, None]:
    Base.metadata.drop_all(bind=engine)
    Base.metadata.create_all(bind=engine)
    yield
    Base.metadata.drop_all(bind=engine)


@pytest.fixture(autouse=True)
def database(database_tables) -> Generator[None, None, None]:
    yield
    with engine.begin() as connection:
        for table in reversed(Base.metadata.sorted_tables):
            connection.execute(table.delete())


@pytest.fixture(autouse=True)
def queued_analyses(monkeypatch) -> list:
    from app.api.routes import journal as journal_routes

    queued = []
    monkeypatch.setattr(journal_routes, "enqueue_analysis_after_changes",
                        lambda user_id, revision: queued.append((user_id, revision)) or True)
    return queued


class FakeGoogleApi:
    def __init__(self) -> None:
        self.pages: list[dict] = []
        self.requests: list[httpx.Request] = []

    def respond(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        if request.url.path == "/token":
            return httpx.Response(200, json={"access_token": "access-token"})
        return httpx.Response(200, json=self.pages.pop(0) if self.pages else {})


@pytest.fixture
def google_api(monkeypatch) -> FakeGoogleApi:
    api = FakeGoogleApi()

    async def respond(transport, request):
        return api.respond(request)

    monkeypatch.setattr(httpx.AsyncHTTPTransport, "handle_async_request", respond)
    return api


@pytest.fixture
def session() -> Generator:
    with SessionLocal() as db:
        yield db


@pytest.fixture
def executed_statements() -> Generator[list[str], None, None]:
    statements = []

    def record(connection, cursor, statement, parameters, context, executemany):
        statements.append(statement)

    event.listen(engine, "after_cursor_execute", record)
    yield statements
    event.remove(engine, "after_cursor_execute", record)


@pytest.fixture
def device_key() -> TestDeviceKey:
    return TestDeviceKey(ec.generate_private_key(ec.SECP256R1()))


@pytest.fixture
def auth_headers(session):
    def _headers(user, *, device_id: str = "test-device-id-000000000000") -> dict[str, str]:
        code = create_app_auth_code(
            session,
            user_id=user.id,
            device_id_hash=token_digest(device_id),
        )
        token_pair = exchange_auth_code(session, code=code, device_id=device_id)
        return {"Authorization": f"Bearer {token_pair.access_token}"}

    return _headers


@pytest.fixture
def signed_in(auth_headers):
    def _client(user, **options) -> TestClient:
        return TestClient(app, headers=auth_headers(user, **options))

    return _client


@pytest.fixture
def make_user(session):
    def _user(email: str | None = None, *, profile: dict | None = None, **fields) -> User:
        user = User(email=email, **fields)
        session.add(user)
        session.flush()
        if profile is not None:
            session.add(UserProfile(user_id=user.id, **profile))
        session.commit()
        return user

    return _user


@pytest.fixture
def make_identity_user(session, make_user):
    def _user(provider: str, subject: str, *, token: str | None = None, **fields) -> User:
        user = make_user(**fields)
        session.add(
            SignInIdentity(
                user_id=user.id,
                provider=provider,
                subject=subject,
                encrypted_refresh_token=token,
            )
        )
        session.commit()
        return user

    return _user


@pytest.fixture
def verified_grant(session):
    def _grant(user, purpose: str, *, device_id: str, session_id: str | None = None) -> str:
        token = generate_app_token()
        session.add(
            SensitiveActionGrant(
                user_id=user.id,
                device_id_hash=token_digest(device_id),
                session_id=session_id,
                purpose=purpose,
                token_hash=token_digest(token),
                expires_at=utcnow() + timedelta(minutes=5),
                verified_at=utcnow(),
            )
        )
        session.commit()
        return token

    return _grant
