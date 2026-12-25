from __future__ import annotations

import base64
import json
from typing import Any

import pytest

from app.google_health.client import (
    GoogleHealthAPIError,
    GoogleHealthClient,
    check_id_token_claims,
)


def test_id_token_must_match_the_verified_claims() -> None:
    payload = {
        "iss": "https://accounts.google.com",
        "aud": "client-id",
        "sub": "subject",
        "exp": 1_800_000_000,
    }
    encoded = base64.urlsafe_b64encode(json.dumps(payload).encode()).decode().rstrip("=")
    verified = {**payload, "exp": str(payload["exp"])}

    check_id_token_claims(f"header.{encoded}.signature", verified)
    with pytest.raises(GoogleHealthAPIError):
        check_id_token_claims(
            f"header.{encoded}.signature", {**verified, "sub": "different-subject"}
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


@pytest.mark.asyncio
async def test_data_point_pages_follow_the_page_token(google_api) -> None:
    google_api.pages = [
        {"dataPoints": [{"name": "first"}], "nextPageToken": "page-2"},
        {"dataPoints": [{"name": "second"}]},
    ]

    pages = [
        page
        async for page in GoogleHealthClient().iter_data_point_pages_with_tokens(
            "sleep", "access-token", filter_expr="after-monday", prefer_reconcile=True, page_size=25
        )
    ]

    assert pages == [([{"name": "first"}], "page-2"), ([{"name": "second"}], None)]
    first, second = google_api.requests
    assert first.url.path == "/v4/users/me/dataTypes/sleep/dataPoints:reconcile"
    assert first.headers["Authorization"] == "Bearer access-token"
    params = {
        "dataSourceFamily": "users/me/dataSourceFamilies/google-wearables",
        "pageSize": "25",
        "filter": "after-monday",
    }
    assert dict(first.url.params) == params
    assert dict(second.url.params) == {**params, "pageToken": "page-2"}
