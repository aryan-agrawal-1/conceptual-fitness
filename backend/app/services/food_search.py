"""Food search and lookup in USDA FoodData Central, with replies kept in Redis.

The USDA allows 1,000 requests an hour for the whole server, so everyone shares the saved replies.
Nothing saved says who searched, and logs never hold what was searched for.
"""
from __future__ import annotations

import hashlib
import json
import logging
import re
import unicodedata
from collections.abc import Callable
from datetime import timedelta
from typing import Any

from redis import Redis
from redis.exceptions import RedisError

from app.core.config import get_settings
from app.usda import client

logger = logging.getLogger(__name__)

SEARCH_LIFETIME = timedelta(days=7)
FOOD_LIFETIME = timedelta(days=30)
# USDA nutrient ids, best first: which one a food has depends on how it was measured.
NUTRIENT_IDS = {
    "calories_kcal": (1008, 2048, 2047),
    "protein_g": (1003,),
    "carbs_g": (1005, 1050),
    "fat_g": (1004, 1085),
    "fiber_g": (1079, 2033),
    "sugar_g": (2000, 1063),
    "sodium_mg": (1093,),
}
UNHELPFUL_PORTIONS = ("quantity not specified", "guideline amount")


def search(query: str, page: int) -> dict[str, Any]:
    words = searchable(query)
    if not words:
        return {"foods": [], "page": page, "has_more": False}
    digest = hashlib.sha256(words.encode()).hexdigest()
    return saved(
        f"food-search:v1:{digest}:{page}",
        SEARCH_LIFETIME,
        lambda: search_page(client.search_foods(words, page), page),
    )


def lookup(food_id: int) -> dict[str, Any]:
    return saved(f"food:v1:{food_id}", FOOD_LIFETIME, lambda: food_with_portions(client.get_food(food_id)))


def searchable(query: str) -> str:
    """Plain lowercase words: the USDA rejects stray search operators and does not match accents."""
    decomposed = unicodedata.normalize("NFKD", query.casefold())
    unaccented = "".join(char for char in decomposed if not unicodedata.combining(char))
    return " ".join(word for word in re.split(r"[^\w%'.]+", unaccented) if re.search(r"\w", word))


def saved(key: str, lifetime: timedelta, fetch: Callable[[], dict[str, Any]]) -> dict[str, Any]:
    redis = Redis.from_url(
        get_settings().redis_url, decode_responses=True, socket_timeout=1, socket_connect_timeout=1
    )
    try:
        if reply := redis.get(key):
            return json.loads(reply)
    except RedisError as exc:
        logger.warning("Saved food replies unavailable (%s)", type(exc).__name__)
        return fetch()
    result = fetch()
    try:
        redis.set(key, json.dumps(result), ex=lifetime)
    except RedisError as exc:
        logger.warning("Food reply not saved (%s)", type(exc).__name__)
    return result


def search_page(payload: dict[str, Any], page: int) -> dict[str, Any]:
    try:
        foods = [food_summary(food) for food in payload["foods"]]
        return {"foods": foods, "page": page, "has_more": page < payload["totalPages"]}
    except (KeyError, TypeError, AttributeError) as exc:
        raise client.FoodDataError("unexpected_reply") from exc


def food_with_portions(payload: dict[str, Any]) -> dict[str, Any]:
    try:
        return {**food_summary(payload), "portions": portions(payload.get("foodPortions") or [])}
    except (KeyError, TypeError, AttributeError) as exc:
        raise client.FoodDataError("unexpected_reply") from exc


def food_summary(food: dict[str, Any]) -> dict[str, Any]:
    return {
        "id": food["fdcId"],
        "name": food["description"].strip(),
        "per_100g": nutrients_per_100g(food.get("foodNutrients") or []),
    }


def nutrients_per_100g(rows: list[dict[str, Any]]) -> dict[str, float | None]:
    """A nutrient the USDA has no value for stays None, never zero."""
    amounts = {}
    for row in rows:
        # A search reply is flat, while a single food nests the nutrient.
        nutrient_id = row["nutrient"]["id"] if "nutrient" in row else row.get("nutrientId")
        amounts[nutrient_id] = row.get("amount", row.get("value"))
    return {
        name: next((not_negative(amounts[id]) for id in ids if amounts.get(id) is not None), None)
        for name, ids in NUTRIENT_IDS.items()
    }


def not_negative(amount: float) -> float:
    """Carbs are worked out by subtraction, so the USDA lists some just below zero."""
    return max(amount, 0)


def portions(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    grams_by_name: dict[str, float] = {}
    for row in sorted(rows, key=lambda row: row.get("sequenceNumber") or len(rows)):
        name = portion_name(row)
        grams = row.get("gramWeight") or 0
        if name and grams > 0:
            grams_by_name.setdefault(name, grams)
    return [{"name": name, "grams": grams} for name, grams in grams_by_name.items()]


def portion_name(row: dict[str, Any]) -> str | None:
    if description := (row.get("portionDescription") or "").strip():
        return None if description.lower().startswith(UNHELPFUL_PORTIONS) else description
    unit = (row.get("measureUnit") or {}).get("name") or ""
    if unit == "RACC":
        return None
    words = ["" if unit == "undetermined" else unit, (row.get("modifier") or "").strip()]
    measure = " ".join(word for word in words if word)
    return f"{row.get('amount') or 1:g} {measure}" if measure else None
