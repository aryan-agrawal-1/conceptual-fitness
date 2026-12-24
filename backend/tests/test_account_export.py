from __future__ import annotations

from datetime import timedelta
from io import BytesIO
import json
from urllib.parse import parse_qs, urlparse
from uuid import uuid4
from zipfile import ZipFile

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import select

from app.core.security import token_digest, utcnow
from app.main import app
from app.models import (
    AppSession,
    ConnectionStatus,
    DailyContext,
    DailyScore,
    DeviceSyncProgress,
    HealthConnection,
    OAuthState,
    RawHealthRecord,
    ScoreStatus,
    SensitiveActionGrant,
    SignInIdentity,
    User,
    UserProfile,
)
from app.services.sensitive_actions import (
    SensitiveActionError,
    consume_sensitive_action_grant,
)
from app.services.oauth import complete_google_oauth, create_authorization_url
from tests.oauth_fakes import FakeGoogleClient, state_from


DEVICE_ID = f"test-device-{uuid4()}"


@pytest.fixture
def owner(make_user) -> User:
    return make_user("owner@example.com")


@pytest.fixture
def other(make_user) -> User:
    return make_user("other@example.com")


@pytest.fixture
def client(owner, signed_in) -> TestClient:
    return signed_in(owner)


@pytest.fixture
def grant(owner, verified_grant):
    def _grant(purpose: str = "export", session_id: str | None = None) -> str:
        return verified_grant(owner, purpose, device_id=DEVICE_ID, session_id=session_id)

    return _grant


@pytest.fixture
def request_export(client):
    def _request(categories: list[str], token: str, **fields):
        return client.post(
            "/account/export",
            json={
                "categories": categories,
                "sensitive_action_grant": token,
                "device_id": DEVICE_ID,
                **fields,
            },
        )

    return _request


def session_id_for(session, user: User) -> str:
    return session.scalar(select(AppSession.id).where(AppSession.user_id == user.id))


def test_sensitive_action_grant_is_user_purpose_expiry_and_replay_bound(
    session, owner, other, grant
) -> None:
    def consume(token: str, **changes) -> None:
        consume_sensitive_action_grant(
            session, token=token, **({"purpose": "export", "user_id": owner.id} | changes)
        )

    wrong_purpose = grant("delete_account")
    with pytest.raises(SensitiveActionError):
        consume(wrong_purpose)

    wrong_user = grant()
    with pytest.raises(SensitiveActionError):
        consume(wrong_user, user_id=other.id)

    wrong_device = grant()
    with pytest.raises(SensitiveActionError):
        consume(wrong_device, device_id="different-device-id-00000000")

    expired = grant()
    expired_row = session.scalar(
        select(SensitiveActionGrant).where(
            SensitiveActionGrant.token_hash == token_digest(expired)
        )
    )
    expired_row.expires_at = utcnow() - timedelta(seconds=1)
    session.commit()
    with pytest.raises(SensitiveActionError):
        consume(expired)

    one_time = grant()
    consume(one_time)
    with pytest.raises(SensitiveActionError):
        consume(one_time)


def test_sensitive_start_requires_session_and_requests_fresh_authentication(
    session, owner, client, device_key
) -> None:
    path = "/auth/google/sensitive-start-url"
    params = {
        "device_id": DEVICE_ID,
        "purpose": "enroll_device",
        "device_public_key": device_key.public_key,
    }

    assert TestClient(app).get(path, params=params).status_code == 401

    response = client.get(path, params=params)
    assert response.status_code == 200
    query = parse_qs(urlparse(response.json()["authorization_url"]).query)
    assert query["prompt"] == ["select_account"]
    assert query["scope"] == ["openid email profile"]
    assert "access_type" not in query
    assert "include_granted_scopes" not in query
    assert "max_age" not in query
    assert "claims" not in query
    state = session.scalar(select(OAuthState))
    assert state.user_id == owner.id
    assert state.purpose == "enroll_device"
    assert state.device_public_key == device_key.public_key
    assert state.source_session_id is not None


def test_export_is_selectable_scoped_documented_and_secret_free(
    session, owner, other, grant, request_export
) -> None:
    account = HealthConnection(
        user_id=owner.id,
        external_user_id="owner-health-id",
        status=ConnectionStatus.connected,
        granted_scopes=["health.read"],
        encrypted_refresh_token="must-not-export",
        last_error="must-not-export",
    )
    other_account = HealthConnection(
        user_id=other.id,
        external_user_id="other-health-id",
        status=ConnectionStatus.connected,
        granted_scopes=[],
    )
    session.add_all(
        [
            UserProfile(user_id=owner.id),
            UserProfile(user_id=other.id),
            account,
            other_account,
            DailyContext(
                user_id=owner.id,
                context_date=utcnow().date(),
                context_type="journal_note",
                value={"text": "private owner note"},
            ),
            DailyContext(
                user_id=other.id,
                context_date=utcnow().date(),
                context_type="journal_note",
                value={"text": "other user note"},
            ),
            DailyScore(
                user_id=owner.id,
                score_date=utcnow().date(),
                score_type="readiness",
                algorithm_version="v1",
                value=72,
                value_unit="score",
                status=ScoreStatus.scored,
            ),
        ]
    )
    session.commit()
    session.add(
        RawHealthRecord(
            user_id=owner.id,
            connection_id=account.id,
            data_type="steps",
            source_record_id="source-1",
            raw_json={"steps": 1234},
            content_hash="hash",
        )
    )
    apple_connection = HealthConnection(
        user_id=owner.id,
        provider="apple_health",
        status=ConnectionStatus.disconnected,
    )
    session.add_all([
        apple_connection,
        SignInIdentity(
            user_id=owner.id,
            provider="apple",
            subject="owner-apple-subject",
            encrypted_refresh_token="must-not-export",
        ),
    ])
    session.commit()
    session.add(
        DeviceSyncProgress(
            connection_id=apple_connection.id,
            data_type="HKQuantityTypeIdentifierHeartRate",
            phase="current",
            anchor="must-not-export",
        )
    )
    session.commit()

    response = request_export(
        ["health_and_workouts", "journal", "derived_insights", "personalization"],
        grant(session_id=session_id_for(session, owner)),
        local_insights=[
            {
                "date": "2026-09-19",
                "slot": "daytime",
                "kind": "dailyBrief",
                "text": "A cached on-device brief.",
                "generated_at": "2026-09-19T08:00:00Z",
            }
        ],
    )

    assert response.status_code == 200
    assert response.headers["content-type"] == "application/zip"
    with ZipFile(BytesIO(response.content)) as archive:
        assert set(archive.namelist()) == {
            "manifest.json",
            "journal.json",
            "derived_insights.json",
            "personalization.json",
            "health_and_workouts.json",
        }
        manifest = json.loads(archive.read("manifest.json"))
        assert manifest["schema_version"] == "1.0"
        assert manifest["selected_categories"] == [
            "derived_insights",
            "health_and_workouts",
            "journal",
            "personalization",
        ]
        journal = json.loads(archive.read("journal.json"))
        notes = journal["tables"]["daily_contexts"]
        assert [item["value"]["text"] for item in notes] == ["private owner note"]
        insights = json.loads(archive.read("derived_insights.json"))
        assert insights["tables"]["client_daily_insights"][0]["text"] == "A cached on-device brief."
        health = json.loads(archive.read("health_and_workouts.json"))
        assert health["tables"]["raw_health_records"][0]["raw_json"] == {"steps": 1234}
        personalization = archive.read("personalization.json").decode()
        assert "owner-health-id" in personalization
        assert "other-health-id" not in personalization
        tables = json.loads(personalization)["tables"]
        assert {item["provider"] for item in tables["health_connections"]} == {
            "google_health",
            "apple_health",
        }
        assert "owner-apple-subject" in {item["subject"] for item in tables["sign_in_identities"]}
        assert tables["device_sync_progress"][0]["data_type"] == "HKQuantityTypeIdentifierHeartRate"
        assert "must-not-export" not in personalization


def test_export_rejects_wrong_purpose_and_empty_selection(
    session, owner, grant, request_export
) -> None:
    session_id = session_id_for(session, owner)

    wrong_purpose = request_export(["journal"], grant("delete_account", session_id))
    assert wrong_purpose.status_code == 403

    legacy_unbound = request_export(["journal"], grant())
    assert legacy_unbound.status_code == 403

    empty = request_export([], grant(session_id=session_id))
    assert empty.status_code == 422


@pytest.mark.asyncio
async def test_enrollment_oauth_needs_same_google_account_but_not_auth_time(
    session, make_identity_user, device_key
) -> None:
    owner = make_identity_user("google", "google-sub", email="owner@example.com")
    url = create_authorization_url(
        session,
        device_id=DEVICE_ID,
        user_id=owner.id,
        purpose="enroll_device",
        device_public_key=device_key.public_key,
        source_session_id="legacy-session-id",
    )

    completion = await complete_google_oauth(
        session,
        code="auth-code",
        state=state_from(url),
        client=FakeGoogleClient(),
    )

    assert completion.user_id == owner.id
    assert completion.device_public_key == device_key.public_key
    assert completion.source_session_id == "legacy-session-id"
