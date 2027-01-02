from __future__ import annotations

import json
from datetime import UTC, datetime, timedelta

import httpx
import pytest
from sqlalchemy import select

from app.core.config import GOOGLE_HEALTH_SCOPES, NUTRITION_SCOPE, NUTRITION_WRITE_SCOPE
from app.core.security import encrypt_secret, utcnow
from app.google_health.client import GoogleHealthAPIError
from app.models import ConnectionStatus, FoodLog, HealthConnection, SavedNutrition
from app.services.nutrition_saving import save_waiting_nutrition
from app.services.oauth import CONNECT_HEALTH, complete_google_oauth, create_authorization_url
from app.tasks import nutrition_saving as saving_task
from tests.oauth_fakes import FakeGoogleClient, state_from
from tests.test_nutrition import CLIENT_ID, FOOD, apple_sample, day_of, food, google_food, removal, sync, sync_google

SAVING_URL = "/connections/nutrition-saving"
NOON = "2026-12-20T12:00:00Z"


class GoogleStore:
    """Google Health's side of saved food and water, reached through the real client."""

    def __init__(self) -> None:
        self.points: dict[str, dict] = {}
        self.replies: list[httpx.Response | Exception] = []
        self.calls: list[str] = []
        self.loses_reply = False

    def respond(self, request: httpx.Request) -> httpx.Response:
        path = request.url.path
        if path == "/token":
            return httpx.Response(200, json={"access_token": "access-token"})
        if path == "/revoke":
            return httpx.Response(200)
        if self.replies:
            reply = self.replies.pop(0)
            if isinstance(reply, Exception):
                raise reply
            return reply
        if request.method == "GET":
            self.calls.append("list")
            kind = path.split("/")[-2]
            return httpx.Response(200, json={
                "dataPoints": [point for name, point in self.points.items() if f"/{kind}/" in name]
            })
        body = json.loads(request.content)
        if path.endswith(":batchDelete"):
            self.calls.append("delete")
            for name in body["names"]:
                if self.points.pop(name, None) is None:
                    return httpx.Response(404, json={"error": {"status": "NOT_FOUND"}})
            return httpx.Response(200, json={"done": True, "response": {}})
        self.calls.append("create")
        name = f"users/123/dataTypes/{path.split('/')[-2]}/dataPoints/{len(self.calls)}"
        point = body | {"name": name, "dataSource": {
            "platform": "GOOGLE_WEB_API", "application": {"googleWebClientId": CLIENT_ID},
        }}
        self.points[name] = point
        if self.loses_reply:
            self.loses_reply = False
            raise httpx.ReadTimeout("slow")
        return httpx.Response(200, json={"done": True, "response": point})

    def foods(self) -> list[tuple]:
        return [
            (point["nutritionLog"]["foodDisplayName"], point["nutritionLog"].get("energy", {}).get("kcal"))
            for point in self.points.values() if "nutritionLog" in point
        ]


@pytest.fixture
def google(google_api) -> GoogleStore:
    store = GoogleStore()
    google_api.respond = store.respond
    return store


@pytest.fixture
def user(make_user):
    return make_user(profile={"timezone": "Asia/Kolkata"})


@pytest.fixture
def client(user, signed_in):
    return signed_in(user)


@pytest.fixture
def connection(session, user) -> HealthConnection:
    connection = HealthConnection(
        user_id=user.id, status=ConnectionStatus.connected, encrypted_refresh_token=encrypt_secret("refresh-token"),
        granted_scopes=[*GOOGLE_HEALTH_SCOPES, NUTRITION_WRITE_SCOPE],
        nutrition_saving_since=datetime(2026, 12, 20, tzinfo=UTC),
    )
    session.add(connection)
    session.commit()
    return connection


@pytest.fixture(autouse=True)
def queued(monkeypatch) -> list[str]:
    queued = []
    monkeypatch.setattr(saving_task.save_nutrition, "delay", queued.append)
    return queued


def status(client) -> dict:
    return client.get(SAVING_URL).json()


@pytest.mark.asyncio
async def test_logged_food_and_water_are_saved_with_their_values(session, client, connection, google, queued) -> None:
    lunch = food(name="Bean chilli", meal="lunch", logged_at="2026-12-20T12:00:00.500Z", calories_kcal=320,
                 protein_g=18, carbs_g=40, sodium_mg=700)
    water = food(logged_at=NOON, amount_ml=250)
    water["value"] = {key: water["value"][key] for key in ("entry_date", "logged_at", "origin", "amount_ml")}
    sync(client, food=[lunch], water=[water])
    assert queued == [connection.id]
    assert status(client) == {"enabled": True, "needs_permission": False, "waiting": 2, "refused": 0}

    assert await save_waiting_nutrition(session, connection) == 2

    saved_food, saved_water = google.points.values()
    interval = {"startTime": NOON, "startUtcOffset": "19800s",
                "endTime": "2026-12-20T12:00:01Z", "endUtcOffset": "19800s"}
    assert saved_food["nutritionLog"] == {
        "interval": interval, "foodDisplayName": "Bean chilli", "mealType": "LUNCH", "energy": {"kcal": 320},
        "totalCarbohydrate": {"grams": 40},
        "nutrients": [{"nutrient": "PROTEIN", "quantity": {"grams": 18}},
                      {"nutrient": "SODIUM", "quantity": {"grams": 0.7}}],
    }
    assert saved_water["hydrationLog"] == {"interval": interval, "amountConsumed": {"milliliters": 250}}
    assert status(client)["waiting"] == 0
    assert await save_waiting_nutrition(session, connection) == 0


@pytest.mark.asyncio
async def test_edits_replace_and_deletions_remove_what_was_saved(session, client, connection, google) -> None:
    lunch = food(name="Soup", calories_kcal=200)
    sync(client, food=[lunch])
    await save_waiting_nutrition(session, connection)

    sync(client, food=[food(lunch["id"], edited="2026-12-20T14:00:00Z", name="Stew", calories_kcal=300)])
    await save_waiting_nutrition(session, connection)
    assert google.foods() == [("Stew", 300)]

    google.points.clear()  # Removed in Google's own app, so there is nothing left to delete.
    sync(client, food=[removal(lunch["id"], "2026-12-20T15:00:00Z")])
    await save_waiting_nutrition(session, connection)
    assert google.foods() == []
    assert session.scalars(select(SavedNutrition)).all() == []
    assert status(client)["waiting"] == 0


@pytest.mark.asyncio
async def test_an_entry_google_saved_without_answering_is_not_saved_twice(session, client, connection, google) -> None:
    sync(client, food=[food(name="Soup", calories_kcal=200), food(name="Bread", calories_kcal=90)])
    google.loses_reply = True

    with pytest.raises(GoogleHealthAPIError):
        await save_waiting_nutrition(session, connection)
    assert status(client)["waiting"] == 2
    await save_waiting_nutrition(session, connection)

    assert sorted(google.foods()) == [("Bread", 90), ("Soup", 200)]


@pytest.mark.parametrize("reply", [httpx.Response(429, json={}), httpx.Response(503), httpx.ConnectError("offline")])
def test_temporary_failures_keep_entries_waiting(session, client, connection, google, reply) -> None:
    sync(client, food=[food(name="Soup", calories_kcal=200)])
    google.replies = [reply]

    assert saving_task.save_nutrition(connection.id) == {"status": "waiting"}
    assert status(client) == {"enabled": True, "needs_permission": False, "waiting": 1, "refused": 0}
    assert saving_task.save_nutrition(connection.id) == {"status": "ok", "saved": 1}
    assert google.foods() == [("Soup", 200)]


@pytest.mark.asyncio
async def test_a_refused_entry_does_not_hold_back_the_rest(session, client, connection, google) -> None:
    bad = food(name="Bad", edited="2026-12-20T12:00:00Z", calories_kcal=1)
    sync(client, food=[bad, food(name="Soup", calories_kcal=200)])
    google.replies = [httpx.Response(400, json={"error": {"message": "no"}})]

    await save_waiting_nutrition(session, connection)
    assert google.foods() == [("Soup", 200)]
    assert (status(client)["waiting"], status(client)["refused"]) == (0, 1)

    sync(client, food=[food(bad["id"], edited="2026-12-20T14:00:00Z", name="Good", calories_kcal=1)])
    await save_waiting_nutrition(session, connection)
    assert status(client)["refused"] == 0
    assert ("Good", 1) in google.foods()


def test_a_permission_google_no_longer_honours_is_asked_for_again(session, client, connection, google) -> None:
    sync(client, food=[food(name="Soup", calories_kcal=200)])
    google.replies = [httpx.Response(403, json={"error": {"status": "PERMISSION_DENIED"}})]

    assert saving_task.save_nutrition(connection.id) == {"status": "waiting"}

    assert status(client) == {"enabled": True, "needs_permission": True, "waiting": 1, "refused": 0}
    response = client.post(SAVING_URL, json={"enabled": True})
    assert (response.status_code, response.json()["detail"]) == (409, {"code": "google_permission_needed"})
    session.refresh(connection)
    assert connection.nutrition_saving_active_at is None


@pytest.mark.asyncio
async def test_only_entries_logged_while_it_is_on_are_saved(session, client, connection, google, queued) -> None:
    assert client.post(SAVING_URL, json={"enabled": False}).json()["enabled"] is False
    sync(client, food=[food(name="Before", calories_kcal=1)])
    assert queued == []
    assert await save_waiting_nutrition(session, connection) == 0

    assert client.post(SAVING_URL, json={"enabled": True}).json() == {
        "enabled": True, "needs_permission": False, "waiting": 0, "refused": 0,
    }
    sync(client, food=[food(name="After", edited=(utcnow() + timedelta(seconds=1)).isoformat(), calories_kcal=2)])
    await save_waiting_nutrition(session, connection)
    assert google.foods() == [("After", 2)]


@pytest.mark.asyncio
async def test_imported_food_is_never_saved_back(session, client, connection, google) -> None:
    await sync_google(session, connection, google_food())

    assert await save_waiting_nutrition(session, connection) == 0


@pytest.mark.asyncio
async def test_another_worker_saving_is_left_alone(session, client, connection, google) -> None:
    sync(client, food=[food(name="Soup", calories_kcal=200)])
    connection.nutrition_saving_active_at = utcnow()
    session.commit()
    assert await save_waiting_nutrition(session, connection) == 0

    connection.nutrition_saving_active_at = utcnow() - timedelta(hours=1)
    session.commit()
    assert await save_waiting_nutrition(session, connection) == 1


@pytest.mark.asyncio
async def test_turning_it_on_needs_the_write_permission(session, make_identity_user) -> None:
    user = make_identity_user("google", "google-sub")

    async def connect(scope: str, **options) -> HealthConnection:
        url = create_authorization_url(
            session, device_id="device", purpose=CONNECT_HEALTH, user_id=user.id, **options
        )
        google = FakeGoogleClient()
        reply = await google.exchange_code_for_tokens("code")

        async def exchange(code: str) -> dict:
            return reply | {"scope": scope}

        google.exchange_code_for_tokens = exchange
        completion = await complete_google_oauth(session, code="code", state=state_from(url), client=google)
        assert ("nutrition.writeonly" in url) is (bool(options) or expects_write)
        return session.get(HealthConnection, completion.connection_id)

    expects_write = False
    assert (await connect("read")).nutrition_saving_since is None
    assert (await connect("read", save_nutrition=True)).nutrition_saving_since is None
    since = (await connect(f"read {NUTRITION_WRITE_SCOPE}", save_nutrition=True)).nutrition_saving_since
    assert since is not None

    # Allowing ended access again asks for the same permissions as before.
    expects_write = True
    assert (await connect(f"read {NUTRITION_WRITE_SCOPE}")).nutrition_saving_since == since


@pytest.mark.asyncio
async def test_food_saved_to_google_does_not_come_back_through_apple_health(
    session, client, connection, google, monkeypatch
) -> None:
    monkeypatch.setattr("app.api.routes.device_uploads.enqueue_score_rebuild", lambda *args: True)
    lunch = food(name="Bean chilli", logged_at=NOON, calories_kcal=320)
    sync(client, food=[lunch])
    await save_waiting_nutrition(session, connection)
    assert client.post("/connections/apple-health").status_code == 200
    echo = apple_sample(
        "ECHO", app="com.fitbit.FitbitMobile", at=NOON, metadata={"HKFoodType": "Bean chilli"},
        nutrients={"calories_kcal": 320, "carbs_g": 0},
    )
    batch = {"data_type": FOOD, "phase": "current", "range_start": "2026-12-07", "range_end": "2026-12-20",
             "samples": [echo], "deleted_ids": [], "final": True}

    for _ in range(2):  # An update to the copy must not make it the counted one.
        assert client.post("/ingest/apple-health/batches", json=batch).status_code == 200
        assert day_of(client)["totals"]["calories_kcal"] == 320
        assert day_of(client)["totals"]["carbs_g"] is None
        echo["nutrients"] = {"calories_kcal": 321, "carbs_g": 0}

    sync(client, food=[removal(lunch["id"], "2026-12-20T20:00:00Z")])
    assert day_of(client)["is_known"] is False


@pytest.mark.asyncio
async def test_food_the_phone_saved_does_not_come_back_through_google(session, user, client) -> None:
    assert client.post("/connections/apple-health").status_code == 200
    assert client.post(SAVING_URL, json={"enabled": True}).json()["enabled"] is True
    apple = session.scalar(select(HealthConnection))
    apple.nutrition_saving_since = datetime(2026, 12, 20, tzinfo=UTC)
    session.commit()
    sync(client, food=[food(name="Bean chilli", logged_at=NOON, calories_kcal=320)])
    client.post("/connections/apple-health/disconnect")
    google = HealthConnection(
        user_id=user.id, granted_scopes=list(GOOGLE_HEALTH_SCOPES), status=ConnectionStatus.connected,
        encrypted_refresh_token=encrypt_secret("refresh-token"),
    )
    session.add(google)
    session.commit()

    named = google_food("named")
    named["dataSource"] = {"platform": "HEALTH_KIT", "application": {"packageName": "com.example.conceptualfitness"}}
    unnamed = google_food("unnamed")
    unnamed["dataSource"] = {"platform": "HEALTH_KIT"}
    await sync_google(session, google, named, unnamed)

    assert day_of(client)["totals"]["calories_kcal"] == 320
    assert len(session.scalars(select(FoodLog)).all()) == 2


def test_it_needs_a_connected_source(client) -> None:
    assert client.get(SAVING_URL).status_code == 404
    assert client.post(SAVING_URL, json={"enabled": True}).status_code == 404


@pytest.mark.asyncio
async def test_switching_from_apple_health_with_saving_on_does_not_enable_google_saving(
    session, user, client
):
    assert client.post("/connections/apple-health").status_code == 200
    assert client.post(SAVING_URL, json={"enabled": True}).json()["enabled"] is True

    url = create_authorization_url(
        session, device_id="device", purpose=CONNECT_HEALTH, user_id=user.id, save_nutrition=False
    )
    assert NUTRITION_WRITE_SCOPE not in url
    fake_google = FakeGoogleClient()
    completion = await complete_google_oauth(session, code="code", state=state_from(url), client=fake_google)
    connected = session.get(HealthConnection, completion.connection_id)
    assert connected.nutrition_saving_since is None


@pytest.mark.asyncio
async def test_unconfirmed_retry_without_read_scope_keeps_write_permission(
    session, client, connection, google
):
    connection.granted_scopes = [s for s in connection.granted_scopes if s != NUTRITION_SCOPE]
    session.commit()
    sync(client, food=[food(name="Soup", logged_at=NOON, calories_kcal=200)])
    google.loses_reply = True
    with pytest.raises(GoogleHealthAPIError):
        await save_waiting_nutrition(session, connection)

    google.replies = [httpx.Response(403, json={"error": {"status": "PERMISSION_DENIED"}})]
    connection.granted_scopes = [*GOOGLE_HEALTH_SCOPES, NUTRITION_WRITE_SCOPE]
    session.commit()
    assert await save_waiting_nutrition(session, connection) == 1
    session.refresh(connection)
    assert NUTRITION_WRITE_SCOPE in connection.granted_scopes


@pytest.mark.asyncio
async def test_unconfirmed_retry_ignores_healthkit_points(session, client, connection, google):
    sync(client, food=[food(name="Soup", logged_at=NOON, calories_kcal=200)])
    google.loses_reply = True
    with pytest.raises(GoogleHealthAPIError):
        await save_waiting_nutrition(session, connection)

    healthkit_name = "users/123/dataTypes/nutrition-log/dataPoints/hk-1"
    google.points[healthkit_name] = {
        "name": healthkit_name,
        "dataSource": {"platform": "HEALTH_KIT", "application": {"packageName": "com.example.conceptualfitness"}},
        "nutritionLog": {"interval": {"startTime": NOON}, "foodDisplayName": "Soup", "energy": {"kcal": 200}},
    }
    assert await save_waiting_nutrition(session, connection) == 1
    assert healthkit_name in google.points


@pytest.mark.asyncio
async def test_unnamed_food_saved_to_google_does_not_double_count_from_apple_health(
    session, client, connection, google, monkeypatch
):
    monkeypatch.setattr("app.api.routes.device_uploads.enqueue_score_rebuild", lambda *args: True)
    lunch = food(name=None, logged_at=NOON, calories_kcal=320)
    sync(client, food=[lunch])
    await save_waiting_nutrition(session, connection)
    assert client.post("/connections/apple-health").status_code == 200
    echo = apple_sample(
        "ECHO-UNNAMED", app="com.fitbit.FitbitMobile", at=NOON, metadata={"HKFoodType": "Food"},
        nutrients={"calories_kcal": 320},
    )
    batch = {"data_type": FOOD, "phase": "current", "range_start": "2026-12-07", "range_end": "2026-12-20",
             "samples": [echo], "deleted_ids": [], "final": True}
    assert client.post("/ingest/apple-health/batches", json=batch).status_code == 200
    assert day_of(client)["totals"]["calories_kcal"] == 320
