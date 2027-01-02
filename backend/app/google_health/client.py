from __future__ import annotations

import asyncio
import base64
from collections.abc import AsyncGenerator
import json
from typing import Any

import httpx

from app.core.config import Settings, get_settings
from app.google_health.data_types import (
    GOOGLE_HEALTH_API_BASE_URL,
    GOOGLE_OAUTH_REVOKE_URL,
    GOOGLE_OAUTH_TOKEN_URL,
    GOOGLE_OAUTH_TOKENINFO_URL,
    WEARABLES_DATA_SOURCE_FAMILY,
)


class GoogleHealthAPIError(RuntimeError):
    def __init__(self, message: str, status_code: int | None = None, code: str | None = None) -> None:
        super().__init__(message)
        self.status_code = status_code
        self.code = code


def check_id_token_claims(id_token: str, verified_claims: dict[str, Any]) -> None:
    try:
        encoded_payload = id_token.split(".")[1]
        padding = "=" * (-len(encoded_payload) % 4)
        token_claims = json.loads(base64.urlsafe_b64decode(encoded_payload + padding))
    except (IndexError, ValueError, TypeError, json.JSONDecodeError) as exc:
        raise GoogleHealthAPIError("Google ID token payload is invalid") from exc
    try:
        exp_matches = int(token_claims["exp"]) == int(verified_claims["exp"])
    except (KeyError, TypeError, ValueError):
        exp_matches = False
    if not isinstance(token_claims, dict) or not exp_matches or any(
        token_claims.get(name) != verified_claims.get(name) for name in ("iss", "aud", "sub")
    ):
        raise GoogleHealthAPIError("Google ID token claims do not match verification")


class GoogleHealthClient:
    def __init__(self, settings: Settings | None = None, timeout: float | None = None) -> None:
        self.settings = settings or get_settings()
        self.timeout = timeout if timeout is not None else self.settings.google_health_api_timeout_seconds

    async def exchange_code_for_tokens(self, code: str) -> dict[str, Any]:
        data = {
            "code": code,
            "client_id": self.settings.google_health_client_id,
            "client_secret": self.settings.google_health_client_secret,
            "redirect_uri": self.settings.google_health_redirect_uri,
            "grant_type": "authorization_code",
        }
        return await self._post_form(GOOGLE_OAUTH_TOKEN_URL, data)

    async def refresh_access_token(self, refresh_token: str) -> dict[str, Any]:
        data = {
            "client_id": self.settings.google_health_client_id,
            "client_secret": self.settings.google_health_client_secret,
            "refresh_token": refresh_token,
            "grant_type": "refresh_token",
        }
        return await self._post_form(GOOGLE_OAUTH_TOKEN_URL, data)

    async def revoke_token(self, token: str) -> None:
        async with httpx.AsyncClient(timeout=self.timeout) as client:
            response = await client.post(GOOGLE_OAUTH_REVOKE_URL, data={"token": token})
        if response.status_code not in {200, 400}:
            raise GoogleHealthAPIError("Google token revocation failed", response.status_code)

    async def get_identity(self, access_token: str) -> dict[str, Any]:
        return await self._get_json("/users/me/identity", access_token)

    async def verify_id_token(self, id_token: str) -> dict[str, Any]:
        claims = await self._request("GET", GOOGLE_OAUTH_TOKENINFO_URL, params={"id_token": id_token})
        check_id_token_claims(id_token, claims)
        return claims

    async def roll_up(
        self,
        data_type: str,
        access_token: str,
        *,
        start_time: str,
        end_time: str,
        window_size: str,
        page_size: int,
        page_token: str | None = None,
    ) -> dict[str, Any]:
        body: dict[str, Any] = {
            "range": {
                "startTime": start_time,
                "endTime": end_time,
            },
            "windowSize": window_size,
            "pageSize": page_size,
        }
        if page_token:
            body["pageToken"] = page_token
        return await self._post_json(
            f"/users/me/dataTypes/{data_type}/dataPoints:rollUp",
            access_token,
            body,
        )

    async def create_data_point(self, data_type: str, access_token: str, point: dict[str, Any]) -> str:
        """Returns the name Google gave the new point."""
        operation = await self._post_json(f"/users/me/dataTypes/{data_type}/dataPoints", access_token, point)
        name = (operation.get("response") or {}).get("name")
        if not operation.get("done") or not name:
            raise GoogleHealthAPIError("Google did not confirm the new data point")
        return name

    async def delete_data_point(self, data_type: str, access_token: str, name: str) -> None:
        path = f"/users/me/dataTypes/{data_type}/dataPoints:batchDelete"
        try:
            operation = await self._post_json(path, access_token, {"names": [name]})
        except GoogleHealthAPIError as exc:
            if exc.status_code == 404:
                return
            raise
        if operation.get("error"):
            raise GoogleHealthAPIError("Google did not delete the data point")

    async def iter_data_point_pages_with_tokens(
        self,
        data_type: str,
        access_token: str,
        *,
        filter_expr: str | None = None,
        prefer_reconcile: bool = False,
        page_size: int,
        page_token: str | None = None,
    ) -> AsyncGenerator[tuple[list[dict[str, Any]], str | None]]:
        path = f"/users/me/dataTypes/{data_type}/dataPoints"
        params: dict[str, Any] = {}
        if prefer_reconcile:
            path = f"{path}:reconcile"
            params["dataSourceFamily"] = WEARABLES_DATA_SOURCE_FAMILY
        params["pageSize"] = page_size
        if filter_expr:
            params["filter"] = filter_expr

        while True:
            page_params = {**params, "pageToken": page_token} if page_token else params
            payload = await self._get_json(path, access_token, params=page_params)
            page_token = payload.get("nextPageToken") or None
            yield payload.get("dataPoints", []), page_token
            if not page_token:
                return
            await asyncio.sleep(0.1)

    async def _post_form(self, url: str, data: dict[str, str]) -> dict[str, Any]:
        headers = {"Accept": "application/json"}
        return await self._request("POST", url, data=data, headers=headers)

    async def _get_json(
        self,
        path: str,
        access_token: str,
        *,
        params: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        return await self._request(
            "GET",
            f"{GOOGLE_HEALTH_API_BASE_URL}{path}",
            headers={"Authorization": f"Bearer {access_token}", "Accept": "application/json"},
            params=params,
        )

    async def _post_json(self, path: str, access_token: str, body: dict[str, Any]) -> dict[str, Any]:
        return await self._request(
            "POST",
            f"{GOOGLE_HEALTH_API_BASE_URL}{path}",
            headers={
                "Authorization": f"Bearer {access_token}",
                "Accept": "application/json",
                "Content-Type": "application/json",
            },
            json=body,
        )

    async def _request(self, method: str, url: str, **options: Any) -> dict[str, Any]:
        try:
            async with httpx.AsyncClient(timeout=httpx.Timeout(self.timeout)) as client:
                response = await asyncio.wait_for(
                    client.request(method, url, **options),
                    timeout=self.timeout,
                )
        except (asyncio.TimeoutError, httpx.TimeoutException) as exc:
            raise GoogleHealthAPIError(
                f"Google Health API request timed out after {self.timeout:g}s"
            ) from exc
        except httpx.HTTPError as exc:
            raise GoogleHealthAPIError(
                "Google Health API request failed before receiving a response"
            ) from exc
        return self._handle_response(response)

    def _handle_response(self, response: httpx.Response) -> dict[str, Any]:
        if response.status_code < 400:
            if not response.content:
                return {}
            return response.json()
        try:
            payload: Any = response.json()
        except ValueError:
            payload = response.text
        message = "Google Health API request failed"
        code = None
        if isinstance(payload, dict):
            error = payload.get("error")
            message = payload.get("error_description") or error or message
            code = error if isinstance(error, str) else None
        raise GoogleHealthAPIError(message, response.status_code, code)
