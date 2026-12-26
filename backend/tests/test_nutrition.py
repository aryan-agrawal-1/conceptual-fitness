from __future__ import annotations

import json
from datetime import UTC, date, datetime, timedelta
from importlib import import_module
from io import BytesIO
from uuid import uuid4
from zipfile import ZipFile

import pytest
from alembic.migration import MigrationContext
from alembic.operations import Operations
from sqlalchemy import select

from app.core.config import GOOGLE_HEALTH_SCOPES, NUTRITION_SCOPE
from app.core.security import encrypt_secret, utcnow
from app.db.session import engine
from app.models import (
    ConnectionStatus,
    DailySummary,
    FoodLog,
    HealthConnection,
    HistoricalBackfill,
    RawHealthRecord,
    SyncCursor,
    SyncStatus,
    WaterLog,
)
from app.services import sync as sync_service
from app.services.device_ingestion import active_apple_health_connection
from app.services.account_export import build_account_export
from app.services.health_dates import get_or_create_profile, local_date_for_profile
from app.services.nutrition_storage import estimated_burn, nutrition_days
from app.services.sync import prepare_historical_backfill, sync_google_health_range
from tests.google_points import interval
from tests.test_sync import FakeHealthClient

DAY = date(2026, 12, 20)
FOOD = "HKCorrelationTypeIdentifierFood"
WATER = "HKQuantityTypeIdentifierDietaryWater"
CLIENT_ID = "test-client-id.apps.googleusercontent.com"


@pytest.fixture
def user(make_user):
    return make_user(profile={"timezone": "Europe/London"})


@pytest.fixture
def client(user, signed_in):
    return signed_in(user)


def food(log_id: str | None = None, *, edited: str = "2026-12-20T13:00:00Z", **value) -> dict:
    return {
        "id": log_id or str(uuid4()),
        "edited_at": edited,
        "mutation_id": str(uuid4()),
        "value": {"entry_date": str(DAY), "logged_at": "2026-12-20T12:30:00Z", "origin": "manual"} | value,
    }


def removal(log_id: str, edited: str) -> dict:
    return {"id": log_id, "edited_at": edited, "mutation_id": str(uuid4()), "deleted": True}


def sync(client, *, status: int = 200, **payload) -> dict:
    response = client.post("/nutrition/sync", json=payload)
    assert response.status_code == status, response.text
    return response.json()


def feed(client, after: int = 0, **params) -> dict:
    return client.get("/nutrition/changes", params={"after": after, **params}).json()


def day_of(client, day: date = DAY) -> dict:
    return client.get("/nutrition/days", params={"start": day, "end": day}).json()["days"][0]


def test_a_logged_food_reaches_other_devices_with_its_values(client) -> None:
    soup = food(name=" Soup ", meal="lunch", calories_kcal=210, protein_g=9.5, sodium_mg=640, origin="label")

    sync(client, food=[soup])

    page = feed(client)
    [change] = page["changes"]
    assert change["kind"] == "food" and change["id"] == soup["id"] and not page["has_more"]
    assert change["value"] == {
        "entry_date": "2026-12-20", "logged_at": "2026-12-20T12:30:00Z", "name": "Soup", "meal": "lunch",
        "calories_kcal": 210, "protein_g": 9.5, "carbs_g": None, "fat_g": None, "fiber_g": None,
        "sugar_g": None, "sodium_mg": 640, "origin": "label", "source_name": None,
    }
    assert change["copy_of"] is None
    assert feed(client, page["cursor"])["changes"] == []


def test_the_latest_edit_wins_in_any_order(client) -> None:
    log_id = str(uuid4())
    sync(client, food=[food(log_id, edited="2026-12-20T15:00:00Z", calories_kcal=300)])

    receipt = sync(client, food=[food(log_id, edited="2026-12-20T14:00:00Z", calories_kcal=100)])

    assert receipt["acknowledgements"][0]["value"]["calories_kcal"] == 300
    assert day_of(client)["totals"]["calories_kcal"] == 300


def test_a_deleted_log_loses_its_values_and_cannot_come_back_from_an_older_edit(client, session) -> None:
    log_id = str(uuid4())
    sync(client, food=[food(log_id, name="Cake", calories_kcal=400)])
    sync(client, food=[removal(log_id, "2026-12-20T16:00:00Z")])

    sync(client, food=[food(log_id, edited="2026-12-20T15:00:00Z", calories_kcal=400)])

    assert [(item["deleted"], item["value"]) for item in feed(client)["changes"]] == [(True, None)]
    row = session.scalar(select(FoodLog))
    assert row.name is None and row.calories_kcal is None and row.entry_date is None
    assert day_of(client)["is_known"] is False


def test_only_food_makes_a_day_known_and_missing_nutrients_stay_unknown(client) -> None:
    drink = food() | {"value": {"entry_date": str(DAY), "logged_at": "2026-12-20T09:00:00Z",
                                "origin": "manual", "amount_ml": 250}}
    sync(client, water=[drink])
    assert day_of(client) == {"date": "2026-12-20", "is_known": False, "totals": None, "water_ml": 250}

    sync(client, food=[food(calories_kcal=100, protein_g=5), food(calories_kcal=50)])

    day = day_of(client)
    assert day["is_known"] is True
    assert (day["totals"]["calories_kcal"], day["totals"]["protein_g"], day["totals"]["fat_g"]) == (150, 5, None)


def test_the_change_feed_pages_across_food_and_water(client) -> None:
    drink = {"entry_date": str(DAY), "logged_at": "2026-12-20T09:00:00Z", "origin": "manual", "amount_ml": 250}
    sync(client, food=[food(), food()], water=[food() | {"value": drink}])
    sync(client, food=[food()])

    seen, cursor, has_more = [], 0, True
    while has_more:
        page = feed(client, cursor, limit=1)
        seen += [(item["kind"], item["revision"]) for item in page["changes"]]
        cursor, has_more = page["cursor"], page["has_more"]

    assert seen == [("food", 1), ("food", 2), ("water", 3), ("food", 4)]


@pytest.mark.parametrize(
    "value",
    [{"calories_kcal": -1}, {"calories_kcal": 1e9}, {"meal": "brunch"}, {"origin": "imported"}, {"extra": 1}],
)
def test_bad_values_are_refused_without_being_repeated(client, value) -> None:
    assert sync(client, status=422, food=[food(**value)]) == {"detail": "Invalid nutrition request"}
    assert feed(client)["changes"] == []


def test_a_change_from_a_fast_clock_is_held_back_and_the_rest_is_saved(client) -> None:
    ahead = (utcnow() + timedelta(hours=1)).isoformat()

    detail = sync(client, status=422, food=[food(edited=ahead), food(calories_kcal=80)])["detail"]

    assert detail["code"] == "clock_ahead"
    assert [item["value"]["calories_kcal"] for item in feed(client)["changes"]] == [80]


DEFICIT = {"balance_from_kcal": -200, "balance_to_kcal": -100}


def goal(start: str = str(DAY), *, edited: str = "2026-12-20T13:00:00Z", **value) -> dict:
    return {"start_date": start, "edited_at": edited, "mutation_id": str(uuid4()), "value": value}


def test_goals_keep_their_history_and_reach_other_devices(client) -> None:
    sync(client, food=[food()], goals=[goal("2026-12-01", **DEFICIT), goal(protein_g=140)])
    sync(client, goals=[goal(edited="2026-12-20T14:00:00Z", protein_g=150, fat_g=70)])
    sync(client, goals=[goal(edited="2026-12-20T12:00:00Z", protein_g=90)])

    goals = {item["start_date"]: item["value"] for item in feed(client)["changes"] if item["kind"] == "goal"}

    assert goals == {
        "2026-12-01": {**DEFICIT, "protein_g": None, "carbs_g": None, "fat_g": None},
        "2026-12-20": {
            "balance_from_kcal": None, "balance_to_kcal": None, "protein_g": 150, "carbs_g": None, "fat_g": 70,
        },
    }


def burned(client, start: date, end: date) -> list[tuple]:
    days = client.get("/nutrition/burned", params={"start": start, "end": end}).json()["days"]
    return [(day["burned_kcal"], day["is_estimate"]) for day in days]


def test_burned_calories_estimate_the_rest_of_today(client, session, user) -> None:
    today = local_date_for_profile(get_or_create_profile(session, user.id))

    def day(ago: int) -> date:
        return today - timedelta(days=ago)

    assert burned(client, day(1), today) == [(None, False), (None, True)]

    for ago, total, active in ((3, 2600, 500), (2, 2150, 150), (1, 2300, 300), (0, 900, 150)):
        session.add(DailySummary(
            user_id=user.id, summary_date=day(ago), total_calories=total, active_calories=active,
        ))
    session.commit()

    assert burned(client, day(2), today) == [(2150, False), (2300, False), (2150, True)]


def test_the_burn_estimate_follows_how_total_calories_rise_with_activity() -> None:
    rising = [(active, 1900 + 1.4 * active) for active in range(100, 800, 100)]
    assert estimated_burn(rising, 500) == pytest.approx(2600)
    assert estimated_burn(rising[:3], 200) == pytest.approx(2180)
    assert estimated_burn([(150, 2150)] * 10, 400) == 2400
    falling = [(active, 2500 - active) for active in range(100, 800, 100)]
    assert estimated_burn(falling, 400) == pytest.approx(2100)


def test_goals_can_be_removed_from_a_day_on(client) -> None:
    sync(client, goals=[goal(**DEFICIT)])
    [removed] = sync(client, goals=[goal(edited="2026-12-20T14:00:00Z")])["acknowledgements"]
    assert set(removed["value"].values()) == {None}


@pytest.mark.parametrize("value", [
    {"protein_g": 0}, {"protein_g": -5}, {"fat_g": 1e9}, {"water_ml": 2000}, {"balance_from_kcal": -200},
    {"balance_from_kcal": -100, "balance_to_kcal": -200}, {"balance_from_kcal": -9000, "balance_to_kcal": 0},
])
def test_impossible_goals_are_refused(client, value) -> None:
    assert sync(client, status=422, goals=[goal(**value)]) == {"detail": "Invalid nutrition request"}
    assert feed(client)["changes"] == []


def test_goals_stamped_ahead_of_the_clock_are_held_back(client) -> None:
    ahead = (utcnow() + timedelta(hours=1)).isoformat()
    assert sync(client, status=422, goals=[goal(edited=ahead)])["detail"]["code"] == "clock_ahead"
    assert feed(client)["changes"] == []


def test_logs_belong_to_one_account(client, make_user, signed_in) -> None:
    mine = food(calories_kcal=100)
    sync(client, food=[mine])
    other = signed_in(make_user(), device_id="another-device-0000000000")

    sync(other, food=[food(mine["id"], edited="2026-12-21T00:00:00Z", calories_kcal=999)])

    assert day_of(client)["totals"]["calories_kcal"] == 100
    assert day_of(other)["totals"]["calories_kcal"] == 999


@pytest.mark.parametrize("path", [
    "/nutrition/changes", f"/nutrition/burned?start={DAY}&end={DAY}", f"/nutrition/days?start={DAY}&end={DAY}"])
def test_nutrition_needs_a_login(client, path) -> None:
    client.headers.pop("Authorization")
    assert client.get(path).status_code == 401


def test_day_ranges_are_bounded(client) -> None:
    for path in ("/nutrition/days", "/nutrition/burned"):
        for start, end in (("2026-12-20", "2026-12-19"), ("2025-01-01", "2026-12-20")):
            assert client.get(path, params={"start": start, "end": end}).status_code == 422


def test_export_holds_logs_and_deleting_the_account_erases_them(client, session, user) -> None:
    sync(client, food=[food(name="Porridge")], goals=[goal(**DEFICIT)])

    archive = build_account_export(session, user_id=user.id, categories={"health_and_workouts"}, local_insights=[])
    tables = json.loads(ZipFile(BytesIO(archive.read())).read("health_and_workouts.json"))["tables"]

    assert [row["name"] for row in tables["food_logs"]] == ["Porridge"]
    assert tables["water_logs"] == []
    assert [row["balance_to_kcal"] for row in tables["nutrition_goals"]] == [-100]
    for table in ("food_logs", "water_logs", "nutrition_goals", "nutrition_states"):
        [key] = FoodLog.metadata.tables[table].foreign_keys
        assert key.target_fullname == "users.id" and key.ondelete == "CASCADE"


def google_connection(session, user, scopes=GOOGLE_HEALTH_SCOPES) -> HealthConnection:
    connection = HealthConnection(
        user_id=user.id, granted_scopes=list(scopes), status=ConnectionStatus.connected,
        encrypted_refresh_token=encrypt_secret("refresh-token"),
    )
    session.add(connection)
    session.commit()
    return connection


def google_food(name: str = "one", *, kcal: float = 320, **payload) -> dict:
    return {
        "name": f"users/me/dataTypes/nutrition-log/dataPoints/{name}",
        "dataSource": {"platform": "FITBIT"},
        "nutritionLog": {
            "interval": interval(DAY, "12:00:00", "12:01:00"),
            "foodDisplayName": "Bean chilli",
            "mealType": "LUNCH",
            "energy": {"kcal": kcal},
            "totalCarbohydrate": {"grams": 40},
            "totalFat": {"grams": 8},
            "nutrients": [
                {"nutrient": "PROTEIN", "quantity": {"grams": 18}},
                {"nutrient": "DIETARY_FIBER", "quantity": {"grams": 11}},
                {"nutrient": "SODIUM", "quantity": {"grams": 0.7}},
            ],
        } | payload,
    }


def google_water(milliliters: float = 500) -> dict:
    return {
        "name": "users/me/dataTypes/hydration-log/dataPoints/one",
        "dataSource": {"platform": "FITBIT"},
        "hydrationLog": {
            "interval": interval(DAY, "10:00:00", "10:00:00"), "amountConsumed": {"milliliters": milliliters},
        },
    }


async def sync_google(session, connection, *points) -> FakeHealthClient:
    google = FakeHealthClient(lambda call: [([
        point for point in points if f"/{call['data_type']}/" in point["name"]
    ], None)])
    await sync_google_health_range(
        session, account=connection, start=DAY, end=DAY, client=google,
        data_types=("nutrition-log", "hydration-log"),
    )
    return google


@pytest.mark.asyncio
async def test_google_food_and_water_are_imported(session, user, client) -> None:
    connection = google_connection(session, user)

    google = await sync_google(session, connection, google_food(), google_water())

    assert google.sent("data_type") == ["nutrition-log", "hydration-log"]
    assert 'hydration_log.interval.civil_start_time >= "2026-12-13T00:00:00"' in google.calls[1]["filter_expr"]
    logged, drink = feed(client)["changes"]
    assert logged["value"] == {
        "entry_date": "2026-12-20", "logged_at": "2026-12-20T12:00:00Z", "name": "Bean chilli",
        "meal": "lunch", "calories_kcal": 320, "protein_g": 18, "carbs_g": 40, "fat_g": 8, "fiber_g": 11,
        "sugar_g": None, "sodium_mg": 700, "origin": "imported", "source_name": "Fitbit",
    }
    assert drink["value"]["amount_ml"] == 500


@pytest.mark.asyncio
async def test_google_edits_and_deletions_reach_the_same_log(session, user, client) -> None:
    connection = google_connection(session, user)
    await sync_google(session, connection, google_food("kept"), google_food("removed"), google_water())
    before = feed(client)
    kept_id = next(item["id"] for item in before["changes"] if item["kind"] == "food")

    await sync_google(session, connection, google_food("kept", kcal=350), google_water())

    changes = feed(client, before["cursor"])["changes"]
    assert [item["deleted"] for item in changes] == [False, True]
    assert changes[0]["id"] == kept_id and changes[0]["value"]["calories_kcal"] == 350
    assert day_of(client)["totals"]["calories_kcal"] == 350

    cursor = feed(client)["cursor"]
    await sync_google(session, connection, google_food("kept", kcal=350), google_water())
    assert feed(client, cursor)["changes"] == []


@pytest.mark.asyncio
async def test_food_changed_in_google_within_a_week_is_picked_up(session, user, client) -> None:
    connection = google_connection(session, user)
    eaten, today = DAY - timedelta(days=7), DAY

    async def sync_today(*foods) -> FakeHealthClient:
        google = FakeHealthClient(lambda call: [([
            food for food in foods
            if call["data_type"] == "nutrition-log" and f'>= "{eaten}T00:00:00"' in call["filter_expr"]
        ], None)])
        await sync_google_health_range(
            session, account=connection, start=today - timedelta(days=1), end=today, client=google,
            data_types=("exercise", "nutrition-log", "hydration-log"),
        )
        return google

    def late_food(**values) -> dict:
        return google_food(interval=interval(eaten, "12:00:00", "12:01:00"), **values)

    google = await sync_today(late_food())
    assert day_of(client, eaten)["totals"]["calories_kcal"] == 320
    assert google.calls[0]["data_type"] == "exercise"
    assert f'>= "{today - timedelta(days=1)}T00:00:00"' in google.calls[0]["filter_expr"]

    await sync_today(late_food(kcal=400))
    assert day_of(client, eaten)["totals"]["calories_kcal"] == 400

    await sync_today()
    assert not day_of(client, eaten)["is_known"]


@pytest.mark.asyncio
async def test_a_google_calories_only_log_leaves_carbs_and_fat_unknown(session, user, client) -> None:
    quick_log = google_food(nutrients=[], totalCarbohydrate={"grams": 0}, totalFat={"grams": 0})

    await sync_google(session, google_connection(session, user), quick_log)

    totals = day_of(client)["totals"]
    assert totals["calories_kcal"] == 320
    assert totals["carbs_g"] is None and totals["fat_g"] is None


@pytest.mark.asyncio
async def test_google_records_this_app_wrote_are_skipped(session, user) -> None:
    ours = google_food("ours")
    ours["dataSource"]["application"] = {"googleWebClientId": CLIENT_ID}
    theirs = google_food("theirs")
    theirs["dataSource"]["application"] = {"googleWebClientId": "someone-else"}

    await sync_google(session, google_connection(session, user), ours, theirs)

    assert len(session.scalars(select(FoodLog)).all()) == 1
    assert len(session.scalars(select(RawHealthRecord)).all()) == 1


@pytest.mark.asyncio
async def test_food_is_not_requested_until_it_is_allowed(session, user, client) -> None:
    scopes = [scope for scope in GOOGLE_HEALTH_SCOPES if scope != NUTRITION_SCOPE]
    connection = google_connection(session, user, scopes)

    google = await sync_google(session, connection, google_food())

    assert google.calls == []
    assert session.scalars(select(SyncCursor)).all() == []
    types = {row.data_type for row in prepare_historical_backfill(session, account=connection)}
    assert "steps" in types and "nutrition-log" not in types
    assert client.get("/auth/me").json()["health_connection"]["nutrition_granted"] is False


def test_allowing_food_later_imports_its_own_ninety_days(session, user, monkeypatch, client) -> None:
    connection = google_connection(session, user, [])
    monkeypatch.setattr(sync_service, "utcnow", lambda: datetime(2026, 10, 1, 12, tzinfo=UTC))
    for row in prepare_historical_backfill(session, account=connection):
        row.status = SyncStatus.succeeded
    connection.granted_scopes = [NUTRITION_SCOPE]
    session.commit()
    monkeypatch.setattr(sync_service, "utcnow", lambda: datetime(2026, 12, 20, 12, tzinfo=UTC))

    rows = {row.data_type: row for row in prepare_historical_backfill(session, account=connection)}

    assert (rows["steps"].range_end, rows["steps"].status) == (date(2026, 10, 1), SyncStatus.succeeded)
    assert (rows["nutrition-log"].range_start, rows["nutrition-log"].range_end) == (date(2026, 9, 22), DAY)
    progress = client.get("/sync/current/status").json()["historical_backfill"]
    assert progress["total_sources"] == len(rows)
    assert progress["completed_sources"] == len(rows) - 2


@pytest.fixture
def upload(session, client, monkeypatch):
    rebuilds = []
    monkeypatch.setattr("app.api.routes.device_uploads.enqueue_score_rebuild",
                        lambda *args: rebuilds.append(args) or True)
    assert client.post("/connections/apple-health").status_code == 200

    def _upload(data_type: str, *samples: dict, deleted: tuple[str, ...] = ()) -> None:
        response = client.post("/ingest/apple-health/batches", json={
            "data_type": data_type, "phase": "current", "range_start": "2026-12-07",
            "range_end": str(DAY), "samples": samples, "deleted_ids": deleted, "final": True,
        })
        assert response.status_code == 200, response.text
        assert rebuilds == []

    return _upload


def apple_sample(record_id: str, *, app: str = "com.example.food", at: str = "2026-12-20T18:00:00Z", **fields):
    return {"id": record_id, "start": at, "end": at, "source": {"bundle_id": app, "name": "Food App"}} | fields


def test_apple_health_foods_and_water_are_imported(upload, client) -> None:
    upload(FOOD, apple_sample("A", nutrients={"calories_kcal": 500, "protein_g": 30, "caffeine_mg": 5},
                              metadata={"HKFoodType": "Salmon"}))
    upload(WATER, apple_sample("B", value=330, unit="mL"), apple_sample("C", value=1, unit="L"))

    meal, drink = feed(client)["changes"]
    assert (meal["value"]["name"], meal["value"]["calories_kcal"], meal["value"]["protein_g"]) == ("Salmon", 500, 30)
    assert (meal["value"]["origin"], meal["value"]["source_name"]) == ("imported", "Food App")
    assert drink["value"]["amount_ml"] == 330


def test_nutrients_an_app_saved_separately_become_one_food(upload, client) -> None:
    upload(FOOD,
           apple_sample("A", standalone=True, nutrients={"calories_kcal": 200}),
           apple_sample("B", standalone=True, nutrients={"protein_g": 12}),
           apple_sample("C", standalone=True, nutrients={"calories_kcal": 90}, app="com.example.other"))
    upload(FOOD, apple_sample("D", standalone=True, nutrients={"fat_g": 4}))

    foods = sorted((item["value"]["calories_kcal"], item["value"]["protein_g"], item["value"]["fat_g"])
                   for item in feed(client)["changes"])
    assert foods == [(90, None, None), (200, 12, 4)]

    upload(FOOD, deleted=("A",))
    assert day_of(client)["totals"]["calories_kcal"] == 90
    upload(FOOD, deleted=("B", "D"))
    assert sorted(item["deleted"] for item in feed(client)["changes"]) == [False, True]


def test_foods_an_app_saved_at_the_same_time_stay_separate(upload, client) -> None:
    upload(FOOD, *(
        apple_sample(f"{name}-{nutrient}", standalone=True, nutrients={nutrient: amount},
                     metadata={"HKFoodType": name})
        for name, nutrient, amount in (
            ("Sub", "calories_kcal", 400), ("Cookie", "calories_kcal", 220),
            ("Sub", "protein_g", 30), ("Cookie", "protein_g", 3),
        )
    ))

    foods = {item["value"]["name"]: item["value"] for item in feed(client)["changes"]}
    assert (foods["Sub"]["calories_kcal"], foods["Sub"]["protein_g"]) == (400, 30)
    assert (foods["Cookie"]["calories_kcal"], foods["Cookie"]["protein_g"]) == (220, 3)


def test_deleting_a_food_in_apple_health_removes_it(upload, client) -> None:
    upload(FOOD, apple_sample("A", nutrients={"calories_kcal": 500}))

    upload(FOOD, deleted=("A",))
    upload(FOOD, apple_sample("A", nutrients={"calories_kcal": 500}))

    assert [(item["deleted"], item["value"]) for item in feed(client)["changes"]] == [(True, None)]


def test_food_after_midnight_belongs_to_the_local_day(upload, session, user) -> None:
    upload(WATER, apple_sample("A", at="2026-12-21T00:30:00+01:00", value=200, unit="mL"))

    [day] = nutrition_days(session, user.id, DAY, DAY)
    assert day["water_ml"] == 200


def test_imported_logs_cannot_be_edited(upload, client) -> None:
    upload(WATER, apple_sample("A", value=330, unit="mL"))
    log_id = feed(client)["changes"][0]["id"]

    detail = sync(client, status=422, water=[removal(log_id, "2026-12-21T00:00:00Z")])["detail"]

    assert detail["code"] == "imported_log"
    assert day_of(client)["water_ml"] == 330


CHILLI = {"nutrients": {"calories_kcal": 320, "protein_g": 18}, "metadata": {"HKFoodType": "bean  Chilli"}}


class Switcher:
    """Imports the same entries through Google and Apple Health, connecting whichever one is used."""

    def __init__(self, session, user, client) -> None:
        self.session, self.user, self.client = session, user, client
        self.google = google_connection(session, user)

    async def from_google(self, *points) -> None:
        self.session.expire_all()
        if apple := active_apple_health_connection(self.session, self.user.id):
            apple.status = ConnectionStatus.disconnected
            self.session.flush()
            self.google.status = ConnectionStatus.connected
            self.google.encrypted_refresh_token = encrypt_secret("refresh-token")
            self.session.commit()
        await sync_google(self.session, self.google, *points)

    def from_apple(self, *foods: dict, water: tuple[dict, ...] = (), deleted: tuple[str, ...] = ()) -> None:
        assert self.client.post("/connections/apple-health").status_code == 200
        for data_type, samples in ((FOOD, foods), (WATER, water)):
            response = self.client.post("/ingest/apple-health/batches", json={
                "data_type": data_type, "phase": "current", "range_start": "2026-12-07",
                "range_end": str(DAY), "samples": samples, "deleted_ids": deleted, "final": True,
            })
            assert response.status_code == 200, response.text


@pytest.fixture
def switcher(session, user, client, google_api, monkeypatch) -> Switcher:
    monkeypatch.setattr("app.api.routes.device_uploads.enqueue_score_rebuild", lambda *args: True)
    return Switcher(session, user, client)


def apple_food(record_id: str = "A", *, at: str = "2026-12-20T12:00:00Z", **fields) -> dict:
    return apple_sample(record_id, at=at, **CHILLI | fields)


def apple_water(record_id: str = "W", value: float = 500) -> dict:
    return apple_sample(record_id, at="2026-12-20T10:00:00Z", value=value, unit="mL")


def counted(client) -> tuple[float | None, float | None]:
    """The day's calories and water, checked against what a phone adds up from the change feed."""
    day = day_of(client)
    values = [item["value"] for item in feed(client)["changes"] if not item["deleted"] and not item["copy_of"]]
    foods = [value for value in values if "calories_kcal" in value]
    for nutrient, total in (day["totals"] or {}).items():
        known = [value[nutrient] for value in foods if value[nutrient] is not None]
        assert total == (sum(known) if known else None)
    assert (day["water_ml"] or 0) == sum(value.get("amount_ml", 0) for value in values)
    return (day["totals"] or {}).get("calories_kcal"), day["water_ml"]


@pytest.mark.asyncio
async def test_food_and_water_count_once_through_every_switch(switcher, client) -> None:
    sync(client, food=[food(name="Bean chilli", logged_at="2026-12-20T12:00:00Z", calories_kcal=320)])
    await switcher.from_google(google_food(), google_water())
    assert counted(client) == (640, 500)

    switcher.from_apple(apple_food(), water=(apple_water(),))
    assert counted(client) == (640, 500)

    await switcher.from_google(google_food(), google_water())
    assert counted(client) == (640, 500)
    await switcher.from_google(google_food(kcal=400), google_water(300))
    assert counted(client) == (720, 300)
    await switcher.from_google()
    assert counted(client) == (320, None)


@pytest.mark.asyncio
async def test_switching_from_apple_health_to_google_counts_once(switcher, client) -> None:
    switcher.from_apple(apple_food(), water=(apple_water(),))
    cursor = feed(client)["cursor"]

    await switcher.from_google(google_food(), google_water())

    assert counted(client) == (320, 500)
    changed = feed(client, cursor)["changes"]
    assert sorted(item["copy_of"] is not None for item in changed) == [False, False, True, True]


@pytest.mark.asyncio
async def test_only_exact_copies_from_another_source_are_left_out(switcher, client) -> None:
    await switcher.from_google(google_food("one"), google_food("two"), google_food("only here", kcal=90))

    switcher.from_apple(
        apple_food("A"),
        apple_food("B", metadata={"HKFoodType": "Rice"}),
        apple_food("C", at="2026-12-20T12:01:00Z"),
        apple_food("D", nutrients={"calories_kcal": 322}),
    )
    assert counted(client) == (320 * 2 + 90 + 320 + 320 + 322, None)

    switcher.from_apple(apple_food("E", at="2026-12-20T12:00:59Z"), apple_food("F"))
    assert counted(client) == (320 * 2 + 90 + 320 + 320 + 322 + 320, None)


@pytest.mark.asyncio
async def test_edits_and_deletions_after_a_switch_never_bring_the_copy_back(switcher, client) -> None:
    await switcher.from_google(google_food())
    switcher.from_apple(apple_food())

    switcher.from_apple(apple_food(nutrients={"calories_kcal": 500}))
    assert counted(client) == (500, None)
    assert day_of(client)["totals"]["fiber_g"] is None

    switcher.from_apple(deleted=("A",))
    assert counted(client) == (None, None)
    await switcher.from_google(google_food())
    assert counted(client) == (None, None)


@pytest.mark.asyncio
async def test_a_counted_food_takes_what_it_is_missing_from_its_copy(switcher, client) -> None:
    await switcher.from_google(google_food())

    switcher.from_apple(apple_food())

    [value] = [item["value"] for item in feed(client)["changes"] if not item["copy_of"]]
    assert (value["meal"], value["fiber_g"], value["source_name"]) == ("lunch", 11, "Food App")
    assert day_of(client)["totals"]["fiber_g"] == 11
    assert counted(client) == (320, None)


def correction(log_id: str, *, edited: str = "2026-12-20T20:00:00Z", **value) -> dict:
    return {"id": log_id, "edited_at": edited, "mutation_id": str(uuid4()), "value": value or None}


def only_log(client) -> dict:
    [log] = [item for item in feed(client)["changes"] if not item["copy_of"] and not item["deleted"]]
    return log


def test_a_correction_wins_over_the_import_without_changing_it(upload, client, session) -> None:
    upload(FOOD, apple_sample("A", nutrients={"calories_kcal": 500, "protein_g": 30}))
    before = feed(client)
    log_id = before["changes"][0]["id"]

    [receipt] = sync(client, food_corrections=[
        correction(log_id, calories_kcal=650, meal="dinner", name=" Salmon ")
    ])["acknowledgements"]

    [change] = feed(client, before["cursor"])["changes"]
    assert change == receipt
    assert change["value"] == before["changes"][0]["value"]
    assert change["correction"]["value"] == {"calories_kcal": 650, "meal": "dinner", "name": "Salmon"}
    assert (day_of(client)["totals"]["calories_kcal"], day_of(client)["totals"]["protein_g"]) == (650, 30)

    # A later import updates what was not corrected.
    upload(FOOD, apple_sample("A", nutrients={"calories_kcal": 520, "protein_g": 35}))
    assert only_log(client)["value"]["calories_kcal"] == 520
    assert (day_of(client)["totals"]["calories_kcal"], day_of(client)["totals"]["protein_g"]) == (650, 35)

    sync(client, food_corrections=[correction(log_id, edited="2026-12-20T19:00:00Z", calories_kcal=1)])
    assert day_of(client)["totals"]["calories_kcal"] == 650
    sync(client, food_corrections=[correction(log_id, edited="2026-12-20T21:00:00Z")])
    assert day_of(client)["totals"]["calories_kcal"] == 520
    assert only_log(client)["correction"]["value"] is None


def test_a_corrected_time_moves_the_food_to_its_day(upload, client) -> None:
    upload(FOOD, apple_sample("A", nutrients={"calories_kcal": 500}))
    moved = correction(only_log(client)["id"], entry_date="2026-12-01", logged_at="2026-12-01T19:00:00Z")

    sync(client, food_corrections=[moved])

    assert day_of(client)["is_known"] is False
    assert day_of(client, date(2026, 12, 1))["totals"]["calories_kcal"] == 500


def test_an_imported_log_can_be_left_out_and_counted_again(upload, client) -> None:
    upload(FOOD, apple_sample("A", nutrients={"calories_kcal": 500}))
    upload(WATER, apple_sample("B", value=330, unit="mL"))
    ids = {item["kind"]: item["id"] for item in feed(client)["changes"]}

    sync(client, food_corrections=[correction(ids["food"], counts=False)],
         water_corrections=[correction(ids["water"], counts=False)])
    assert day_of(client) == {"date": "2026-12-20", "is_known": False, "totals": None, "water_ml": None}

    later = "2026-12-20T21:00:00Z"
    sync(client, food_corrections=[correction(ids["food"], edited=later, counts=True)],
         water_corrections=[correction(ids["water"], edited=later)])
    assert (day_of(client)["totals"]["calories_kcal"], day_of(client)["water_ml"]) == (500, 330)


def test_deleting_the_import_drops_its_correction(upload, client) -> None:
    upload(FOOD, apple_sample("A", nutrients={"calories_kcal": 500}))
    log_id = only_log(client)["id"]
    sync(client, food_corrections=[correction(log_id, name="Private")])

    upload(FOOD, deleted=("A",))
    [receipt] = sync(client, food_corrections=[correction(log_id, calories_kcal=1)])["acknowledgements"]

    assert receipt["deleted"] and receipt["correction"] is None
    assert day_of(client)["is_known"] is False


def test_only_imported_logs_take_corrections(client) -> None:
    mine = food(calories_kcal=100)
    sync(client, food=[mine])
    for log_id in (mine["id"], str(uuid4())):
        detail = sync(client, status=422, food_corrections=[correction(log_id, calories_kcal=1)])["detail"]
        assert detail["code"] == "not_imported"


@pytest.mark.parametrize("value", [
    {"calories_kcal": -1}, {"meal": "brunch"}, {"entry_date": "2026-12-01"}, {"logged_at": "2026-12-01T19:00:00Z"},
    {"source_name": "Mine"}, {"counts": "no"},
])
def test_impossible_corrections_are_refused(upload, client, value) -> None:
    upload(FOOD, apple_sample("A", nutrients={"calories_kcal": 500}))
    bad = correction(only_log(client)["id"], **value)
    assert sync(client, status=422, food_corrections=[bad]) == {"detail": "Invalid nutrition request"}
    assert only_log(client)["correction"] is None


def test_corrections_stamped_ahead_of_the_clock_are_held_back(upload, client) -> None:
    upload(FOOD, apple_sample("A", nutrients={"calories_kcal": 500}))
    ahead = (utcnow() + timedelta(hours=1)).isoformat()
    bad = correction(only_log(client)["id"], edited=ahead, calories_kcal=1)
    assert sync(client, status=422, food_corrections=[bad])["detail"]["code"] == "clock_ahead"
    assert only_log(client)["correction"] is None


@pytest.mark.asyncio
async def test_a_correction_follows_the_food_through_every_switch(switcher, client) -> None:
    await switcher.from_google(google_food())
    google_id = only_log(client)["id"]
    sync(client, food_corrections=[correction(google_id, calories_kcal=400)])

    switcher.from_apple(apple_food())
    assert only_log(client)["id"] != google_id
    assert day_of(client)["totals"]["calories_kcal"] == 400
    assert day_of(client)["totals"]["fiber_g"] == 11

    # A phone that has not heard of the switch still corrects the log it knows.
    receipts = sync(client, food_corrections=[
        correction(google_id, edited="2026-12-20T21:00:00Z", calories_kcal=450)
    ])["acknowledgements"]
    assert {item["correction"]["value"]["calories_kcal"] for item in receipts} == {450}
    assert day_of(client)["totals"]["calories_kcal"] == 450

    sync(client, food_corrections=[correction(only_log(client)["id"], edited="2026-12-20T22:00:00Z")])
    await switcher.from_google(google_food(kcal=330))
    assert only_log(client)["id"] == google_id
    assert day_of(client)["totals"]["calories_kcal"] == 330


@pytest.mark.asyncio
async def test_migration_corrects_days_that_were_already_doubled(switcher, client, monkeypatch) -> None:
    monkeypatch.setattr("app.services.nutrition_storage._count_instead_of_copies", lambda *args: None)
    await switcher.from_google(google_food("one"), google_food("two"), google_water())
    parts = [
        apple_food(name, standalone=True, nutrients=nutrients)
        for name, nutrients in (("A", {"calories_kcal": 320}), ("B", {"protein_g": 18}))
    ]
    switcher.from_apple(*parts, water=(apple_water(),))
    assert counted(client) == (960, 1000)
    before = feed(client)["changes"]
    migration = import_module("migrations.versions.0037_nutrition_log_copies")
    with engine.begin() as bind:
        for table in ("food_logs", "water_logs"):
            bind.exec_driver_sql(f"UPDATE {table} SET connection_id = NULL")

    with engine.begin() as bind:
        migration.mark_existing_copies(bind)

    assert counted(client) == (640, 500)
    after = feed(client)
    values = {item["id"]: item["value"] for item in after["changes"] if item["copy_of"]}
    assert values == {item["id"]: item["value"] for item in before if item["id"] in values}
    apple_id = active_apple_health_connection(switcher.session, switcher.user.id).id
    switcher.session.expire_all()
    rows = [*switcher.session.scalars(select(FoodLog)), *switcher.session.scalars(select(WaterLog))]
    assert sorted(row.connection_id == apple_id for row in rows if row.copy_of is None) == [False, True, True]
    switcher.session.rollback()
    with engine.begin() as bind:
        migration.mark_existing_copies(bind)
    assert feed(client) == after


def test_migration_forgets_syncs_that_ran_without_permission(session, user) -> None:
    connection = google_connection(session, user)
    for data_type in ("nutrition-log", "steps"):
        session.add(SyncCursor(connection_id=connection.id, data_type=data_type, status=SyncStatus.failed))
        session.add(HistoricalBackfill(connection_id=connection.id, data_type=data_type,
                                       range_start=DAY, range_end=DAY))
    session.commit()
    logs, copies, corrections = (
        import_module(f"migrations.versions.{name}")
        for name in ("0036_nutrition_logs", "0037_nutrition_log_copies", "0040_nutrition_corrections")
    )

    with engine.begin() as bind, Operations.context(MigrationContext.configure(bind)):
        corrections.downgrade()
        copies.downgrade()
        logs.downgrade()
        logs.upgrade()
        copies.upgrade()
        corrections.upgrade()

    assert session.scalars(select(SyncCursor.data_type)).all() == ["steps"]
    assert session.scalars(select(HistoricalBackfill.data_type)).all() == ["steps"]
    assert session.scalars(select(WaterLog)).all() == []
