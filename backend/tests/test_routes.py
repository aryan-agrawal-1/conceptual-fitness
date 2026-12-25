from __future__ import annotations

from datetime import timedelta

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import select

from app.core.security import utcnow
from app.main import app
from app.models import AppAccessToken, AppSession, User


def test_healthz() -> None:
    client = TestClient(app)
    response = client.get("/healthz")
    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


@pytest.mark.parametrize(
    ("model", "field", "offset"),
    [
        (AppAccessToken, "expires_at", timedelta(seconds=-1)),
        (AppAccessToken, "revoked_at", timedelta()),
        (AppSession, "expires_at", timedelta(seconds=-1)),
        (AppSession, "revoked_at", timedelta()),
        (User, "deletion_scheduled_for", timedelta(days=7)),
    ],
)
def test_every_request_checks_token_session_and_account_state(
    session, make_user, auth_headers, model, field, offset
) -> None:
    user = make_user()
    headers = auth_headers(user)
    client = TestClient(app)
    assert client.get("/profile", headers=headers).status_code == 200

    setattr(session.scalar(select(model)), field, utcnow() + offset)
    session.commit()

    assert client.get("/profile", headers=headers).status_code == 401


def test_session_last_used_time_is_refreshed_at_most_once_a_minute(session, make_user, auth_headers) -> None:
    user = make_user()
    headers = auth_headers(user)
    client = TestClient(app)
    app_session = session.scalar(select(AppSession))

    def last_used_after_request(age):
        app_session.last_used_at = stored = utcnow() - age
        session.commit()
        client.get("/profile", headers=headers)
        session.refresh(app_session)
        return app_session.last_used_at.replace(tzinfo=None) - stored.replace(tzinfo=None)

    assert last_used_after_request(timedelta(seconds=20)) == timedelta()
    assert last_used_after_request(timedelta(seconds=90)) >= timedelta(seconds=90)
