from __future__ import annotations

import base64
import json
from typing import Any

import pytest

from app.google_health.client import (
    GoogleHealthAPIError,
    GoogleHealthClient,
    merge_verified_id_token_claims,
)


def test_verified_id_token_keeps_requested_auth_time_from_signed_payload() -> None:
    verified = {
        "iss": "https://accounts.google.com",
        "aud": "client-id",
        "sub": "subject",
        "exp": 1_800_000_000,
    }
    payload = {**verified, "auth_time": 1_799_999_900}
    encoded = base64.urlsafe_b64encode(json.dumps(payload).encode()).decode().rstrip("=")

    tokeninfo_claims = {**verified, "exp": str(verified["exp"])}
    assert merge_verified_id_token_claims(
        f"header.{encoded}.signature", tokeninfo_claims
    )["auth_time"] == 1_799_999_900

    with pytest.raises(GoogleHealthAPIError):
        merge_verified_id_token_claims(
            f"header.{encoded}.signature", {**tokeninfo_claims, "sub": "different-subject"}
        )


@pytest.mark.asyncio
async def test_roll_up_uses_physical_range_and_window_size(monkeypatch) -> None:
    client = GoogleHealthClient()
    captured: dict[str, Any] = {}

    async def fake_post_json(path: str, access_token: str, body: dict[str, Any]) -> dict[str, Any]:
        captured["path"] = path
        captured["access_token"] = access_token
        captured["body"] = body
        return {"rollupDataPoints": []}

    monkeypatch.setattr(client, "_post_json", fake_post_json)

    await client.roll_up(
        "total-calories",
        "access-token",
        start_time="2026-06-18T00:00:00Z",
        end_time="2026-06-19T00:00:00Z",
        window_size="3600s",
        page_size=24,
    )

    assert captured["path"] == "/users/me/dataTypes/total-calories/dataPoints:rollUp"
    assert captured["access_token"] == "access-token"
    assert captured["body"] == {
        "range": {
            "startTime": "2026-06-18T00:00:00Z",
            "endTime": "2026-06-19T00:00:00Z",
        },
        "windowSize": "3600s",
        "pageSize": 24,
    }
