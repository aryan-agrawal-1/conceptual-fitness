import json
import logging

import httpx
import pytest
from redis.exceptions import ConnectionError as RedisConnectionError

from app.services import food_search, rate_limit


def search_row(nutrient_id, value):
    return {"nutrientId": nutrient_id, "value": value}


def detail_row(nutrient_id, amount):
    return {"nutrient": {"id": nutrient_id}, "amount": amount}


BANANA = {
    "fdcId": 173944,
    "description": "Bananas, raw",
    "dataType": "SR Legacy",
    "foodNutrients": [
        search_row(1008, 89), search_row(1062, 371), search_row(1003, 1.09), search_row(1005, 22.8),
        search_row(1004, 0.33), search_row(1079, 2.6), search_row(2000, 12.2), search_row(1093, 1),
    ],
}


class FakeUsda:
    def __init__(self):
        self.requests = []
        self.status = 200
        self.reply = {"foods": [BANANA], "currentPage": 1, "totalPages": 3}
        self.failure = None

    def respond(self, request):
        self.requests.append(request)
        if self.failure:
            raise self.failure
        if isinstance(self.reply, bytes):
            return httpx.Response(self.status, content=self.reply)
        return httpx.Response(self.status, json=self.reply)


class FakeRedis:
    def __init__(self):
        self.values = {}
        self.lifetimes = {}
        self.counts = {}
        self.windows = {}
        self.is_down = False

    def check(self):
        if self.is_down:
            raise RedisConnectionError("redis is down")

    def get(self, key):
        self.check()
        return self.values.get(key)

    def set(self, key, value, ex):
        self.check()
        self.values[key], self.lifetimes[key] = value, ex

    def incr(self, key):
        self.check()
        self.counts[key] = self.counts.get(key, 0) + 1
        return self.counts[key]

    def expire(self, key, seconds):
        self.check()
        self.windows[key] = seconds

    def ttl(self, key):
        self.check()
        return self.windows.get(key, -1)


@pytest.fixture
def usda(monkeypatch):
    api = FakeUsda()
    monkeypatch.setattr(httpx.HTTPTransport, "handle_request", lambda _, request: api.respond(request))
    return api


@pytest.fixture(autouse=True)
def redis(monkeypatch):
    fake = FakeRedis()
    for module in (food_search, rate_limit):
        monkeypatch.setattr(module.Redis, "from_url", lambda *args, **options: fake)
    return fake


@pytest.fixture
def client(signed_in, make_user):
    return signed_in(make_user())


def search(client, query="banana", **fields):
    return client.post("/nutrition/foods/search", json={"query": query, **fields})


def test_search_returns_nutrients_per_100g(client, usda):
    response = search(client)

    assert response.status_code == 200
    assert response.json() == {
        "foods": [{
            "id": 173944,
            "name": "Bananas, raw",
            "per_100g": {
                "calories_kcal": 89, "protein_g": 1.09, "carbs_g": 22.8, "fat_g": 0.33,
                "fiber_g": 2.6, "sugar_g": 12.2, "sodium_mg": 1,
            },
        }],
        "page": 1,
        "has_more": True,
    }


def test_search_sends_the_key_in_a_header_and_asks_for_every_word(client, usda):
    search(client, "  Jalapeño/CHEESE (raw) && \"2% milk\" - ", page=3)

    [request] = usda.requests
    assert str(request.url) == "https://api.nal.usda.gov/fdc/v1/foods/search"
    assert request.headers["X-Api-Key"] == "test-usda-key"
    body = json.loads(request.content)
    assert body["query"] == "jalapeno cheese raw 2% milk"
    assert body["requireAllWords"] is True
    assert body["pageNumber"] == 3
    assert "Branded" not in body["dataType"]


def test_missing_nutrients_stay_unknown_and_other_measures_fill_in(client, usda):
    usda.reply["foods"] = [{
        "fdcId": 1, "description": "Beef, raw",
        "foodNutrients": [search_row(2047, 201), search_row(2048, 198), search_row(1005, -0.4),
                          search_row(1063, 0), {"nutrientId": 1093}],
    }]

    assert search(client).json()["foods"][0]["per_100g"] == {
        "calories_kcal": 198, "protein_g": None, "carbs_g": 0, "fat_g": None,
        "fiber_g": None, "sugar_g": 0, "sodium_mg": None,
    }


def test_nothing_found_is_an_empty_page(client, usda):
    usda.reply = {"foods": [], "currentPage": 1, "totalPages": 0}

    assert search(client, "xyzzy").json() == {"foods": [], "page": 1, "has_more": False}


def test_a_search_without_words_never_reaches_the_usda(client, usda):
    assert search(client, " *?! ").json()["foods"] == []
    assert usda.requests == []


def test_everyone_shares_saved_searches(signed_in, make_user, usda, redis):
    first = search(signed_in(make_user()), "Banana").json()
    usda.status = 500

    assert search(signed_in(make_user()), " banana ").json() == first
    assert len(usda.requests) == 1
    [key] = redis.values
    assert "banana" not in key
    assert redis.lifetimes[key] == food_search.SEARCH_LIFETIME


def test_pages_are_saved_apart(client, usda):
    search(client, page=1)
    search(client, page=2)

    assert len(usda.requests) == 2


def test_lookup_adds_portions_in_display_order(client, usda, redis):
    usda.reply = {
        "fdcId": 173944, "description": "Bananas, raw",
        "foodNutrients": [detail_row(1008, 89), detail_row(1003, 1.09)],
        "foodPortions": [
            {"sequenceNumber": 2, "amount": 1, "modifier": "medium", "gramWeight": 118,
             "measureUnit": {"name": "undetermined"}},
            {"sequenceNumber": 1, "amount": 0.5, "modifier": "mashed", "gramWeight": 112.5,
             "measureUnit": {"name": "cup"}},
            {"sequenceNumber": 3, "amount": 1, "gramWeight": 140, "measureUnit": {"name": "RACC"}},
            {"sequenceNumber": 4, "portionDescription": "1 small/regular", "modifier": "60919",
             "gramWeight": 101},
            {"sequenceNumber": 5, "portionDescription": "Quantity not specified", "gramWeight": 126},
            {"sequenceNumber": 6, "amount": 1, "modifier": "slice", "gramWeight": 0},
        ],
    }

    food = client.get("/nutrition/foods/173944").json()

    assert food["per_100g"]["calories_kcal"] == 89
    assert food["portions"] == [
        {"name": "0.5 cup mashed", "grams": 112.5},
        {"name": "1 medium", "grams": 118},
        {"name": "1 small/regular", "grams": 101},
    ]
    assert client.get("/nutrition/foods/173944").json() == food
    assert len(usda.requests) == 1
    assert redis.lifetimes == {"food:v1:173944": food_search.FOOD_LIFETIME}


def test_unknown_food_is_not_found(client, usda):
    usda.status = 404

    assert client.get("/nutrition/foods/5").status_code == 404


@pytest.mark.parametrize(("change", "reason"), [
    ({"status": 429}, "status_429"),
    ({"status": 403}, "status_403"),
    ({"failure": httpx.ReadTimeout("slow")}, "timeout"),
    ({"failure": httpx.ConnectError("offline")}, "network"),
    ({"reply": b"<html>"}, "unreadable"),
    ({"reply": []}, "unreadable"),
    ({"reply": {"foods": [{"fdcId": 1}], "totalPages": 1}}, "unexpected_reply"),
])
def test_usda_failures_can_be_retried_and_are_logged_without_the_search(
    client, usda, redis, caplog, change, reason
):
    working_reply = usda.reply
    for name, value in change.items():
        setattr(usda, name, value)

    with caplog.at_level(logging.INFO):
        response = search(client, "banana")

    assert response.status_code == 503
    assert response.json()["detail"]["code"] == "food_search_unavailable"
    assert f"reason={reason}" in caplog.text
    assert "banana" not in caplog.text
    assert "test-usda-key" not in caplog.text
    assert redis.values == {}

    usda.status, usda.failure, usda.reply = 200, None, working_reply
    assert search(client, "banana").status_code == 200


def test_search_is_unavailable_without_a_key(client, usda, monkeypatch):
    settings = type("Settings", (), {"fooddata_central_api_key": ""})
    monkeypatch.setattr("app.usda.client.get_settings", lambda: settings)

    assert search(client).status_code == 503
    assert usda.requests == []


def test_search_still_works_when_nothing_can_be_saved(client, usda, redis):
    redis.is_down = True

    assert search(client).status_code == 200
    assert search(client).status_code == 200
    assert len(usda.requests) == 2


def test_one_person_cannot_use_up_the_shared_allowance(client, usda, redis):
    for _ in range(rate_limit.FOOD_SEARCH_LIMIT.limit):
        assert search(client).status_code == 200

    refused = search(client)
    assert refused.status_code == 429
    assert refused.headers["Retry-After"] == "600"


def test_a_limit_that_lost_its_expiry_still_ends(client, usda, redis):
    for _ in range(rate_limit.FOOD_SEARCH_LIMIT.limit):
        search(client)
    [key] = redis.counts
    del redis.windows[key]

    assert search(client).headers["Retry-After"] == "600"
    assert redis.ttl(key) == 600


@pytest.mark.parametrize("body", [{}, {"query": ""}, {"query": "a" * 101}, {"query": "egg", "page": 0}])
def test_invalid_searches_are_rejected(client, usda, body):
    assert client.post("/nutrition/foods/search", json=body).status_code == 422


def test_search_needs_an_account(client, usda):
    client.headers.pop("Authorization")

    assert search(client).status_code == 401
    assert client.get("/nutrition/foods/1").status_code == 401
    assert usda.requests == []
