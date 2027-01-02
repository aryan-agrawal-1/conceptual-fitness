from __future__ import annotations

from datetime import UTC, date, datetime, time, timedelta
from zoneinfo import ZoneInfo

import httpx
import pytest
from fastapi.testclient import TestClient
from sqlalchemy import select

from app.api.routes import sync as sync_routes
from app.core.config import GOOGLE_HEALTH_SCOPES
from app.core.security import encrypt_secret
from app.google_health.client import GoogleHealthAPIError, GoogleHealthClient
from app.google_health.data_types import MVP_SYNC_DATA_TYPES
from app.main import app
from app.models import (
    ConnectionStatus,
    DailySummary,
    HealthConnection,
    HistoricalBackfill,
    MetricDailyRollup,
    MetricHourlyRollup,
    MetricInterval,
    MetricMinuteRollup,
    MetricSample,
    RawHealthRecord,
    SleepSession,
    SyncCursor,
    SyncStatus,
    User,
    UserProfile,
    Workout,
)
from app.services import sync as sync_service
from app.services.google_access import GOOGLE_ACCESS_ENDED, GoogleAccessEndedError
from app.services.metric_rollups import HighVolumeRecord, replace_high_volume_rollups
from app.services.sync import (
    SyncResult,
    run_historical_backfill,
    sync_google_health_range,
    sync_window_from_cursors,
)
from app.tasks import sync as sync_tasks
from tests.google_points import civil, interval, sample_time

TODAY = date(2026, 6, 21)
JUNE_18 = date(2026, 6, 18)
JUNE_24 = date(2026, 6, 24)
RETRY_URL = "/sync/current/historical-backfill/retry"


class FakeHealthClient:
    def __init__(self, pages=None, rollup_pages=None) -> None:
        self.pages = pages or (lambda call: [([], None)])
        self.rollup_pages = rollup_pages
        self.calls: list[dict[str, object]] = []

    async def refresh_access_token(self, refresh_token: str) -> dict[str, str]:
        assert refresh_token == "refresh-token"
        return {"access_token": "access-token"}

    async def iter_data_point_pages_with_tokens(self, data_type: str, access_token: str, **options):
        for page in self.pages(self.record(data_type, access_token, options)):
            yield page

    async def roll_up(self, data_type: str, access_token: str, **options) -> dict[str, object]:
        points, page_token = self.rollup_pages(self.record(data_type, access_token, options))
        return {"rollupDataPoints": points, "nextPageToken": page_token}

    def record(self, data_type: str, access_token: str, options: dict) -> dict[str, object]:
        assert access_token == "access-token"
        call = {"index": len(self.calls), "data_type": data_type, **options}
        self.calls.append(call)
        return call

    def sent(self, option: str) -> list[object]:
        return [call[option] for call in self.calls]


class RecordedSync:
    def __init__(self) -> None:
        self.calls: list[dict[str, object]] = []

    async def __call__(self, session, *, account, start, end, data_types=("steps",), **options):
        self.calls.append({"start": start, "end": end, "data_types": data_types})
        return SyncResult(account.id, start, end, 3, 2, list(data_types))


@pytest.fixture(autouse=True)
def isolate_backfill_queue(monkeypatch):
    monkeypatch.setattr(sync_routes, "enqueue_historical_backfill", lambda account_id: True)
    monkeypatch.setattr(sync_tasks, "enqueue_historical_backfill", lambda account_id: True)


@pytest.fixture
def account(session) -> HealthConnection:
    return connected_account(session)


@pytest.fixture
def api(session, account, auth_headers) -> TestClient:
    session.commit()
    return TestClient(app, headers=auth_headers(session.get(User, account.user_id)))


@pytest.fixture
def recorded_sync(monkeypatch) -> RecordedSync:
    recorder = RecordedSync()
    for module in (sync_service, sync_tasks, sync_routes):
        monkeypatch.setattr(module, "sync_google_health_range", recorder)
    return recorder


@pytest.fixture
def skip_rebuilds(monkeypatch) -> None:
    monkeypatch.setattr(sync_service, "rebuild_daily_summaries", lambda *args, **kwargs: None)
    monkeypatch.setattr(sync_service, "rebuild_derived_scores", lambda *args, **kwargs: None)


@pytest.fixture
def only_sleep(monkeypatch) -> None:
    monkeypatch.setattr(sync_service, "MVP_SYNC_DATA_TYPES", ("sleep",))


def connected_account(session, health_id: str = "health-id") -> HealthConnection:
    user = User()
    session.add(user)
    session.flush()
    account = HealthConnection(
        user_id=user.id,
        external_user_id=health_id,
        external_legacy_user_id=f"legacy-{health_id}",
        granted_scopes=list(GOOGLE_HEALTH_SCOPES),
        encrypted_refresh_token=encrypt_secret("refresh-token"),
        status=ConnectionStatus.connected,
    )
    session.add(account)
    session.flush()
    return account


def set_now(monkeypatch, now: datetime) -> None:
    monkeypatch.setattr(sync_service, "utcnow", lambda: now)


def set_today(monkeypatch, day: date) -> None:
    set_now(monkeypatch, datetime.combine(day, time(12), UTC))


def set_timezone(session, account: HealthConnection, zone: str) -> None:
    session.add(UserProfile(user_id=account.user_id, timezone=zone))
    session.commit()


def add_cursor(
    session,
    account: HealthConnection,
    data_type: str,
    *,
    status: SyncStatus = SyncStatus.succeeded,
    day: date | None = None,
    **fields,
) -> SyncCursor:
    values = {"last_successful_start": day, "last_successful_end": day} | fields
    cursor = SyncCursor(connection_id=account.id, data_type=data_type, status=status, **values)
    session.add(cursor)
    session.commit()
    return cursor


def add_all_cursors(session, account: HealthConnection, day: date) -> None:
    for data_type in MVP_SYNC_DATA_TYPES:
        add_cursor(session, account, data_type, day=day)


def add_backfill(session, account: HealthConnection, data_type: str, **fields) -> None:
    window = {"range_start": date.today() - timedelta(days=89), "range_end": date.today()}
    session.add(
        HistoricalBackfill(connection_id=account.id, data_type=data_type, **(window | fields))
    )
    session.commit()


def cursor_for(session, account: HealthConnection, data_type: str) -> SyncCursor:
    return session.scalar(
        select(SyncCursor).where(
            SyncCursor.connection_id == account.id, SyncCursor.data_type == data_type
        )
    )


def rows_of(session, model, metric: str) -> list:
    return session.scalars(select(model).where(model.metric == metric)).all()


async def sync_days(session, account, client, start: date, end: date, *data_types: str, **options):
    return await sync_google_health_range(
        session,
        account=account,
        start=start,
        end=end,
        data_types=data_types,
        client=client,
        **options,
    )


def midnight(day: date) -> datetime:
    return datetime.combine(day, time.min, UTC)


def date_filter(path: str, start: str, end: str) -> str:
    return f'{path} >= "{start}" AND {path} < "{end}"'


def sleep_point(day: date) -> dict[str, object]:
    return {
        "dataPointName": f"users/me/dataTypes/sleep/dataPoints/{day}",
        "sleep": {
            "interval": interval(day, "00:00:00", "07:00:00"),
            "summary": {"minutesAsleep": "420"},
        },
    }


def daily_heart_rate_pages(call):
    day = date(2026, 6, 16) + timedelta(days=call["index"])
    yield [
        {
            "dataPointName": f"users/me/dataTypes/heart-rate/dataPoints/{call['index']}",
            "heartRate": {"sampleTime": sample_time(day, "12:00:00"), "beatsPerMinute": "72"},
        }
    ], None


@pytest.mark.parametrize(
    ("synced_through", "expected_start"),
    [
        pytest.param({}, date(2026, 6, 8), id="no_cursors"),
        pytest.param(
            {"steps": date(2026, 6, 20), "sleep": JUNE_18}, date(2026, 6, 17), id="oldest_cursor"
        ),
        pytest.param({"steps": date(2026, 6, 20)}, date(2026, 6, 8), id="missing_type"),
        pytest.param(
            {"steps": date(2026, 6, 20), "sleep": None}, date(2026, 6, 19), id="known_failed_type"
        ),
    ],
)
def test_sync_window_from_cursors(session, account, synced_through, expected_start) -> None:
    for data_type, day in synced_through.items():
        status = SyncStatus.succeeded if day else SyncStatus.failed
        add_cursor(session, account, data_type, day=day, status=status)

    window = sync_window_from_cursors(
        session, account=account, data_types=("steps", "sleep"), today=TODAY
    )

    assert (window.start, window.end) == (expected_start, TODAY)


@pytest.mark.parametrize(
    ("zone", "now", "local_today"),
    [
        ("Pacific/Auckland", datetime(2026, 6, 20, 20, tzinfo=UTC), TODAY),
        ("America/Los_Angeles", datetime(2026, 6, 22, 3, tzinfo=UTC), TODAY),
    ],
)
def test_sync_windows_end_on_the_users_local_day(
    session, account, monkeypatch, zone, now, local_today
) -> None:
    set_timezone(session, account, zone)
    set_now(monkeypatch, now)

    assert sync_window_from_cursors(session, account=account).end == local_today
    rows = sync_service.prepare_historical_backfill(session, account=account)
    assert {row.range_end for row in rows} == {local_today}


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("zone", "now", "day_start", "day_end"),
    [
        (
            "America/Los_Angeles", "2026-06-22T03:00:00Z",
            "2026-06-21T07:00:00Z", "2026-06-22T07:00:00Z",
        ),
        (
            "Asia/Tokyo", "2026-06-20T20:00:00Z",
            "2026-06-20T15:00:00Z", "2026-06-21T15:00:00Z",
        ),
    ],
)
async def test_a_sync_reads_the_whole_local_day(
    session, account, monkeypatch, skip_rebuilds, zone, now, day_start, day_end
) -> None:
    set_timezone(session, account, zone)
    set_now(monkeypatch, datetime.fromisoformat(now))
    today = sync_window_from_cursors(session, account=account).end
    client = FakeHealthClient()

    await sync_days(
        session, account, client, today, today, "heart-rate", "weight", now=datetime.fromisoformat(now)
    )

    filters = dict(zip(client.sent("data_type"), client.sent("filter_expr"), strict=True))
    assert today == TODAY
    assert filters == {
        "heart-rate": date_filter("heart_rate.sample_time.physical_time", day_start, now),
        "weight": date_filter("weight.sample_time.physical_time", day_start, day_end),
    }


@pytest.mark.asyncio
async def test_evening_heart_rate_is_kept_west_of_utc(session, account, skip_rebuilds) -> None:
    zone = ZoneInfo("America/Los_Angeles")
    set_timezone(session, account, zone.key)
    start = datetime.combine(JUNE_18, time.min, zone).astimezone(UTC)
    readings = [start + timedelta(hours=hour) for hour in range(72)]
    client = FakeHealthClient(
        lambda call: [
            (
                [
                    {
                        "heartRate": {
                            "beatsPerMinute": 60,
                            "sampleTime": {
                                "physicalTime": observed_at.isoformat(),
                                "civilTime": civil(observed_at.astimezone(zone).date()),
                            },
                        }
                    }
                    for observed_at in readings
                ],
                None,
            )
        ]
    )

    last_day = JUNE_18 + timedelta(days=2)
    await sync_days(
        session, account, client, JUNE_18, last_day, "heart-rate", now=start + timedelta(hours=72)
    )

    assert len(rows_of(session, MetricMinuteRollup, "heart_rate")) == len(readings)


def test_current_sync_requests_last_night_east_of_utc(
    session, account, api, monkeypatch, recorded_sync
) -> None:
    set_timezone(session, account, "Pacific/Auckland")
    set_now(monkeypatch, datetime(2026, 6, 20, 20, tzinfo=UTC))

    assert api.post("/sync/current").json()["status"] == "synced"
    assert recorded_sync.calls[0]["end"] == TODAY


@pytest.mark.asyncio
@pytest.mark.parametrize("status", [SyncStatus.failed, SyncStatus.running])
async def test_sync_after_an_unread_page_fetches_every_record(
    session, account, monkeypatch, skip_rebuilds, status
) -> None:
    nights = [TODAY - timedelta(days=offset) for offset in range(20)]
    add_cursor(session, account, "sleep", day=nights[-1])
    set_today(monkeypatch, TODAY)
    is_down = True

    def pages(call):
        if call["page_token"] is None:
            yield [sleep_point(day) for day in nights[:10]], "page-2"
        if is_down:
            raise GoogleHealthAPIError("temporary failure")
        yield [sleep_point(day) for day in nights[10:]], None

    client = FakeHealthClient(pages)
    window = sync_window_from_cursors(session, account=account, data_types=("sleep",))
    await sync_days(session, account, client, window.start, window.end, "sleep")
    assert len(session.scalars(select(SleepSession)).all()) == 10
    cursor_for(session, account, "sleep").status = status
    session.commit()

    is_down = False
    retried = sync_window_from_cursors(session, account=account, data_types=("sleep",))
    assert retried == window
    await sync_days(session, account, client, retried.start, retried.end, "sleep")

    assert set(session.scalars(select(SleepSession.civil_date))) == set(nights)
    was_interrupted = status == SyncStatus.running
    assert client.sent("page_token") == [None, "page-2" if was_interrupted else None]
    caught_up = sync_window_from_cursors(session, account=account, data_types=("sleep",))
    assert caught_up.start == TODAY - timedelta(days=1)


@pytest.mark.asyncio
@pytest.mark.parametrize("zone", ["Asia/Kolkata", "Asia/Kathmandu", "Australia/Adelaide"])
async def test_hourly_totals_can_be_synced_again_in_a_part_hour_time_zone(
    session, account, zone
) -> None:
    set_timezone(session, account, zone)
    local_midnight = datetime.combine(JUNE_18, time.min, ZoneInfo(zone)).astimezone(UTC)
    legacy_hour = local_midnight.replace(minute=0)
    session.add(
        MetricHourlyRollup(
            user_id=account.user_id,
            metric="total_calories",
            bucket_start=legacy_hour,
            civil_date=JUNE_18,
            sum_value=70,
            sample_count=1,
            unit="kcal",
        )
    )
    session.commit()

    def pages(call):
        start = datetime.fromisoformat(call["start_time"])
        return [
            {
                "startTime": (start + timedelta(hours=hour)).isoformat(),
                "endTime": (start + timedelta(hours=hour + 1)).isoformat(),
                "totalCalories": {"kcalSum": 70},
            }
            for hour in range(24)
        ], None

    client = FakeHealthClient(rollup_pages=pages)
    for _ in range(2):
        result = await sync_days(session, account, client, JUNE_18, JUNE_18, "total-calories")
        assert result.data_types == ["total-calories"]

    hours = rows_of(session, MetricHourlyRollup, "total_calories")
    assert min(row.bucket_start.replace(tzinfo=UTC) for row in hours) == local_midnight
    assert [row.sum_value for row in hours] == [70] * 24
    assert [row.sum_value for row in rows_of(session, MetricDailyRollup, "total_calories")] == [1680]


@pytest.mark.parametrize(
    ("zone", "day"),
    [
        ("America/Santiago", date(2026, 9, 6)),
        ("Africa/Cairo", date(2026, 4, 24)),
        ("Atlantic/Azores", date(2026, 10, 25)),
        ("Europe/London", JUNE_18),
    ],
)
def test_replacing_a_day_keeps_the_next_one_when_the_clock_changes_at_midnight(
    session, account, zone, day
) -> None:
    set_timezone(session, account, zone)
    midnights = [
        datetime.combine(day + timedelta(days=offset), time.min, ZoneInfo(zone)) for offset in (-1, 0, 1)
    ]
    steps = [
        HighVolumeRecord(
            metric="steps", value=500, unit="count", source_platform="FITBIT",
            source_device=None, civil_date=start.date(), start_time=start.astimezone(UTC),
            end_time=start.astimezone(UTC) + timedelta(minutes=1),
        )
        for start in midnights[:2]
    ]

    replaced = (steps, midnights[0], midnights[2]), (steps[:1], midnights[0], midnights[1])
    for records, start, end in replaced:
        replace_high_volume_rollups(
            session, account=account, metric="steps", records=records, range_start=start, range_end=end
        )
        session.flush()

    for model in (MetricMinuteRollup, MetricHourlyRollup, MetricDailyRollup):
        assert [row.sum_value for row in rows_of(session, model, "steps")] == [500, 500]


@pytest.mark.parametrize("minutes_after_midnight", [0.5, 5, 90])
def test_importing_an_earlier_day_keeps_the_saved_one_when_activity_crosses_midnight(
    session, account, minutes_after_midnight
) -> None:
    def walk(start: datetime, end: datetime) -> HighVolumeRecord:
        return HighVolumeRecord(
            metric="steps", value=600, unit="count", source_platform="FITBIT", source_device=None,
            civil_date=start.date(), start_time=start, end_time=end,
        )

    edge = midnight(JUNE_18)
    a_day = timedelta(days=1)
    saved = walk(edge + timedelta(minutes=5), edge + timedelta(minutes=6))
    late = walk(edge - timedelta(minutes=0.5), edge + timedelta(minutes=minutes_after_midnight))

    # The earlier day is imported twice, as a retry would.
    for records, start in (([saved], edge), ([late], edge - a_day), ([late], edge - a_day)):
        replace_high_volume_rollups(
            session, account=account, metric="steps", records=records,
            range_start=start, range_end=start + a_day,
        )
        session.commit()

    for model in (MetricHourlyRollup, MetricDailyRollup):
        totals = {row.civil_date: row.sum_value for row in rows_of(session, model, "steps")}
        assert totals == {JUNE_18 - a_day: pytest.approx(600), JUNE_18: 600}


@pytest.mark.asyncio
async def test_heart_rate_sync_uses_daily_reconcile_chunks(session, account) -> None:
    client = FakeHealthClient(daily_heart_rate_pages)
    days = (date(2026, 6, 16), JUNE_18)

    result = await sync_days(session, account, client, *days, "heart-rate")

    assert result.records_seen == 3
    assert result.data_types == ["heart-rate"]
    assert client.sent("page_size") == [10000] * 3
    assert client.sent("prefer_reconcile") == [True] * 3
    assert client.calls[0]["filter_expr"] == date_filter(
        "heart_rate.sample_time.physical_time", "2026-06-16T00:00:00Z", "2026-06-17T00:00:00Z"
    )
    assert rows_of(session, MetricSample, "heart_rate") == []
    assert [row.sample_count for row in rows_of(session, MetricMinuteRollup, "heart_rate")] == [1] * 3

    cursor = cursor_for(session, account, "heart-rate")
    cursor.last_successful_start = cursor.last_successful_end = None
    cursor.last_successful_start_at = cursor.last_successful_end_at = None
    session.commit()

    client = FakeHealthClient(daily_heart_rate_pages)
    await sync_days(session, account, client, *days, "heart-rate")

    for model in (MetricMinuteRollup, MetricDailyRollup):
        assert [row.sample_count for row in rows_of(session, model, "heart_rate")] == [1] * 3


@pytest.mark.asyncio
async def test_sync_resume_skips_prior_completed_chunks(session, account) -> None:
    cursor = add_cursor(
        session,
        account,
        "heart-rate",
        status=SyncStatus.running,
        day=date(2026, 6, 17),
        last_successful_start_at=midnight(date(2026, 6, 17)),
        last_successful_end_at=midnight(JUNE_18),
        last_page_token="page-2",
    )
    client = FakeHealthClient()

    await sync_days(session, account, client, date(2026, 6, 16), JUNE_18, "heart-rate")

    assert cursor.last_page_token is None
    path = "heart_rate.sample_time.physical_time"
    assert client.sent("page_token") == ["page-2", None]
    assert client.sent("filter_expr") == [
        date_filter(path, "2026-06-17T00:00:00Z", "2026-06-18T00:00:00Z"),
        date_filter(path, "2026-06-18T00:00:00Z", "2026-06-19T00:00:00Z"),
    ]


@pytest.mark.asyncio
async def test_incremental_timestamp_sync_uses_hour_overlap(session, account) -> None:
    data_types = ("active-energy-burned", "time-in-heart-rate-zone")
    day = date(2026, 6, 23)
    for data_type in data_types:
        add_cursor(
            session,
            account,
            data_type,
            day=day,
            last_successful_start_at=datetime(2026, 6, 23, 11, tzinfo=UTC),
            last_successful_end_at=datetime(2026, 6, 23, 12, tzinfo=UTC),
        )
    client = FakeHealthClient()

    await sync_days(
        session,
        account,
        client,
        date(2026, 6, 22),
        day,
        *data_types,
        now=datetime(2026, 6, 23, 15, tzinfo=UTC),
    )

    assert client.sent("filter_expr") == [
        date_filter(f"{field}.interval.civil_start_time", start, end)
        for field in ("active_energy_burned", "time_in_heart_rate_zone")
        for start, end in (
            ("2026-06-22T00:00:00", "2026-06-23T00:00:00"),
            ("2026-06-23T00:00:00", "2026-06-24T00:00:00"),
        )
    ]
    assert {cursor_for(session, account, item).last_successful_end for item in data_types} == {day}


class LossyGoogle:
    """Leaves out the first point of each page after the first, as Google does for listed types."""

    def __init__(self, points: dict[datetime, dict], page_size: int) -> None:
        self.points, self.page_size = points, page_size

    def __call__(self, call):
        start, end = (
            datetime.fromisoformat(part.split('"')[1]) for part in call["filter_expr"].split(" AND ")
        )
        found = [point for at, point in self.points.items() if start <= at.replace(tzinfo=None) < end]
        for index in range(0, max(1, len(found)), self.page_size):
            page = found[index : index + self.page_size]
            has_more = index + self.page_size < len(found)
            yield page[1:] if index else page, "next" if has_more else None


def step_points(days: list[date], hours: range) -> dict[datetime, dict]:
    return {
        midnight(day) + timedelta(hours=hour): {
            "dataSource": {"platform": "FITBIT"},
            "steps": {"interval": interval(day, f"{hour:02}:00:00", f"{hour:02}:01:00"), "count": "10"},
        }
        for day in days
        for hour in hours
    }


@pytest.mark.asyncio
@pytest.mark.parametrize("page_size", [1, 3, 10, 24])
async def test_steps_are_complete_when_google_leaves_points_out_between_pages(
    session, account, page_size
) -> None:
    days = [JUNE_18 - timedelta(days=offset) for offset in range(3)]
    client = FakeHealthClient(LossyGoogle(step_points(days, range(24)), page_size))

    result = await sync_days(session, account, client, min(days), JUNE_18, "steps")

    assert result.data_types == ["steps"]
    assert result.records_seen == 72
    totals = {row.civil_date: row.sum_value for row in rows_of(session, MetricDailyRollup, "steps")}
    assert totals == {day: 240 for day in days}


@pytest.mark.asyncio
async def test_a_listing_that_never_fits_on_one_page_keeps_the_saved_day(session, account) -> None:
    points = step_points([JUNE_18], range(24))
    await sync_days(
        session, account, FakeHealthClient(LossyGoogle(points, 24)), JUNE_18, JUNE_18, "steps"
    )

    client = FakeHealthClient(lambda call: [([], "next")])
    result = await sync_days(session, account, client, JUNE_18, JUNE_18, "steps")

    assert result.data_types == []
    assert cursor_for(session, account, "steps").status == SyncStatus.failed
    assert [row.sum_value for row in rows_of(session, MetricDailyRollup, "steps")] == [240]


@pytest.mark.asyncio
async def test_workouts_left_out_between_pages_are_not_removed(session, account) -> None:
    days = [JUNE_18 - timedelta(days=offset) for offset in range(6)]
    workouts = {
        midnight(day) + timedelta(hours=8): {
            "name": f"users/me/dataTypes/exercise/dataPoints/{day}",
            "exercise": {"interval": interval(day, "08:00:00", "08:30:00"), "exerciseType": "WALKING"},
        }
        for day in days
    }
    for page_size in (6, 2):
        client = FakeHealthClient(LossyGoogle(workouts, page_size))
        await sync_days(session, account, client, min(days), JUNE_18, "exercise")

    assert sorted(session.scalars(select(Workout.civil_date))) == sorted(days)


@pytest.mark.asyncio
async def test_daily_zone_sync_ignores_saved_page_token(session, account) -> None:
    add_cursor(
        session,
        account,
        "daily-heart-rate-zones",
        status=SyncStatus.running,
        last_successful_start=date(2026, 6, 5),
        last_successful_end=JUNE_18,
        last_page_token="old-page-token",
    )
    client = FakeHealthClient()

    await sync_days(session, account, client, date(2026, 6, 5), JUNE_18, "daily-heart-rate-zones")

    assert client.sent("page_token") == [None]
    assert client.sent("page_size") == [10000]
    assert client.sent("filter_expr") == [
        date_filter("daily_heart_rate_zones.date", "2026-06-05", "2026-06-19")
    ]


@pytest.mark.asyncio
async def test_sync_discards_daily_points_outside_requested_range(session, account) -> None:
    zones = [
        {
            "dailyHeartRateZones": {
                **civil(day),
                "heartRateZones": [{"heartRateZoneType": "LIGHT"}],
            }
        }
        for day in (JUNE_18, date(9997, 8, 20))
    ]
    client = FakeHealthClient(lambda call: [(zones, None)])

    result = await sync_days(session, account, client, JUNE_18, JUNE_18, "daily-heart-rate-zones")

    assert result.records_seen == 2
    assert result.records_stored == 1
    assert session.scalars(select(RawHealthRecord.civil_date)).all() == [JUNE_18]


@pytest.mark.asyncio
async def test_every_data_type_syncs_through_the_real_google_client(
    session, account, google_api
) -> None:
    result = await sync_days(
        session, account, GoogleHealthClient(), JUNE_18, JUNE_18, *MVP_SYNC_DATA_TYPES
    )

    assert result.data_types == list(MVP_SYNC_DATA_TYPES)
    requested = [request.url.path.split("/")[5] for request in google_api.requests[1:]]
    assert requested == list(MVP_SYNC_DATA_TYPES)


@pytest.mark.asyncio
async def test_session_sync_uses_google_session_page_cap(session, account) -> None:
    client = FakeHealthClient()

    await sync_days(session, account, client, date(2026, 6, 5), JUNE_18, "sleep", "exercise")

    assert client.sent("page_size") == [25, 25]


@pytest.mark.asyncio
async def test_exercise_sync_lists_cursor_window_edits_and_prunes_deleted_records(
    session, account
) -> None:
    add_cursor(session, account, "exercise", day=JUNE_24)
    kept_name = "users/me/dataTypes/exercise/dataPoints/keep"
    deleted_name = "users/me/dataTypes/exercise/dataPoints/delete"
    for hour, name in ((9, kept_name), (10, deleted_name)):
        exercise = {"exerciseType": "CARDIO_WORKOUT"}
        raw = RawHealthRecord(
            user_id=account.user_id,
            connection_id=account.id,
            data_type="exercise",
            source_record_id=name,
            civil_date=JUNE_24,
            raw_json={"exercise": exercise},
            content_hash=name,
        )
        session.add(raw)
        session.flush()
        session.add(
            Workout(
                user_id=account.user_id,
                raw_record_id=raw.id,
                workout_type="CARDIO_WORKOUT",
                start_time=datetime(2026, 6, 24, hour, tzinfo=UTC),
                end_time=datetime(2026, 6, 24, hour, 30, tzinfo=UTC),
                civil_date=JUNE_24,
                duration_seconds=1800,
                raw_summary=exercise,
            )
        )
    session.commit()
    walk = {
        "dataPointName": kept_name,
        "exercise": {
            "interval": interval(JUNE_24, "09:00:00", "09:30:00"),
            "displayName": "Walk",
            "exerciseType": "WALKING",
        },
    }
    client = FakeHealthClient(lambda call: [([walk], None)])

    result = await sync_days(
        session,
        account,
        client,
        JUNE_24,
        date(2026, 6, 25),
        "exercise",
        now=datetime(2026, 6, 25, 12, tzinfo=UTC),
    )

    assert client.sent("data_type") == ["exercise"]
    assert client.sent("prefer_reconcile") == [False]
    assert client.sent("page_size") == [25]
    assert "2026-06-24" in client.calls[0]["filter_expr"]
    assert result.start == JUNE_24
    assert session.scalars(select(Workout.workout_type)).all() == ["WALKING"]
    assert session.scalars(select(RawHealthRecord.source_record_id)).all() == [kept_name]


@pytest.mark.asyncio
async def test_heart_rate_failure_does_not_block_other_data_types(session, account) -> None:
    steps = {
        "name": "users/me/dataTypes/steps/dataPoints/1",
        "dataSource": {"platform": "FITBIT"},
        "steps": {"interval": interval(JUNE_18, "08:00:00", "08:05:00"), "count": "100"},
    }

    def pages(call):
        if call["data_type"] == "heart-rate":
            raise GoogleHealthAPIError("Google Health API request timed out after 30s")
        yield [steps], None

    client = FakeHealthClient(pages)
    result = await sync_days(session, account, client, JUNE_18, JUNE_18, "heart-rate", "steps")

    assert result.data_types == ["steps"]
    assert rows_of(session, MetricInterval, "steps") == []
    assert rows_of(session, MetricMinuteRollup, "steps") == []
    assert [row.sum_value for row in rows_of(session, MetricHourlyRollup, "steps")] == [100]
    assert [row.sum_value for row in rows_of(session, MetricDailyRollup, "steps")] == [100]
    heart_rate_cursor = cursor_for(session, account, "heart-rate")
    assert heart_rate_cursor.status == SyncStatus.failed
    assert "timed out" in heart_rate_cursor.last_error
    assert cursor_for(session, account, "steps").status == SyncStatus.succeeded
    assert session.get(HealthConnection, account.id).status == ConnectionStatus.connected
    assert account.sync_started_at is None


@pytest.mark.asyncio
async def test_activity_metrics_sync_total_calories_to_hourly_and_daily_rollups(
    session, account
) -> None:
    distance = {
        "name": "users/me/dataTypes/distance/dataPoints/1",
        "dataSource": {"platform": "FITBIT"},
        "distance": {"interval": interval(JUNE_18, "08:00:00", "10:00:00"), "meters": "1000"},
    }
    calories = [
        {
            "startTime": f"2026-06-18T{hour:02d}:00:00Z",
            "endTime": f"2026-06-18T{hour + 1:02d}:00:00Z",
            "totalCalories": {"kcalSum": 120},
        }
        for hour in (8, 9)
    ]
    client = FakeHealthClient(
        pages=lambda call: [([distance], None)],
        rollup_pages=lambda call: (calories, None),
    )

    result = await sync_days(
        session, account, client, JUNE_18, JUNE_18, "total-calories", "distance"
    )

    assert result.data_types == ["total-calories", "distance"]
    assert client.sent("data_type") == ["total-calories", "distance"]
    assert client.calls[0]["window_size"] == "3600s"
    assert client.calls[0]["page_size"] == 336
    assert session.scalars(select(MetricInterval)).all() == []
    hourly = session.scalars(
        select(MetricHourlyRollup).order_by(MetricHourlyRollup.metric, MetricHourlyRollup.bucket_start)
    )
    assert [(row.metric, row.bucket_start.hour, row.sum_value) for row in hourly] == [
        ("distance", 8, 500.0),
        ("distance", 9, 500.0),
        ("total_calories", 8, 120.0),
        ("total_calories", 9, 120.0),
    ]
    daily = session.scalars(select(MetricDailyRollup).order_by(MetricDailyRollup.metric))
    assert [(row.metric, row.sum_value) for row in daily] == [
        ("distance", 1000.0),
        ("total_calories", 240.0),
    ]


@pytest.mark.parametrize(
    ("already_synced", "expected_start"), [(False, date(2026, 6, 8)), (True, date(2026, 6, 19))]
)
def test_initial_backfill_covers_fourteen_days_or_the_cursor_window(
    session, account, monkeypatch, recorded_sync, already_synced, expected_start
) -> None:
    if already_synced:
        add_all_cursors(session, account, date(2026, 6, 20))
    set_today(monkeypatch, TODAY)

    session.commit()
    sync_tasks.initial_backfill(account.id)

    assert (recorded_sync.calls[0]["start"], recorded_sync.calls[0]["end"]) == (expected_start, TODAY)


@pytest.mark.asyncio
async def test_historical_backfill_tracks_each_source_and_retries_only_failures(
    session, account, monkeypatch
) -> None:
    calls: list[tuple[str, date, date]] = []

    async def fail_first_sleep_sync(
        session, *, account, start, end, data_types, historical_cursor, client=None
    ):
        calls.append((data_types[0], start, end))
        if len(calls) == 2:
            raise RuntimeError("Historical source import failed")
        historical_cursor.status = SyncStatus.succeeded
        return SyncResult(account.id, start, end, 0, 0, list(data_types))

    monkeypatch.setattr(sync_service, "MVP_SYNC_DATA_TYPES", ("steps", "sleep"))
    monkeypatch.setattr(sync_service, "sync_google_health_range", fail_first_sleep_sync)

    set_today(monkeypatch, TODAY)
    first = await run_historical_backfill(session, account=account)
    assert [(row.data_type, row.status) for row in first] == [
        ("steps", SyncStatus.succeeded),
        ("sleep", SyncStatus.failed),
    ]
    set_today(monkeypatch, TODAY + timedelta(days=1))
    second = await run_historical_backfill(session, account=account)

    assert all(end - start == timedelta(days=89) for _, start, end in calls)
    assert [data_type for data_type, _, _ in calls] == ["steps", "sleep", "sleep"]
    assert [(row.data_type, row.status) for row in second] == [
        ("steps", SyncStatus.succeeded),
        ("sleep", SyncStatus.succeeded),
    ]


def test_sync_all_connected_accounts_uses_cursor_window(
    session, account, monkeypatch, recorded_sync
) -> None:
    add_all_cursors(session, account, date(2026, 6, 20))
    set_today(monkeypatch, TODAY)

    result = sync_tasks.sync_all_connected_accounts()

    assert result["synced"] == [account.id]
    assert result["failed"] == {}
    assert (recorded_sync.calls[0]["start"], recorded_sync.calls[0]["end"]) == (date(2026, 6, 19), TODAY)
    assert result["ranges"][account.id] == {
        "start": "2026-06-19",
        "end": "2026-06-21",
    }


@pytest.mark.parametrize("reason", ["fresh", "already_running"])
def test_sync_all_connected_accounts_skips_fresh_and_running_accounts(
    session, account, recorded_sync, reason
) -> None:
    if reason == "fresh":
        account.last_sync_at = datetime.now(UTC)
        session.commit()
    else:
        account.sync_started_at = datetime.now(UTC)
        session.commit()

    result = sync_tasks.sync_all_connected_accounts()

    assert recorded_sync.calls == []
    assert result["synced"] == []
    assert result["skipped"] == {account.id: reason}
    assert result["failed"] == {}


@pytest.mark.parametrize("status", ["skipped_fresh", "already_running"])
def test_current_sync_skips_fresh_and_running_accounts(
    session, account, api, recorded_sync, status
) -> None:
    account.last_sync_at = datetime.now(UTC)
    session.commit()
    if status == "already_running":
        account.sync_started_at = datetime.now(UTC)
        session.commit()

    response = api.post("/sync/current")

    assert response.status_code == 200
    payload = response.json()
    assert recorded_sync.calls == []
    assert payload["status"] == status
    assert payload["account_id"] == account.id
    assert payload["is_fresh"] is (status == "skipped_fresh")
    assert payload["is_running"] is (status == "already_running")


def test_current_sync_never_synced_account_runs_cursor_window(
    session, account, api, recorded_sync
) -> None:
    today = datetime.now(UTC).date()
    add_all_cursors(session, account, today - timedelta(days=1))

    response = api.post("/sync/current")

    assert response.status_code == 200
    payload = response.json()
    assert payload["status"] == "synced"
    assert payload["account_id"] == account.id
    assert recorded_sync.calls == [
        {"start": today - timedelta(days=2), "end": today, "data_types": MVP_SYNC_DATA_TYPES}
    ]


def test_current_sync_retries_only_failed_sources_even_when_fresh(
    session, account, api, recorded_sync
) -> None:
    account.last_sync_at = datetime.now(UTC)
    add_cursor(session, account, "steps", last_successful_end=datetime.now(UTC).date())
    add_cursor(session, account, "sleep", status=SyncStatus.failed, last_error="provider unavailable")

    response = api.post("/sync/current")

    assert response.status_code == 200
    assert response.json()["status"] == "synced"
    assert recorded_sync.calls[0]["data_types"] == ("sleep",)


def test_current_sync_status_is_scoped_to_current_user(session, account, api) -> None:
    other = connected_account(session, health_id="other-health-id")
    other.sync_started_at = datetime.now(UTC)
    session.commit()

    response = api.get("/sync/current/status")

    assert response.status_code == 200
    payload = response.json()
    assert payload["account_id"] == account.id
    assert payload["is_running"] is False
    assert payload["cursors"] == []


def test_current_sync_status_exposes_stable_historical_backfill_progress(
    session, account, api
) -> None:
    window = {"range_start": date(2026, 3, 24), "range_end": TODAY}
    add_backfill(session, account, "steps", status=SyncStatus.succeeded, **window)
    add_backfill(session, account, "sleep", status=SyncStatus.pending, **window)

    response = api.get("/sync/current/status")

    assert response.status_code == 200
    payload = response.json()
    assert payload["is_running"] is False
    assert payload["historical_backfill"] == {
        "range_start": "2026-03-24",
        "range_end": "2026-06-21",
        "completed_sources": 1,
        "total_sources": 2,
        "status": "running",
        "checkpoint_at": None,
        "sources": [
            {
                "data_type": data_type,
                "status": status,
                "last_error": None,
                "coverage_start": None,
                "coverage_end": None,
                "page_in_progress": False,
            }
            for data_type, status in (("sleep", "pending"), ("steps", "succeeded"))
        ],
    }


@pytest.mark.parametrize(
    ("method", "path"), [("GET", "/sync/status"), ("POST", "/sync/manual?account_id=any")]
)
def test_sync_routes_need_a_login(account, method, path) -> None:
    assert TestClient(app).request(method, path).status_code == 401


def test_sync_routes_only_reach_the_users_own_connection(
    session, account, api, recorded_sync
) -> None:
    other = connected_account(session, "other-health-id")
    add_cursor(session, account, "sleep", day=TODAY)
    add_cursor(session, other, "steps", day=TODAY)

    assert [row["connection_id"] for row in api.get("/sync/status").json()] == [account.id]
    assert api.get(f"/sync/status?account_id={other.id}").json() == []
    assert api.post(f"/sync/manual?account_id={other.id}").status_code == 404
    assert recorded_sync.calls == []


def test_manual_sync_without_dates_uses_cursor_window(session, account, api, recorded_sync) -> None:
    today = datetime.now(UTC).date()
    for data_type, days_ago in (("steps", 3), ("sleep", 1), ("weight", 20)):
        add_cursor(session, account, data_type, day=today - timedelta(days=days_ago))

    response = api.post(f"/sync/manual?account_id={account.id}&data_type=steps&data_type=sleep")

    start = today - timedelta(days=4)
    assert response.status_code == 200
    assert recorded_sync.calls == [
        {"start": start, "end": today, "data_types": ("steps", "sleep")}
    ]
    assert response.json()["start"] == start.isoformat()
    assert response.json()["end"] == today.isoformat()


def test_manual_sync_with_explicit_dates_keeps_requested_range(account, api, recorded_sync) -> None:
    response = api.post(f"/sync/manual?account_id={account.id}&start=2026-06-01&end=2026-06-03")

    assert response.status_code == 200
    assert (recorded_sync.calls[0]["start"], recorded_sync.calls[0]["end"]) == (
        date(2026, 6, 1),
        date(2026, 6, 3),
    )


@pytest.mark.parametrize("recent_account_timestamp", [False, True])
def test_stale_core_sources_refresh_despite_optional_failure(
    session, account, api, recorded_sync, recent_account_timestamp
) -> None:
    age = timedelta(minutes=0 if recent_account_timestamp else 30)
    account.last_sync_at = datetime.now(UTC) - age
    add_cursor(session, account, "steps", day=date.today() - timedelta(days=17))
    add_cursor(
        session, account, "nutrition-log", status=SyncStatus.failed, last_error="missing scope"
    )

    status = api.get("/sync/current/status").json()

    assert status["is_fresh"] is False
    assert status["has_failure"] is False
    assert api.post("/sync/current").status_code == 200
    assert recorded_sync.calls[0]["data_types"] == MVP_SYNC_DATA_TYPES


@pytest.mark.asyncio
async def test_current_sync_stays_running_through_score_rebuild(session, account, monkeypatch):
    observed = []

    def rebuild(session, **kwargs):
        observed.append(sync_service.account_has_running_sync(account))

    monkeypatch.setattr(sync_service, "rebuild_daily_summaries", rebuild)
    monkeypatch.setattr(sync_service, "rebuild_derived_scores", rebuild)
    await sync_days(session, account, FakeHealthClient(), date.today(), date.today(), "sleep")
    assert observed == [True, True]
    assert account.sync_started_at is None


@pytest.mark.asyncio
async def test_historical_backfill_keeps_current_cursors_and_freshness(
    session, account, only_sleep, skip_rebuilds
):
    stamp = account.last_sync_at = datetime.now(UTC)
    cursor = add_cursor(session, account, "sleep", day=date.today())
    rows = await run_historical_backfill(session, account=account, client=FakeHealthClient())
    assert rows[0].status == SyncStatus.succeeded
    assert rows[0].range_end - rows[0].range_start == timedelta(days=89)
    assert cursor.last_successful_start == date.today()
    assert cursor.last_successful_end == date.today()
    assert account.last_sync_at == stamp


@pytest.mark.asyncio
async def test_score_rebuild_failure_remains_visible_and_retryable(
    session, account, api, monkeypatch, skip_rebuilds
):
    def fail(*args, **kwargs):
        raise RuntimeError("rebuild failed")

    monkeypatch.setattr(sync_service, "rebuild_derived_scores", fail)
    with pytest.raises(RuntimeError):
        await sync_days(session, account, FakeHealthClient(), date.today(), date.today(), "sleep")
    payload = api.get("/sync/current/status").json()
    assert payload["is_running"] is False
    assert payload["has_failure"] is True
    assert account.last_sync_at is None


def test_historical_queue_is_visible_and_deduplicated(session, account, monkeypatch):
    monkeypatch.undo()
    session.commit()
    queued = []
    monkeypatch.setattr(sync_tasks.historical_backfill, "delay", queued.append)
    assert sync_tasks.enqueue_historical_backfill(account.id)
    assert sync_tasks.enqueue_historical_backfill(account.id)
    assert queued == [account.id]
    rows = session.scalars(select(HistoricalBackfill)).all()
    assert len(rows) == len(MVP_SYNC_DATA_TYPES)
    assert all(row.status == SyncStatus.pending for row in rows)
    rows[0].status = SyncStatus.succeeded
    for row in rows[1:]:
        row.status = SyncStatus.failed
    session.commit()

    def unavailable(*args):
        raise RuntimeError("broker unavailable")

    monkeypatch.setattr(sync_tasks.historical_backfill, "delay", unavailable)
    assert not sync_tasks.enqueue_historical_backfill(account.id)
    session.expire_all()
    assert rows[0].status == SyncStatus.succeeded
    assert all(row.status == SyncStatus.failed for row in rows[1:])


def test_interrupted_historical_job_can_be_retried(session, account, api, monkeypatch):
    two_hours_ago = datetime.now(UTC) - timedelta(hours=2)
    add_backfill(session, account, "sleep", status=SyncStatus.running, updated_at=two_hours_ago)
    queued = []
    monkeypatch.setattr(
        sync_routes, "enqueue_historical_backfill", lambda *args: queued.append(args) or True
    )
    payload = api.get("/sync/current/status").json()
    assert payload["is_running"] is False
    assert payload["historical_backfill"]["status"] == "failed"
    assert api.post(RETRY_URL).json()["status"] == "queued"
    assert queued == [(account.id,)]


@pytest.mark.asyncio
async def test_historical_checkpoint_is_atomic_and_retries_without_reimport(
    session, account, monkeypatch, only_sleep, skip_rebuilds
):
    pages = []
    checkpoints = []

    def empty_pages(call):
        for token in ("second", "third", None):
            pages.append(token)
            yield [], token

    def checkpoint(session, **kwargs):
        row = session.scalar(select(HistoricalBackfill))
        assert row.status == SyncStatus.running
        assert row.completed_at is None
        assert kwargs["include_dependents"] is True
        checkpoints.append(row.data_type)
        if len(checkpoints) == 1:
            session.add(DailySummary(user_id=account.user_id, summary_date=row.range_start, steps=999))
            session.flush()
            raise RuntimeError("private health payload must not be logged")

    monkeypatch.setattr(sync_service, "rebuild_derived_scores", checkpoint)
    client = FakeHealthClient(empty_pages)
    rows = await run_historical_backfill(session, account=account, client=client)
    assert rows[0].status == SyncStatus.failed
    assert rows[0].completed_at is None
    assert rows[0].last_error == "RuntimeError"
    assert session.scalars(select(DailySummary)).all() == []
    rows = await run_historical_backfill(session, account=account, client=client)
    assert rows[0].status == SyncStatus.succeeded
    assert rows[0].completed_at is not None
    assert len(pages) == 3
    assert checkpoints == ["sleep", "sleep"]
    await run_historical_backfill(session, account=account, client=client)
    assert len(checkpoints) == 2


def test_targeted_historical_retry_validates_source_and_ignores_running_siblings(
    session, account, api, monkeypatch
):
    for row in sync_service.prepare_historical_backfill(session, account=account):
        row.status = SyncStatus.failed if row.data_type == "sleep" else SyncStatus.running
    session.commit()
    queued = []
    monkeypatch.setattr(
        sync_routes, "enqueue_historical_backfill", lambda *args: queued.append(args) or True
    )
    assert api.post(f"{RETRY_URL}?data_type=unknown").status_code == 422
    assert api.post(f"{RETRY_URL}?data_type=sleep").json()["status"] == "queued"
    assert queued == [(account.id, "sleep")]
    assert api.post(f"{RETRY_URL}?data_type=steps").json()["status"] == "running"
    assert len(queued) == 1


@pytest.mark.asyncio
async def test_targeted_worker_leaves_other_failed_sources_untouched(
    session, account, monkeypatch, skip_rebuilds
):
    monkeypatch.setattr(sync_service, "MVP_SYNC_DATA_TYPES", ("sleep", "weight"))
    rows = sync_service.prepare_historical_backfill(session, account=account)
    for row in rows:
        row.status = SyncStatus.failed
    session.commit()
    await run_historical_backfill(
        session, account=account, client=FakeHealthClient(), data_type="sleep"
    )
    assert {row.data_type: row.status for row in rows} == {
        "sleep": SyncStatus.succeeded,
        "weight": SyncStatus.failed,
    }


def test_full_range_sync_receipt_completes_history_without_a_worker(session, account, only_sleep):
    account.last_sync_at = datetime.now(UTC)
    end = datetime.now(UTC).date()
    start = end - timedelta(days=89)
    add_cursor(session, account, "sleep", last_successful_start=start, last_successful_end=end)
    rows = sync_service.prepare_historical_backfill(session, account=account)
    assert rows[0].status == SyncStatus.succeeded
    assert rows[0].completed_at == account.last_sync_at
    assert rows[0].last_successful_start == start
    account.last_sync_at = None
    rows = sync_service.prepare_historical_backfill(session, account=account)
    assert rows[0].status == SyncStatus.succeeded


def test_recent_sync_does_not_prove_full_historical_coverage(session, account, only_sleep):
    account.last_sync_at = datetime.now(UTC)
    start, end = date.today() - timedelta(days=13), date.today()
    add_cursor(session, account, "sleep", last_successful_start=start, last_successful_end=end)
    rows = sync_service.prepare_historical_backfill(session, account=account)
    assert rows[0].status == SyncStatus.pending


def test_existing_records_are_available_not_falsely_reported_as_zero_history(session, account, api):
    two_days_ago = datetime.now(UTC) - timedelta(days=2)
    add_backfill(session, account, "sleep", status=SyncStatus.pending, updated_at=two_days_ago)
    first_day = date.today() - timedelta(days=100)
    for day in (first_day, date.today()):
        session.add(
            MetricSample(
                user_id=account.user_id,
                metric="resting_heart_rate",
                civil_date=day,
                observed_at=midnight(day),
                value=60,
                unit="bpm",
            )
        )
    session.commit()
    history = api.get("/sync/current/status").json()["historical_backfill"]
    assert history["coverage_state"] == "untracked"
    assert history["stored_from"] == first_day.isoformat()
    assert history["stored_through"] == date.today().isoformat()
    assert history["status"] != "complete"


def token_reply(status: int, error: str) -> httpx.Response:
    return httpx.Response(status, json={"error": error, "error_description": "Refused"})


@pytest.mark.parametrize(
    ("reply", "status_code", "access_ended"),
    [
        pytest.param(token_reply(400, "invalid_grant"), 409, True, id="refused"),
        pytest.param(token_reply(400, "invalid_client"), 502, False, id="our_mistake"),
        pytest.param(token_reply(429, "rate_limit_exceeded"), 502, False, id="rate_limit"),
        pytest.param(httpx.Response(503, text="Unavailable"), 502, False, id="server_error"),
        pytest.param(httpx.ReadTimeout("slow"), 502, False, id="timeout"),
    ],
)
def test_only_a_refused_token_asks_for_access_again(
    session, account, api, google_api, reply, status_code, access_ended
) -> None:
    def respond(request):
        google_api.requests.append(request)
        if isinstance(reply, Exception):
            raise reply
        return reply

    google_api.respond = respond

    response = api.post("/sync/current")

    assert response.status_code == status_code
    assert (response.json()["detail"] == {"code": GOOGLE_ACCESS_ENDED}) is access_ended
    session.refresh(account)
    assert (account.status == ConnectionStatus.errored) is access_ended
    assert (account.last_error == GOOGLE_ACCESS_ENDED) is access_ended
    assert account.sync_started_at is None
    assert api.get("/auth/me").json()["health_connection"]["status"] == account.status.value
    assert api.get("/sync/current/status").json()["google_access_ended"] is access_ended


def test_nothing_calls_google_while_access_is_refused(session, account, api, google_api) -> None:
    account.status = ConnectionStatus.errored
    session.commit()

    assert api.post("/sync/current").json()["detail"] == {"code": GOOGLE_ACCESS_ENDED}
    assert api.post(f"/sync/manual?account_id={account.id}").status_code == 409
    assert api.post(RETRY_URL).status_code == 409
    assert sync_tasks.sync_all_connected_accounts()["failed"] == {}
    assert sync_tasks.historical_backfill(account.id)["succeeded"] == 0

    assert google_api.requests == []


@pytest.mark.asyncio
async def test_a_late_refusal_keeps_access_that_was_allowed_meanwhile(session, account) -> None:
    class SlowRefusal:
        async def refresh_access_token(self, refresh_token: str) -> dict[str, str]:
            account.encrypted_refresh_token = encrypt_secret("new-token")
            session.commit()
            raise GoogleHealthAPIError("Refused", 400, "invalid_grant")

    with pytest.raises(GoogleAccessEndedError):
        await sync_days(session, account, SlowRefusal(), TODAY, TODAY, "steps")

    session.refresh(account)
    assert account.status == ConnectionStatus.connected
