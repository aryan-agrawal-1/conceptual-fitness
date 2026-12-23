from __future__ import annotations

from datetime import timedelta
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, event, select
from sqlalchemy.orm import Session

from app.core.security import encrypt_secret, utcnow
from app.db.session import Base
from app.main import app
from app.models import (
    AppAccessToken,
    AppSession,
    ConnectionStatus,
    DailySummary,
    HealthConnection,
    MetricSample,
    RawHealthRecord,
    SensitiveActionGrant,
    SignInIdentity,
    User,
    UserProfile,
    Workout,
)
from app.services.account_deletion import (
    DELETION_GRACE_PERIOD,
    purge_due_accounts,
    schedule_account_deletion,
)
from app.services.account_recovery import AccountRecoveryError, recover_account
from app.services.app_auth import (
    AppAuthError,
    create_app_auth_code,
    create_session_for_device,
    device_id_digest,
    exchange_auth_code,
)
from app.services.device_keys import recovery_transcript
from app.services.sensitive_actions import (
    create_sensitive_action_challenge,
)
from app.services.sync import sync_google_health_range


DEVICE_ID = f"deletion-test-device-{uuid4()}"


def health_connection(user: User, **fields) -> HealthConnection:
    values = {
        "status": ConnectionStatus.connected,
        "encrypted_refresh_token": encrypt_secret("provider-token"),
    }
    return HealthConnection(user_id=user.id, **(values | fields))


@pytest.fixture
def due_user(make_user) -> User:
    now = utcnow()
    return make_user(deletion_requested_at=now - DELETION_GRACE_PERIOD, deletion_scheduled_for=now)


def request_deletion(client: TestClient, grant: str, *, confirmation="DELETE", device_id=DEVICE_ID):
    return client.post(
        "/account/deletion",
        json={
            "confirmation": confirmation,
            "sensitive_action_grant": grant,
            "device_id": device_id,
        },
    )


def request_recovery(client: TestClient, grant: str, device_key):
    return client.post(
        "/account/deletion/recover",
        json={
            "sensitive_action_grant": grant,
            "device_id": DEVICE_ID,
            "signature": device_key.sign(recovery_transcript(grant, DEVICE_ID)),
        },
    )


def recovery_grant(session, user: User, device_key) -> str:
    return create_sensitive_action_challenge(
        session,
        user_id=user.id,
        device_id_hash=device_id_digest(DEVICE_ID),
        purpose="recover_deletion",
        device_public_key=device_key.public_key,
    )


def app_code(session, user: User) -> str:
    return create_app_auth_code(
        session, user_id=user.id, device_id_hash=device_id_digest(DEVICE_ID)
    )


def test_every_user_foreign_key_cascades_on_permanent_erasure() -> None:
    user_foreign_keys = [
        foreign_key
        for table in Base.metadata.tables.values()
        for foreign_key in table.foreign_keys
        if foreign_key.target_fullname == "users.id"
    ]

    assert user_foreign_keys
    assert all(foreign_key.ondelete == "CASCADE" for foreign_key in user_foreign_keys)


def test_schedule_revokes_access_and_can_recover_during_grace_period(session, make_user) -> None:
    now = utcnow()
    user = make_user()
    account = health_connection(user)
    app_session = AppSession(
        user_id=user.id,
        device_id_hash="device",
        expires_at=now + timedelta(days=30),
    )
    session.add_all([account, app_session])
    session.flush()
    access = AppAccessToken(
        session_id=app_session.id,
        user_id=user.id,
        token_hash="access",
        expires_at=now + timedelta(minutes=15),
    )
    session.add(access)
    session.commit()

    scheduled = schedule_account_deletion(session, user, now=now)

    assert scheduled.deletion_requested_at == now.replace(tzinfo=None)
    assert scheduled.deletion_scheduled_for == (now + DELETION_GRACE_PERIOD).replace(tzinfo=None)
    assert app_session.revoked_at is not None
    session.refresh(access)
    assert access.revoked_at is not None
    assert account.status == ConnectionStatus.disconnected
    assert account.encrypted_refresh_token is not None

    rescheduled = schedule_account_deletion(session, user, now=now + timedelta(days=1))
    assert rescheduled.deletion_requested_at == now.replace(tzinfo=None)
    assert rescheduled.deletion_scheduled_for == (now + DELETION_GRACE_PERIOD).replace(tzinfo=None)

    recovered = recover_account(session, user, now=now + timedelta(days=13))

    assert recovered.deletion_requested_at is None
    assert recovered.deletion_scheduled_for is None
    assert app_session.revoked_at is not None
    session.refresh(account)
    assert account.status == ConnectionStatus.connected


def test_recovery_fails_at_deadline(session, make_user) -> None:
    now = utcnow()
    user = make_user(
        deletion_requested_at=now - DELETION_GRACE_PERIOD, deletion_scheduled_for=now
    )

    with pytest.raises(AccountRecoveryError, match="period has ended"):
        recover_account(session, user, now=now)


@pytest.mark.parametrize("session_source", ["sign_in", "recovery"])
def test_session_creation_rechecks_deletion_after_another_session_schedules_it(
    session, make_user, session_source
) -> None:
    user = make_user()
    code = app_code(session, user)

    with Session(session.get_bind()) as deletion_session:
        schedule_account_deletion(deletion_session, deletion_session.get(User, user.id))

    assert user.deletion_scheduled_for is None
    with pytest.raises(AppAuthError):
        if session_source == "sign_in":
            exchange_auth_code(session, code=code, device_id=DEVICE_ID)
        else:
            create_session_for_device(session, user_id=user.id, device_id=DEVICE_ID)
    session.rollback()

    assert session.scalar(select(AppSession).where(AppSession.user_id == user.id)) is None


def test_deletion_routes_revoke_old_access_and_issue_only_a_fresh_recovery_session(
    session, make_user, verified_grant, device_key
) -> None:
    user = make_user("delete@example.com")
    account = health_connection(user)
    session.add(account)
    session.commit()
    old_tokens = exchange_auth_code(session, code=app_code(session, user), device_id=DEVICE_ID)
    client = TestClient(app)
    old_client = TestClient(app, headers={"Authorization": f"Bearer {old_tokens.access_token}"})
    delete_grant = verified_grant(
        user, "delete_account", device_id=DEVICE_ID, session_id=old_tokens.session_id
    )

    scheduled = request_deletion(old_client, delete_grant)

    assert scheduled.status_code == 200
    assert scheduled.json()["status"] == "pending"
    assert scheduled.json()["scheduled_for"] is not None
    assert old_client.get("/auth/me").status_code == 401
    assert client.post(
        "/auth/refresh",
        json={"refresh_token": old_tokens.refresh_token, "device_id": DEVICE_ID},
    ).status_code == 401

    normal_code = app_code(session, user)
    assert client.post(
        "/auth/exchange",
        json={"code": normal_code, "device_id": DEVICE_ID},
    ).status_code == 401

    recovered = request_recovery(client, recovery_grant(session, user, device_key), device_key)

    assert recovered.status_code == 200
    assert recovered.json()["status"] == "recovered"
    fresh_headers = {"Authorization": f"Bearer {recovered.json()['access_token']}"}
    assert client.get("/auth/me", headers=fresh_headers).status_code == 200
    assert old_client.get("/auth/me").status_code == 401
    fresh_session = session.scalar(
        select(AppSession).where(AppSession.id == recovered.json().get("session_id"))
    )
    if fresh_session is None:
        fresh_session = session.scalars(
            select(AppSession).where(AppSession.user_id == user.id).order_by(AppSession.created_at.desc())
        ).first()
    assert fresh_session.device_public_key == device_key.public_key
    session.refresh(account)
    assert account.status == ConnectionStatus.connected


def test_schedule_requires_exact_confirmation_and_matching_grant_device(
    session, make_user, signed_in, verified_grant
) -> None:
    user = make_user()
    client = signed_in(user, device_id=DEVICE_ID)

    invalid_confirmation = request_deletion(client, "unused", confirmation="delete")
    assert invalid_confirmation.status_code == 422

    app_session = session.scalar(select(AppSession).where(AppSession.user_id == user.id))
    export_grant = verified_grant(
        user, "export", device_id=DEVICE_ID, session_id=app_session.id
    )
    wrong_purpose = request_deletion(client, export_grant)
    assert wrong_purpose.status_code == 403

    delete_grant = verified_grant(
        user, "delete_account", device_id=DEVICE_ID, session_id=app_session.id
    )
    wrong_device = request_deletion(client, delete_grant, device_id="different-device-0000000")
    assert wrong_device.status_code == 403


def test_expired_recovery_grant_is_rejected_without_authentication(
    session, make_user, device_key
) -> None:
    now = utcnow()
    user = make_user(deletion_requested_at=now, deletion_scheduled_for=now + DELETION_GRACE_PERIOD)
    token = recovery_grant(session, user, device_key)
    grant = session.scalar(select(SensitiveActionGrant).where(SensitiveActionGrant.user_id == user.id))
    grant.expires_at = now - timedelta(seconds=1)
    session.add(grant)
    session.commit()

    response = request_recovery(TestClient(app), token, device_key)

    assert response.status_code == 403


@pytest.mark.asyncio
async def test_purge_waits_until_the_exact_deadline(session, make_user) -> None:
    now = utcnow()
    user = make_user(deletion_requested_at=now, deletion_scheduled_for=now + timedelta(microseconds=1))

    result = await purge_due_accounts(session, now=now, google_client=StubGoogleClient())

    assert result == {"purged": 0, "failed": 0, "revocation_failed": 0}
    assert session.get(User, user.id) is not None


@pytest.mark.asyncio
async def test_in_flight_sync_cannot_reconnect_a_pending_account(session, make_user) -> None:
    now = utcnow()
    user = make_user()
    account = health_connection(user)
    session.add(account)
    session.commit()
    client = DeletingDuringRefreshClient(session, user)

    with pytest.raises(RuntimeError, match="not connected"):
        await sync_google_health_range(
            session,
            account=account,
            start=now.date(),
            end=now.date(),
            data_types=(),
            client=client,
        )

    session.refresh(account)
    assert account.status == ConnectionStatus.disconnected


@pytest.mark.asyncio
async def test_due_purge_revokes_provider_and_cascades_current_user_data() -> None:
    engine = create_engine("sqlite://")

    @event.listens_for(engine, "connect")
    def enable_foreign_keys(connection, connection_record) -> None:
        del connection_record
        connection.execute("PRAGMA foreign_keys=ON")

    Base.metadata.create_all(engine)
    session = Session(engine)
    now = utcnow()
    user = User(deletion_requested_at=now - DELETION_GRACE_PERIOD, deletion_scheduled_for=now)
    session.add(user)
    session.flush()
    account = health_connection(user, status=ConnectionStatus.disconnected)
    session.add_all([account, UserProfile(user_id=user.id)])
    session.flush()
    raw = RawHealthRecord(
        user_id=user.id,
        connection_id=account.id,
        data_type="heart-rate",
        source_record_id="source",
        raw_json={},
        content_hash="hash",
    )
    session.add(raw)
    session.flush()
    session.add_all([
        MetricSample(
            user_id=user.id,
            raw_record_id=raw.id,
            metric="heart_rate",
            observed_at=now,
            value=60,
            unit="bpm",
        ),
        Workout(
            user_id=user.id,
            raw_record_id=raw.id,
            start_time=now,
            end_time=now,
            raw_summary={},
        ),
        DailySummary(user_id=user.id, summary_date=now.date()),
    ])
    session.commit()
    client = StubGoogleClient()

    result = await purge_due_accounts(session, now=now, google_client=client)

    assert result == {"purged": 1, "failed": 0, "revocation_failed": 0}
    assert client.revoked == ["provider-token"]
    assert session.get(User, user.id) is None
    for model in (UserProfile, HealthConnection, RawHealthRecord, MetricSample, Workout, DailySummary):
        assert session.scalar(select(model).limit(1)) is None
    session.close()


@pytest.mark.asyncio
async def test_provider_failure_does_not_delay_local_erasure(session, due_user) -> None:
    session.add(health_connection(due_user, status=ConnectionStatus.disconnected))
    session.commit()

    result = await purge_due_accounts(
        session, now=due_user.deletion_scheduled_for, google_client=FailingGoogleClient()
    )

    assert result == {"purged": 1, "failed": 0, "revocation_failed": 1}
    assert session.get(User, due_user.id) is None


def test_recovery_restores_the_apple_health_connection_it_paused(session, make_user) -> None:
    now = utcnow()
    user = make_user()
    earlier = HealthConnection(
        user_id=user.id,
        provider="google_health",
        status=ConnectionStatus.disconnected,
        encrypted_refresh_token=encrypt_secret("old-provider-token"),
        connected_at=now - timedelta(days=30),
        disconnected_at=now - timedelta(days=10),
    )
    apple = HealthConnection(
        user_id=user.id,
        provider="apple_health",
        status=ConnectionStatus.connected,
        connected_at=now - timedelta(days=9),
    )
    session.add_all([earlier, apple])
    session.commit()

    schedule_account_deletion(session, user, now=now)
    session.refresh(earlier)
    assert earlier.disconnected_at == (now - timedelta(days=10)).replace(tzinfo=None)
    assert apple.status == ConnectionStatus.disconnected

    recover_account(session, user, now=now + timedelta(days=2))

    session.refresh(apple)
    session.refresh(earlier)
    assert apple.status == ConnectionStatus.connected
    assert earlier.status == ConnectionStatus.disconnected


@pytest.mark.asyncio
async def test_purge_revokes_every_sign_in_provider_token(session, due_user) -> None:
    session.add_all([
        health_connection(
            due_user,
            status=ConnectionStatus.disconnected,
            encrypted_refresh_token=encrypt_secret("health-token"),
        ),
        SignInIdentity(
            user_id=due_user.id,
            provider="google",
            subject="google-subject",
            encrypted_refresh_token=encrypt_secret("google-sign-in-token"),
        ),
        SignInIdentity(
            user_id=due_user.id,
            provider="apple",
            subject="apple-subject",
            encrypted_refresh_token=encrypt_secret("apple-sign-in-token"),
        ),
    ])
    session.commit()
    google = StubGoogleClient()
    apple = StubGoogleClient()

    result = await purge_due_accounts(
        session, now=due_user.deletion_scheduled_for, google_client=google, apple_client=apple
    )

    assert result == {"purged": 1, "failed": 0, "revocation_failed": 0}
    assert sorted(google.revoked) == ["google-sign-in-token", "health-token"]
    assert apple.revoked == ["apple-sign-in-token"]


class StubGoogleClient:
    def __init__(self) -> None:
        self.revoked: list[str] = []

    async def revoke_token(self, token: str) -> None:
        self.revoked.append(token)


class FailingGoogleClient:
    async def revoke_token(self, token: str) -> None:
        del token
        raise RuntimeError("provider unavailable")


class DeletingDuringRefreshClient:
    def __init__(self, session: Session, user: User) -> None:
        self.session = session
        self.user = user

    async def refresh_access_token(self, token: str) -> dict[str, str]:
        del token
        schedule_account_deletion(self.session, self.user)
        return {"access_token": "unused"}
