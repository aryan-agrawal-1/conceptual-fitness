from __future__ import annotations

from typing import Any

import httpx

from app.core.config import get_settings

API_URL = "https://api.nal.usda.gov/fdc/v1"
TIMEOUT_SECONDS = 10.0
PAGE_SIZE = 25
# Packaged products are left out: they are US only, and they bury the plain foods.
DATA_TYPES = ("Foundation", "SR Legacy", "Survey (FNDDS)")


class FoodDataError(RuntimeError):
    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


class FoodNotFound(FoodDataError):
    def __init__(self) -> None:
        super().__init__("not_found")


def search_foods(query: str, page: int) -> dict[str, Any]:
    return request("POST", "/foods/search", {
        "query": query,
        "dataType": DATA_TYPES,
        "requireAllWords": True,
        "pageSize": PAGE_SIZE,
        "pageNumber": page,
    })


def get_food(food_id: int) -> dict[str, Any]:
    return request("GET", f"/food/{food_id}")


def request(method: str, path: str, body: dict[str, Any] | None = None) -> dict[str, Any]:
    api_key = get_settings().fooddata_central_api_key
    if not api_key:
        raise FoodDataError("missing_key")
    try:
        with httpx.Client(timeout=TIMEOUT_SECONDS) as client:
            response = client.request(method, f"{API_URL}{path}", json=body, headers={"X-Api-Key": api_key})
    except httpx.TimeoutException as exc:
        raise FoodDataError("timeout") from exc
    except httpx.HTTPError as exc:
        raise FoodDataError("network") from exc
    if response.status_code == 404:
        raise FoodNotFound
    if response.status_code != 200:
        raise FoodDataError(f"status_{response.status_code}")
    try:
        payload = response.json()
    except ValueError as exc:
        raise FoodDataError("unreadable") from exc
    if not isinstance(payload, dict):
        raise FoodDataError("unreadable")
    return payload
