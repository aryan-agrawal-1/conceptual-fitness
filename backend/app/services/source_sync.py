from __future__ import annotations

from dataclasses import asdict, dataclass, field
from datetime import UTC, date, datetime, time, timedelta, tzinfo
from time import perf_counter
from zoneinfo import ZoneInfo

from sqlalchemy import delete, select
from sqlalchemy.orm import Session

from app.google_health.client import GoogleHealthClient
from app.google_health.data_types import DataTypeSpec
from app.models import (
    HealthConnection,
    HistoricalBackfill,
    RawHealthRecord,
    SyncCursor,
    SyncStatus,
    UserProfile,
)
from app.services.health_dates import timezone_for_profile
from app.services.metric_rollups import (
    HIGH_VOLUME_DATA_TYPES,
    MINUTE_ROLLUP_METRICS,
    HighVolumeRecord,
    replace_high_volume_rollups,
)
from app.services.normalization import (
    _record_civil_date,
    high_volume_records_for_points,
    record_identity,
    upsert_raw_and_normalized,
)
from app.services.workout_records import remove_provider_workouts

Point = dict[str, object]
Bound = date | datetime

ROLLUP_CHUNK_DAYS = 14


@dataclass
class SyncProfileEntry:
    data_type: str
    endpoint: str
    seconds: float = 0.0
    store_seconds: float = 0.0
    records_seen: int = 0
    records_stored: int = 0
    chunks: int = 0
    pages: int = 0
    status: str = "running"
    error: str | None = None

    def record_store(self, started: float, *, seen: int, stored: int) -> None:
        self.store_seconds += perf_counter() - started
        self.records_seen += seen
        self.records_stored += stored

    def as_dict(self) -> dict[str, object]:
        return asdict(self) | {
            "seconds": round(self.seconds, 3),
            "fetch_seconds": round(max(0.0, self.seconds - self.store_seconds), 3),
            "store_seconds": round(self.store_seconds, 3),
        }


@dataclass(frozen=True)
class TypeSyncBounds:
    start: date
    end: date
    start_at: datetime | None = None
    end_at: datetime | None = None

    @property
    def uses_timestamp(self) -> bool:
        return self.start_at is not None and self.end_at is not None


@dataclass
class SourceSync:
    session: Session
    account: HealthConnection
    client: GoogleHealthClient
    access_token: str
    spec: DataTypeSpec
    cursor: SyncCursor | HistoricalBackfill
    bounds: TypeSyncBounds
    resume_running: bool = False
    records_seen: int = 0
    records_stored: int = 0
    profile: SyncProfileEntry = field(init=False)

    def __post_init__(self) -> None:
        if self.spec.prefer_rollup:
            endpoint = "rollup"
        else:
            endpoint = "reconcile" if self.spec.prefer_reconcile else "list"
        self.profile = SyncProfileEntry(self.spec.data_type, endpoint)

    async def run(self) -> None:
        if self.spec.prefer_rollup:
            await self._sync_rollup_chunks()
        else:
            await self._sync_listed_chunks()

    def align_bounds_to_cursor(self, now: datetime) -> None:
        stores_only_rollups = (
            self.spec.data_type in HIGH_VOLUME_DATA_TYPES
            and self.spec.metric not in MINUTE_ROLLUP_METRICS
        )
        if stores_only_rollups or not self.spec.use_timestamp_cursor:
            return

        cursor = self.cursor
        end_at = min(self._range_start(now), self._range_end(self.bounds.end))
        if (
            cursor.status == SyncStatus.running
            and cursor.last_page_token
            and cursor.last_successful_start_at is not None
            and cursor.last_successful_end_at is not None
        ):
            start_at = self._range_start(cursor.last_successful_start_at)
            end_at = max(self._range_end(cursor.last_successful_end_at), end_at)
        else:
            start_at = self._incremental_start(end_at)
        self.bounds = TypeSyncBounds(
            start=start_at.date(),
            end=end_at.date(),
            start_at=start_at,
            end_at=end_at,
        )

    def _incremental_start(self, end_at: datetime) -> datetime:
        cursor = self.cursor
        overlap = timedelta(minutes=self.spec.timestamp_overlap_minutes)
        synced_through = cursor.last_successful_end_at or cursor.last_successful_end
        precedes_synced_range = (
            cursor.last_successful_start is not None
            and self.bounds.start < cursor.last_successful_start
        )
        if synced_through is None or precedes_synced_range:
            start_at = self._range_start(self.bounds.start)
        else:
            start_at = min(self._range_end(synced_through), end_at) - overlap
        return start_at if start_at < end_at else end_at - overlap

    def advance_cursor(self, start_at: Bound | None, end: Bound) -> None:
        self.cursor.last_successful_start = self.bounds.start
        self.cursor.last_successful_end = _bound_date(end)
        if self.bounds.uses_timestamp:
            self.cursor.last_successful_start_at = start_at
            self.cursor.last_successful_end_at = end

    def complete_cursor(self) -> None:
        self.advance_cursor(self.bounds.start_at, self.bounds.end_at or self.bounds.end)
        self.cursor.last_page_token = None

    def _save_cursor(self, page_token: str | None) -> None:
        self.cursor.last_page_token = page_token
        self.session.add(self.cursor)
        self.session.commit()

    async def _sync_rollup_chunks(self) -> None:
        cursor = self.cursor
        for chunk_start, chunk_end in _timestamp_chunks(
            self._range_start(self.bounds.start),
            self._range_end(self.bounds.end),
            chunk_days=ROLLUP_CHUNK_DAYS,
        ):
            if (
                self.resume_running
                and cursor.last_successful_end_at is not None
                and chunk_end <= ensure_aware(cursor.last_successful_end_at, UTC)
            ):
                continue
            self.profile.chunks += 1
            points = await self._rollup_points(chunk_start, chunk_end)
            store_started = perf_counter()
            records = self._high_volume_records(points)
            stored = self._replace_rollups(records, chunk_start, chunk_end)
            self._record_store(store_started, seen=len(points), stored=stored)
            cursor.last_successful_start = self.bounds.start
            cursor.last_successful_end = (chunk_end - timedelta(microseconds=1)).date()
            cursor.last_successful_end_at = chunk_end
            self._save_cursor(page_token=None)

    async def _rollup_points(self, start: datetime, end: datetime) -> list[Point]:
        points: list[Point] = []
        page_token: str | None = None
        while True:
            items, page_token = await anext(
                self.client.iter_rollup_data_point_pages_with_tokens(
                    self.spec.data_type,
                    self.access_token,
                    start_time=_google_datetime(start),
                    end_time=_google_datetime(end),
                    window_size=f"{self.spec.rollup_window_seconds}s",
                    page_size=self.spec.page_size,
                    page_token=page_token,
                )
            )
            self.profile.pages += 1
            self.records_seen += len(items)
            zone = account_timezone(self.session, self.account)
            points.extend(_measurement_points(self.spec.payload_key, items, zone))
            if not page_token:
                return points

    async def _sync_listed_chunks(self) -> None:
        spec, bounds, cursor = self.spec, self.bounds, self.cursor
        is_high_volume = spec.data_type in HIGH_VOLUME_DATA_TYPES
        stores_whole_chunk = is_high_volume or spec.data_type == "exercise"
        chunks = (
            _timestamp_chunks(bounds.start_at, bounds.end_at, chunk_days=spec.chunk_days)
            if bounds.uses_timestamp
            else [(bounds.start, bounds.end)]
        )
        for chunk_start, chunk_end in chunks:
            self.profile.chunks += 1
            if self._chunk_is_complete(chunk_end):
                continue
            first_day, last_day = _bound_date(chunk_start), _bound_date(chunk_end)
            chunk_points: list[Point] = []
            async for points, next_page_token in self.client.iter_data_point_pages_with_tokens(
                spec.data_type,
                self.access_token,
                filter_expr=_filter_for_range(spec.filter_time_path, chunk_start, chunk_end),
                prefer_reconcile=spec.prefer_reconcile,
                page_size=spec.page_size,
                page_token=self._saved_page_token(chunk_start, chunk_end),
            ):
                self.profile.pages += 1
                self.records_seen += len(points)
                if stores_whole_chunk:
                    chunk_points.extend(points)
                    cursor.last_page_token = next_page_token
                    continue
                store_started = perf_counter()
                stored = self._store_points(self._points_in_range(points, first_day, last_day))
                self._record_store(store_started, seen=len(points), stored=stored)
                self.advance_cursor(chunk_start, chunk_end)
                self._save_cursor(next_page_token)
            if stores_whole_chunk:
                store_started = perf_counter()
                chunk_points = self._points_in_range(chunk_points, first_day, last_day)
                if is_high_volume:
                    records = self._high_volume_records(chunk_points)
                    stored = self._replace_rollups(
                        records, self._range_start(chunk_start), self._range_end(chunk_end)
                    )
                else:
                    stored = self._store_points(chunk_points)
                    self._prune_missing_exercises(chunk_points, first_day, last_day)
                self._record_store(store_started, seen=len(chunk_points), stored=stored)
            self.advance_cursor(bounds.start_at, chunk_end)
            self._save_cursor(page_token=None)

    def _synced_range(self) -> tuple[Bound | None, Bound | None]:
        if self.bounds.uses_timestamp:
            return self.cursor.last_successful_start_at, self.cursor.last_successful_end_at
        return self.cursor.last_successful_start, self.cursor.last_successful_end

    def _chunk_is_complete(self, chunk_end: Bound) -> bool:
        synced_start, synced_end = self._synced_range()
        if not self.resume_running or synced_start is None or synced_end is None:
            return False
        if self.cursor.last_page_token:
            return chunk_end < synced_start
        return (
            self.cursor.last_page_token is None
            and synced_start == (self.bounds.start_at or self.bounds.start)
            and chunk_end <= synced_end
        )

    def _saved_page_token(self, chunk_start: Bound, chunk_end: Bound) -> str | None:
        can_resume = self.resume_running and self.spec.resume_page_tokens
        if not can_resume or self._synced_range() != (chunk_start, chunk_end):
            return None
        return self.cursor.last_page_token or None

    def _record_store(self, started: float, *, seen: int, stored: int) -> None:
        self.records_stored += stored
        self.profile.record_store(started, seen=seen, stored=stored)

    def _high_volume_records(self, points: list[Point]) -> list[HighVolumeRecord]:
        return high_volume_records_for_points(data_type=self.spec.data_type, points=points)

    def _replace_rollups(
        self, records: list[HighVolumeRecord], range_start: datetime, range_end: datetime
    ) -> int:
        return replace_high_volume_rollups(
            self.session,
            account=self.account,
            metric=self.spec.metric,
            records=records,
            range_start=range_start,
            range_end=range_end,
        )

    def _store_points(self, points: list[Point]) -> int:
        for point in points:
            upsert_raw_and_normalized(
                self.session,
                account=self.account,
                data_type=self.spec.data_type,
                data_point=point,
            )
        return len(points)

    def _prune_missing_exercises(self, points: list[Point], start: date, end: date) -> None:
        kept_ids: set[str] = set()
        for point in points:
            source_id, legacy_id, _ = record_identity(self.spec.data_type, point)
            kept_ids.update((str(source_id), legacy_id))
        records = self.session.execute(
            select(RawHealthRecord.id, RawHealthRecord.source_record_id).where(
                RawHealthRecord.connection_id == self.account.id,
                RawHealthRecord.data_type == self.spec.data_type,
                RawHealthRecord.civil_date >= start,
                RawHealthRecord.civil_date <= end,
            )
        )
        stale_ids = [record_id for record_id, source_id in records if source_id not in kept_ids]
        if stale_ids:
            remove_provider_workouts(self.session, raw_record_ids=stale_ids)
            self.session.execute(delete(RawHealthRecord).where(RawHealthRecord.id.in_(stale_ids)))

    def _points_in_range(self, points: list[Point], start: date, end: date) -> list[Point]:
        filtered: list[Point] = []
        for point in points:
            payload = point.get(self.spec.payload_key)
            point_date = _record_civil_date(payload) if isinstance(payload, dict) else None
            if point_date is None or start <= point_date <= end:
                filtered.append(point)
        return filtered

    def _range_start(self, value: Bound) -> datetime:
        if self.spec.filter_time_path.endswith("physical_time"):
            zone = UTC
        else:
            zone = account_timezone(self.session, self.account)
        if isinstance(value, datetime):
            return ensure_aware(value, zone).astimezone(zone)
        return datetime.combine(value, time.min, tzinfo=zone)

    def _range_end(self, value: Bound) -> datetime:
        if isinstance(value, datetime):
            return self._range_start(value)
        return self._range_start(value + timedelta(days=1))


def account_timezone(session: Session, account: HealthConnection) -> ZoneInfo:
    profile = session.scalar(select(UserProfile).where(UserProfile.user_id == account.user_id))
    if profile is None:
        return ZoneInfo("UTC")
    return timezone_for_profile(profile)


def ensure_aware(value: datetime, default_zone: tzinfo) -> datetime:
    if value.tzinfo is None:
        return value.replace(tzinfo=default_zone)
    return value


def _bound_date(value: Bound) -> date:
    if isinstance(value, datetime):
        return value.date()
    return value


def _timestamp_chunks(
    start: datetime, end: datetime, *, chunk_days: int | None
) -> list[tuple[datetime, datetime]]:
    chunks: list[tuple[datetime, datetime]] = []
    while start < end:
        chunk_end = end if chunk_days is None else min(end, start + timedelta(days=chunk_days))
        chunks.append((start, chunk_end))
        start = chunk_end
    return chunks


def _filter_for_range(filter_time_path: str, start: Bound, end: Bound) -> str:
    if not isinstance(start, datetime):
        start = datetime.combine(start, time.min)
        end = datetime.combine(end + timedelta(days=1), time.min)
    start_value = _filter_value(filter_time_path, start)
    end_value = _filter_value(filter_time_path, end)
    return f'{filter_time_path} >= "{start_value}" AND {filter_time_path} < "{end_value}"'


def _filter_value(filter_time_path: str, value: datetime) -> str:
    if filter_time_path.endswith("physical_time"):
        return _google_datetime(value, timespec="seconds")
    if filter_time_path.endswith(".date"):
        return value.date().isoformat()
    return value.replace(tzinfo=None).isoformat(timespec="seconds")


def _google_datetime(value: datetime, *, timespec: str = "auto") -> str:
    utc_value = ensure_aware(value, UTC).astimezone(UTC)
    return utc_value.isoformat(timespec=timespec).replace("+00:00", "Z")


def _parse_google_datetime(value: object) -> datetime | None:
    if not isinstance(value, str) or not value:
        return None
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    return ensure_aware(parsed, UTC).astimezone(UTC)


def _measurement_points(payload_key: str, items: list[Point], zone: ZoneInfo) -> list[Point]:
    points: list[Point] = []
    for item in items:
        if not isinstance(item, dict):
            continue
        start_time = _parse_google_datetime(item.get("startTime"))
        end_time = _parse_google_datetime(item.get("endTime"))
        if start_time is None or end_time is None:
            continue
        local_start = start_time.astimezone(zone)
        civil_start = {
            "year": local_start.year,
            "month": local_start.month,
            "day": local_start.day,
        }
        interval = {
            "startTime": _google_datetime(start_time),
            "endTime": _google_datetime(end_time),
            "civilStartTime": {"date": civil_start},
        }
        points.append(
            {
                "dataSource": {"platform": "GOOGLE_HEALTH_ROLLUP"},
                payload_key: {**(item.get(payload_key) or {}), "interval": interval},
            }
        )
    return points
