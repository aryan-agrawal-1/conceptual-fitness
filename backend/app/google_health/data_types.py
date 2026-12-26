from __future__ import annotations

from dataclasses import dataclass

from app.core.config import NUTRITION_SCOPE


GOOGLE_HEALTH_API_BASE_URL = "https://health.googleapis.com/v4"
GOOGLE_OAUTH_AUTHORIZE_URL = "https://accounts.google.com/o/oauth2/v2/auth"
GOOGLE_OAUTH_TOKEN_URL = "https://oauth2.googleapis.com/token"
GOOGLE_OAUTH_REVOKE_URL = "https://oauth2.googleapis.com/revoke"
GOOGLE_OAUTH_TOKENINFO_URL = "https://oauth2.googleapis.com/tokeninfo"
WEARABLES_DATA_SOURCE_FAMILY = "users/me/dataSourceFamilies/google-wearables"

CIVIL_START = "interval.civil_start_time"
CIVIL_END = "interval.civil_end_time"
PHYSICAL_TIME = "sample_time.physical_time"
DATE = "date"


@dataclass(frozen=True)
class DataTypeSpec:
    data_type: str
    payload_key: str
    metric: str
    storage: str
    unit: str
    filter_time_path: str
    prefer_reconcile: bool = False
    prefer_rollup: bool = False
    chunk_days: int | None = None
    page_size: int = 10000
    fail_sync_on_error: bool = True
    resume_page_tokens: bool = True
    use_timestamp_cursor: bool = False
    prune_missing: bool = False
    # How many days before the end each sync rereads, for entries people add or change days later.
    recheck_days: int = 0
    optional_scope: str | None = None


def _spec(
    data_type: str, metric: str, storage: str, unit: str, time_field: str, **options: int | bool | str
) -> DataTypeSpec:
    first_word, *other_words = data_type.split("-")
    return DataTypeSpec(
        data_type=data_type,
        payload_key=first_word + "".join(word.capitalize() for word in other_words),
        metric=metric,
        storage=storage,
        unit=unit,
        filter_time_path=f"{data_type.replace('-', '_')}.{time_field}",
        **options,
    )


SPECS = (
    _spec("steps", "steps", "interval", "count", CIVIL_START),
    _spec("distance", "distance", "interval", "meters", CIVIL_START),
    _spec("active-energy-burned", "active_calories", "interval", "kcal", CIVIL_START),
    _spec(
        "total-calories",
        "total_calories",
        "interval",
        "kcal",
        CIVIL_START,
        prefer_rollup=True,
        page_size=336,
    ),
    _spec(
        "heart-rate",
        "heart_rate",
        "sample",
        "bpm",
        PHYSICAL_TIME,
        prefer_reconcile=True,
        chunk_days=1,
        fail_sync_on_error=False,
        use_timestamp_cursor=True,
    ),
    _spec("daily-resting-heart-rate", "resting_heart_rate", "sample", "bpm", DATE),
    _spec("heart-rate-variability", "heart_rate_variability", "sample", "ms", PHYSICAL_TIME),
    _spec("daily-heart-rate-variability", "heart_rate_variability", "sample", "ms", DATE),
    _spec(
        "daily-heart-rate-zones",
        "daily_heart_rate_zones",
        "raw",
        "zones",
        DATE,
        fail_sync_on_error=False,
        resume_page_tokens=False,
    ),
    _spec(
        "time-in-heart-rate-zone",
        "time_in_heart_rate_zone",
        "interval",
        "seconds",
        CIVIL_START,
        fail_sync_on_error=False,
    ),
    _spec("oxygen-saturation", "oxygen_saturation", "sample", "percent", PHYSICAL_TIME),
    _spec("daily-oxygen-saturation", "oxygen_saturation", "sample", "percent", DATE),
    _spec("daily-respiratory-rate", "respiratory_rate", "sample", "breaths_per_min", DATE),
    _spec(
        "respiratory-rate-sleep-summary",
        "respiratory_rate",
        "sample",
        "breaths_per_min",
        PHYSICAL_TIME,
    ),
    _spec("sleep", "sleep", "sleep", "minutes", CIVIL_END, prefer_reconcile=True, page_size=25),
    _spec("exercise", "workout", "workout", "session", CIVIL_START, page_size=25, prune_missing=True),
    _spec("daily-vo2-max", "vo2_max", "sample", "ml_per_kg_min", DATE),
    _spec(
        "run-vo2-max",
        "run_vo2_max",
        "sample",
        "ml_per_kg_min",
        PHYSICAL_TIME,
        fail_sync_on_error=False,
    ),
    _spec(
        "daily-sleep-temperature-derivations",
        "skin_temperature_variation",
        "sample",
        "celsius",
        DATE,
        fail_sync_on_error=False,
    ),
    _spec(
        "active-zone-minutes",
        "active_zone_minutes",
        "interval",
        "minutes",
        CIVIL_START,
        fail_sync_on_error=False,
    ),
    _spec(
        "nutrition-log",
        "nutrition_log",
        "food",
        "log",
        CIVIL_START,
        fail_sync_on_error=False,
        prune_missing=True,
        recheck_days=7,
        optional_scope=NUTRITION_SCOPE,
    ),
    _spec(
        "hydration-log",
        "hydration_log",
        "water",
        "ml",
        CIVIL_START,
        fail_sync_on_error=False,
        prune_missing=True,
        recheck_days=7,
        optional_scope=NUTRITION_SCOPE,
    ),
    _spec("blood-glucose", "blood_glucose", "sample", "mg_dl", PHYSICAL_TIME, fail_sync_on_error=False),
    _spec("weight", "weight", "sample", "kg", PHYSICAL_TIME),
    _spec("height", "height", "sample", "meters", PHYSICAL_TIME),
)
DATA_TYPE_SPECS: dict[str, DataTypeSpec] = {spec.data_type: spec for spec in SPECS}
MVP_SYNC_DATA_TYPES: tuple[str, ...] = tuple(DATA_TYPE_SPECS)
