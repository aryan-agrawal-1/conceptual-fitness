from __future__ import annotations

import enum
from datetime import date, datetime
from typing import Annotated, Any
from uuid import uuid4

from sqlalchemy import JSON, ForeignKey, Index, String, Text, UniqueConstraint, text
from sqlalchemy.orm import Mapped, MappedColumn, mapped_column, relationship

from app.core.security import utcnow
from app.db.sealed_json import SealedJSON
from app.db.session import Base


def new_uuid() -> str:
    return str(uuid4())


def cascading_key(target: str, **options: Any) -> MappedColumn[Any]:
    return mapped_column(ForeignKey(target, ondelete="CASCADE"), **options)


Identifier = Annotated[str, mapped_column(String(36), primary_key=True, default=new_uuid)]
OwnerId = Annotated[str, cascading_key("users.id", index=True)]
ConnectionId = Annotated[str, cascading_key("health_connections.id", index=True)]
RawRecordId = Annotated[
    str, mapped_column(ForeignKey("raw_health_records.id", ondelete="SET NULL"))
]
CatalogItemId = Annotated[
    str, mapped_column(ForeignKey("exercise_catalog.id", ondelete="SET NULL"), index=True)
]
CreatedAt = Annotated[datetime, mapped_column(default=utcnow)]
UpdatedAt = Annotated[datetime, mapped_column(default=utcnow, onupdate=utcnow)]


class ConnectionStatus(str, enum.Enum):
    connected = "connected"
    disconnected = "disconnected"
    errored = "errored"


class SyncStatus(str, enum.Enum):
    pending = "pending"
    running = "running"
    succeeded = "succeeded"
    failed = "failed"


class ScoreStatus(str, enum.Enum):
    waiting_for_sleep = "waiting_for_sleep"
    in_progress = "in_progress"
    scored = "scored"
    missing_data = "missing_data"


class User(Base):
    __tablename__ = "users"

    id: Mapped[Identifier]
    email: Mapped[str | None] = mapped_column(String(320))
    first_name: Mapped[str | None] = mapped_column(String(80))
    last_name: Mapped[str | None] = mapped_column(String(80))
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]
    deletion_requested_at: Mapped[datetime | None]
    deletion_scheduled_for: Mapped[datetime | None] = mapped_column(index=True)

    sign_in_identities: Mapped[list[SignInIdentity]] = relationship(
        back_populates="user", cascade="all, delete-orphan"
    )

    health_connections: Mapped[list[HealthConnection]] = relationship(
        back_populates="user", cascade="all, delete-orphan"
    )

    profile: Mapped[UserProfile | None] = relationship(
        back_populates="user", cascade="all, delete-orphan", uselist=False
    )

    app_sessions: Mapped[list[AppSession]] = relationship(
        back_populates="user", cascade="all, delete-orphan"
    )


class JournalState(Base):
    __tablename__ = "journal_states"

    user_id: Mapped[str] = cascading_key("users.id", primary_key=True)
    revision: Mapped[int] = mapped_column(default=0)
    analysis_revision: Mapped[int] = mapped_column(default=0)
    analysis_dirty_from: Mapped[date | None]


class JournalEntry(Base):
    __tablename__ = "journal_entries"
    __table_args__ = (
        UniqueConstraint("user_id", "journal_date", "behaviour_id", name="uq_journal_entry_day_item"),
        Index("ix_journal_entries_user_revision", "user_id", "revision"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[str] = cascading_key("users.id")
    journal_date: Mapped[date]
    behaviour_id: Mapped[str] = mapped_column(String(80))
    edited_at: Mapped[datetime]
    mutation_id: Mapped[str] = mapped_column(String(36))
    deleted: Mapped[bool] = mapped_column(default=False)
    response: Mapped[dict | None] = mapped_column(SealedJSON)
    normalized: Mapped[dict | None] = mapped_column(SealedJSON)
    revision: Mapped[int]


class JournalPreference(Base):
    __tablename__ = "journal_preferences"
    __table_args__ = (
        UniqueConstraint("user_id", "key", name="uq_journal_preference_key"),
        Index("ix_journal_preferences_user_revision", "user_id", "revision"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[str] = cascading_key("users.id")
    key: Mapped[str] = mapped_column(String(100))
    value: Mapped[bool]
    edited_at: Mapped[datetime]
    mutation_id: Mapped[str] = mapped_column(String(36))
    revision: Mapped[int]


class JournalCompletion(Base):
    __tablename__ = "journal_completions"
    __table_args__ = (
        UniqueConstraint("user_id", "journal_date", name="uq_journal_completion_day"),
        Index("ix_journal_completions_user_revision", "user_id", "revision"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[str] = cascading_key("users.id")
    journal_date: Mapped[date]
    completed: Mapped[bool]
    first_completed_at: Mapped[datetime]
    timezone: Mapped[str] = mapped_column(String(80))
    edited_at: Mapped[datetime]
    mutation_id: Mapped[str] = mapped_column(String(36))
    revision: Mapped[int]


class NutritionState(Base):
    __tablename__ = "nutrition_states"

    user_id: Mapped[str] = cascading_key("users.id", primary_key=True)
    revision: Mapped[int] = mapped_column(default=0)


class NutritionLog:
    """A deleted log keeps its row without its values, so other devices learn it is gone.

    `copy_of` names the counted log when the same entry also arrived through another connection.

    `correction` holds what the person changed on an imported log, and wins over the imported values, which
    stay as they arrived. `corrected_at` and `correction_id` order corrections, and stay when one is undone.
    """

    user_id: Mapped[str] = cascading_key("users.id", primary_key=True)
    id: Mapped[str] = mapped_column(String(36), primary_key=True)
    entry_date: Mapped[date | None]
    logged_at: Mapped[datetime | None]
    origin: Mapped[str] = mapped_column(String(16))
    source_name: Mapped[str | None] = mapped_column(String(160))
    connection_id: Mapped[str | None] = mapped_column(String(36))
    copy_of: Mapped[str | None] = mapped_column(String(36))
    correction: Mapped[dict | None] = mapped_column(JSON(none_as_null=True))
    corrected_at: Mapped[datetime | None]
    correction_id: Mapped[str | None] = mapped_column(String(36))
    edited_at: Mapped[datetime]
    mutation_id: Mapped[str] = mapped_column(String(36))
    deleted: Mapped[bool] = mapped_column(default=False)
    revision: Mapped[int]


class FoodLog(NutritionLog, Base):
    __tablename__ = "food_logs"
    __table_args__ = (
        Index("ix_food_logs_user_revision", "user_id", "revision"),
        Index("ix_food_logs_user_date", "user_id", "entry_date"),
        Index("ix_food_logs_user_copy", "user_id", "copy_of"),
    )

    name: Mapped[str | None] = mapped_column(String(200))
    meal: Mapped[str | None] = mapped_column(String(16))
    calories_kcal: Mapped[float | None]
    protein_g: Mapped[float | None]
    carbs_g: Mapped[float | None]
    fat_g: Mapped[float | None]
    fiber_g: Mapped[float | None]
    sugar_g: Mapped[float | None]
    sodium_mg: Mapped[float | None]


class WaterLog(NutritionLog, Base):
    __tablename__ = "water_logs"
    __table_args__ = (
        Index("ix_water_logs_user_revision", "user_id", "revision"),
        Index("ix_water_logs_user_date", "user_id", "entry_date"),
        Index("ix_water_logs_user_copy", "user_id", "copy_of"),
    )

    amount_ml: Mapped[float | None]


class SavedNutrition(Base):
    """A food or water log from the app that is also in the health platform it was connected to.

    `name` is the point in Google Health. The phone saves to Apple Health by itself, so nothing else is known then.
    `creating_at` is the time of an entry that Google was asked to save without confirming it yet.
    """

    __tablename__ = "saved_nutrition"

    connection_id: Mapped[str] = cascading_key("health_connections.id", primary_key=True)
    log_id: Mapped[str] = mapped_column(String(36), primary_key=True)
    kind: Mapped[str] = mapped_column(String(8), primary_key=True)
    name: Mapped[str | None] = mapped_column(String(255))
    creating_at: Mapped[datetime | None]
    saved_revision: Mapped[int | None]
    refused: Mapped[bool] = mapped_column(default=False)


class NutritionGoal(Base):
    """The daily goals from `start_date` until the next row starts. All empty means no goals.

    The calorie goal is a range relative to what is burned that day: -200 to -100 is a deficit.
    """

    __tablename__ = "nutrition_goals"
    __table_args__ = (Index("ix_nutrition_goals_user_revision", "user_id", "revision"),)

    user_id: Mapped[str] = cascading_key("users.id", primary_key=True)
    start_date: Mapped[date] = mapped_column(primary_key=True)
    balance_from_kcal: Mapped[int | None]
    balance_to_kcal: Mapped[int | None]
    protein_g: Mapped[float | None]
    carbs_g: Mapped[float | None]
    fat_g: Mapped[float | None]
    edited_at: Mapped[datetime]
    mutation_id: Mapped[str] = mapped_column(String(36))
    revision: Mapped[int]


class UserProfile(Base):
    __tablename__ = "user_profiles"
    __table_args__ = (UniqueConstraint("user_id", name="uq_user_profiles_user_id"),)

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    timezone: Mapped[str] = mapped_column(String(80), default="UTC")
    date_of_birth: Mapped[date | None]
    birth_year: Mapped[int | None]
    sex: Mapped[str | None] = mapped_column(String(32))
    height_cm: Mapped[float | None]
    weight_kg: Mapped[float | None]
    weather_enabled: Mapped[bool] = mapped_column(default=False)
    location_permission_status: Mapped[str | None] = mapped_column(String(32))
    height_source_preference: Mapped[str] = mapped_column(String(32), default="device")
    weight_source_preference: Mapped[str] = mapped_column(String(32), default="device")
    fitness_goal: Mapped[str | None] = mapped_column(String(80))
    secondary_goals: Mapped[list[str]] = mapped_column(default=list)
    constraints: Mapped[dict[str, Any]] = mapped_column(default=dict)
    unit_system: Mapped[str] = mapped_column(String(16), default="metric")
    sleep_target_minutes: Mapped[int] = mapped_column(default=480)
    onboarding_completed_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]

    user: Mapped[User] = relationship(back_populates="profile")


class SignInIdentity(Base):
    __tablename__ = "sign_in_identities"
    __table_args__ = (
        UniqueConstraint("provider", "subject", name="uq_sign_in_identities_provider_subject"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    provider: Mapped[str] = mapped_column(String(32))
    subject: Mapped[str] = mapped_column(String(255))
    email: Mapped[str | None] = mapped_column(String(320))
    encrypted_refresh_token: Mapped[str | None] = mapped_column(Text)
    created_at: Mapped[CreatedAt]
    last_signed_in_at: Mapped[datetime | None]

    user: Mapped[User] = relationship(back_populates="sign_in_identities")


class HealthConnection(Base):
    __tablename__ = "health_connections"
    __table_args__ = (
        UniqueConstraint(
            "provider", "external_user_id", name="uq_health_connections_provider_external_user"
        ),
        UniqueConstraint(
            "provider", "external_legacy_user_id", name="uq_health_connections_provider_legacy_user"
        ),
        Index(
            "uq_health_connections_one_active",
            "user_id",
            unique=True,
            postgresql_where=text("status <> 'disconnected'"),
            sqlite_where=text("status <> 'disconnected'"),
        ),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    provider: Mapped[str] = mapped_column(String(32), default="google_health")
    external_user_id: Mapped[str | None] = mapped_column(String(128))
    external_legacy_user_id: Mapped[str | None] = mapped_column(String(128))
    account_subject: Mapped[str | None] = mapped_column(String(255), index=True)
    granted_scopes: Mapped[list[str]] = mapped_column(default=list)
    encrypted_refresh_token: Mapped[str | None] = mapped_column(Text)
    access_token_expires_at: Mapped[datetime | None]
    status: Mapped[ConnectionStatus] = mapped_column(default=ConnectionStatus.connected)
    connected_at: Mapped[datetime] = mapped_column(default=utcnow)
    disconnected_at: Mapped[datetime | None]
    last_token_refresh_at: Mapped[datetime | None]
    last_sync_at: Mapped[datetime | None]
    sync_started_at: Mapped[datetime | None]
    last_error: Mapped[str | None] = mapped_column(Text)
    # Food and water logged in the app from this moment on are also saved to this platform. Empty means off.
    nutrition_saving_since: Mapped[datetime | None]
    nutrition_saving_active_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]

    user: Mapped[User] = relationship(back_populates="health_connections")


class OAuthState(Base):
    __tablename__ = "oauth_states"

    id: Mapped[Identifier]
    state_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    user_id: Mapped[str | None] = cascading_key("users.id")
    device_id_hash: Mapped[str | None] = mapped_column(String(64))
    redirect_after: Mapped[str | None] = mapped_column(Text)
    provider: Mapped[str] = mapped_column(String(32), default="google")
    purpose: Mapped[str] = mapped_column(String(32), default="sign_in")
    device_public_key: Mapped[str | None] = mapped_column(String(88))
    source_session_id: Mapped[str | None] = mapped_column(String(36))
    scopes: Mapped[list[str]] = mapped_column(default=list)
    expires_at: Mapped[datetime]
    consumed_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]


class AppSession(Base):
    __tablename__ = "app_sessions"
    __table_args__ = (Index("ix_app_sessions_user_active", "user_id", "revoked_at"),)

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    device_id_hash: Mapped[str] = mapped_column(String(64), index=True)
    device_public_key: Mapped[str | None] = mapped_column(String(88))
    expires_at: Mapped[datetime] = mapped_column(index=True)
    revoked_at: Mapped[datetime | None]
    last_used_at: Mapped[datetime | None]
    user_agent: Mapped[str | None] = mapped_column(String(256))
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]

    user: Mapped[User] = relationship(back_populates="app_sessions")
    access_tokens: Mapped[list[AppAccessToken]] = relationship(
        back_populates="session", cascade="all, delete-orphan"
    )
    refresh_tokens: Mapped[list[AppRefreshToken]] = relationship(
        back_populates="session", cascade="all, delete-orphan"
    )


class AppAccessToken(Base):
    __tablename__ = "app_access_tokens"

    id: Mapped[Identifier]
    session_id: Mapped[str] = cascading_key("app_sessions.id", index=True)
    user_id: Mapped[OwnerId]
    token_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    expires_at: Mapped[datetime] = mapped_column(index=True)
    revoked_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]

    session: Mapped[AppSession] = relationship(back_populates="access_tokens")


class AppRefreshToken(Base):
    __tablename__ = "app_refresh_tokens"

    id: Mapped[Identifier]
    session_id: Mapped[str] = cascading_key("app_sessions.id", index=True)
    user_id: Mapped[OwnerId]
    token_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    expires_at: Mapped[datetime] = mapped_column(index=True)
    used_at: Mapped[datetime | None]
    revoked_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]

    session: Mapped[AppSession] = relationship(back_populates="refresh_tokens")


class AppAuthCode(Base):
    __tablename__ = "app_auth_codes"

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    code_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    device_id_hash: Mapped[str] = mapped_column(String(64), index=True)
    device_public_key: Mapped[str | None] = mapped_column(String(88))
    source_session_id: Mapped[str | None] = mapped_column(String(36))
    expires_at: Mapped[datetime] = mapped_column(index=True)
    consumed_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]


class SensitiveActionGrant(Base):
    __tablename__ = "sensitive_action_grants"

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    device_id_hash: Mapped[str] = mapped_column(String(64), index=True)
    session_id: Mapped[str | None] = cascading_key("app_sessions.id", index=True)
    device_public_key: Mapped[str | None] = mapped_column(String(88))
    purpose: Mapped[str] = mapped_column(String(32), index=True)
    token_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    expires_at: Mapped[datetime] = mapped_column(index=True)
    consumed_at: Mapped[datetime | None]
    verified_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]


class RawHealthRecord(Base):
    __tablename__ = "raw_health_records"
    __table_args__ = (
        UniqueConstraint("connection_id", "data_type", "source_record_id", name="uq_raw_record"),
        Index("ix_raw_records_user_data_type_date", "user_id", "data_type", "civil_date"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    connection_id: Mapped[ConnectionId]
    data_type: Mapped[str] = mapped_column(String(80))
    source_record_id: Mapped[str] = mapped_column(Text)
    source_platform: Mapped[str | None] = mapped_column(String(80))
    source_device: Mapped[str | None] = mapped_column(String(160))
    start_time: Mapped[datetime | None]
    end_time: Mapped[datetime | None]
    civil_date: Mapped[date | None]
    raw_json: Mapped[dict[str, Any]]
    content_hash: Mapped[str] = mapped_column(String(64))
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]

class MetricSample(Base):
    __tablename__ = "metric_samples"
    __table_args__ = (
        UniqueConstraint("raw_record_id", "metric", "observed_at", name="uq_metric_sample"),
        Index("ix_metric_samples_user_metric_time", "user_id", "metric", "observed_at"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    raw_record_id: Mapped[RawRecordId | None]
    metric: Mapped[str] = mapped_column(String(80))
    observed_at: Mapped[datetime]
    civil_date: Mapped[date | None]
    value: Mapped[float]
    unit: Mapped[str] = mapped_column(String(32))
    source_platform: Mapped[str | None] = mapped_column(String(80))
    source_device: Mapped[str | None] = mapped_column(String(160))
    measurement_type: Mapped[str | None] = mapped_column(String(16))
    created_at: Mapped[CreatedAt]

class MetricInterval(Base):
    __tablename__ = "metric_intervals"
    __table_args__ = (
        UniqueConstraint("raw_record_id", "metric", "start_time", "end_time", name="uq_metric_interval"),
        Index("ix_metric_intervals_user_metric_date", "user_id", "metric", "civil_date"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    raw_record_id: Mapped[RawRecordId | None]
    metric: Mapped[str] = mapped_column(String(80))
    start_time: Mapped[datetime]
    end_time: Mapped[datetime]
    civil_date: Mapped[date | None]
    value: Mapped[float]
    unit: Mapped[str] = mapped_column(String(32))
    source_platform: Mapped[str | None] = mapped_column(String(80))
    source_device: Mapped[str | None] = mapped_column(String(160))
    created_at: Mapped[CreatedAt]


class BucketRollup:
    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    metric: Mapped[str] = mapped_column(String(80))
    bucket_start: Mapped[datetime]
    civil_date: Mapped[date]
    avg_value: Mapped[float | None]
    min_value: Mapped[float | None]
    max_value: Mapped[float | None]
    sum_value: Mapped[float | None]
    sample_count: Mapped[int] = mapped_column(default=0)
    unit: Mapped[str] = mapped_column(String(32))
    source_platform: Mapped[str | None] = mapped_column(String(80))
    source_device: Mapped[str | None] = mapped_column(String(160))
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class MetricMinuteRollup(BucketRollup, Base):
    __tablename__ = "metric_minute_rollups"
    __table_args__ = (
        UniqueConstraint("user_id", "metric", "bucket_start", name="uq_metric_minute_rollup"),
        Index("ix_metric_minute_rollups_user_metric_date", "user_id", "metric", "civil_date"),
    )


class MetricHourlyRollup(BucketRollup, Base):
    __tablename__ = "metric_hourly_rollups"
    __table_args__ = (
        UniqueConstraint("user_id", "metric", "bucket_start", name="uq_metric_hourly_rollup"),
        Index("ix_metric_hourly_rollups_user_metric_date", "user_id", "metric", "civil_date"),
    )


class MetricDailyRollup(Base):
    __tablename__ = "metric_daily_rollups"
    __table_args__ = (
        UniqueConstraint("user_id", "metric", "civil_date", name="uq_metric_daily_rollup"),
        Index("ix_metric_daily_rollups_user_metric_date", "user_id", "metric", "civil_date"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    metric: Mapped[str] = mapped_column(String(80))
    civil_date: Mapped[date]
    avg_value: Mapped[float | None]
    min_value: Mapped[float | None]
    max_value: Mapped[float | None]
    sum_value: Mapped[float | None]
    sample_count: Mapped[int] = mapped_column(default=0)
    unit: Mapped[str] = mapped_column(String(32))
    metadata_json: Mapped[dict[str, Any]] = mapped_column(default=dict)
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class SleepSession(Base):
    __tablename__ = "sleep_sessions"
    __table_args__ = (UniqueConstraint("raw_record_id", name="uq_sleep_session_raw_record"),)

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    raw_record_id: Mapped[RawRecordId | None]
    start_time: Mapped[datetime]
    end_time: Mapped[datetime]
    civil_date: Mapped[date | None]
    minutes_asleep: Mapped[int | None]
    minutes_awake: Mapped[int | None]
    minutes_in_sleep_period: Mapped[int | None]
    stages_summary: Mapped[list[dict[str, Any]]] = mapped_column(default=list)
    stages: Mapped[list[dict[str, Any]]] = mapped_column(default=list)
    is_main_sleep: Mapped[bool] = mapped_column(default=False)
    created_at: Mapped[CreatedAt]


class Workout(Base):
    __tablename__ = "workouts"
    __table_args__ = (
        UniqueConstraint("raw_record_id", name="uq_workout_raw_record"),
        UniqueConstraint("user_id", "client_id", name="uq_workout_user_client_id"),
        Index("ix_workouts_user_status_start", "user_id", "status", "start_time"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    raw_record_id: Mapped[RawRecordId | None]
    workout_type: Mapped[str | None] = mapped_column(String(120))
    start_time: Mapped[datetime]
    end_time: Mapped[datetime]
    civil_date: Mapped[date | None]
    duration_seconds: Mapped[int | None]
    raw_summary: Mapped[dict[str, Any]] = mapped_column(default=dict)
    client_id: Mapped[str | None] = mapped_column(String(36))
    routine_id: Mapped[str | None] = mapped_column(String(36), index=True)
    title: Mapped[str | None] = mapped_column(String(160))
    status: Mapped[str] = mapped_column(String(24), default="completed")
    origin: Mapped[str] = mapped_column(String(24), default="wearable")
    timezone: Mapped[str] = mapped_column(String(80), default="UTC")
    notes: Mapped[str | None] = mapped_column(Text)
    session_rpe: Mapped[float | None]
    revision: Mapped[int] = mapped_column(default=1)
    last_editor_id: Mapped[str | None] = mapped_column(String(36))
    is_user_edited: Mapped[bool] = mapped_column(default=False)
    awaiting_wearable: Mapped[bool] = mapped_column(default=False)
    completed_at: Mapped[datetime | None]
    deleted_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class ExerciseCatalogItem(Base):
    __tablename__ = "exercise_catalog"
    __table_args__ = (
        UniqueConstraint("source", "external_id", name="uq_exercise_catalog_source_external"),
        Index("ix_exercise_catalog_user_name", "user_id", "name"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[str | None] = cascading_key("users.id", index=True)
    external_id: Mapped[str | None] = mapped_column(String(180))
    source: Mapped[str] = mapped_column(String(40), default="custom")
    source_version: Mapped[str | None] = mapped_column(String(64))
    name: Mapped[str] = mapped_column(String(180))
    aliases: Mapped[list[str]] = mapped_column(default=list)
    instructions: Mapped[list[str]] = mapped_column(default=list)
    media: Mapped[list[dict[str, Any]]] = mapped_column(default=list)
    force: Mapped[str | None] = mapped_column(String(32))
    level: Mapped[str | None] = mapped_column(String(32))
    mechanic: Mapped[str | None] = mapped_column(String(32))
    equipment: Mapped[str | None] = mapped_column(String(80))
    category: Mapped[str | None] = mapped_column(String(80))
    movement_pattern: Mapped[str | None] = mapped_column(String(80))
    primary_muscles: Mapped[list[str]] = mapped_column(default=list)
    secondary_muscles: Mapped[list[str]] = mapped_column(default=list)
    measurement_schema: Mapped[str] = mapped_column(String(40), default="reps_load")
    is_unilateral: Mapped[bool] = mapped_column(default=False)
    default_rest_seconds: Mapped[int | None]
    is_curated: Mapped[bool] = mapped_column(default=False)
    is_archived: Mapped[bool] = mapped_column(default=False)
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class ExerciseFavorite(Base):
    __tablename__ = "exercise_favorites"
    __table_args__ = (
        UniqueConstraint("user_id", "exercise_id", name="uq_exercise_favorite_user_exercise"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    exercise_id: Mapped[str] = cascading_key("exercise_catalog.id", index=True)
    created_at: Mapped[CreatedAt]


class WorkoutSource(Base):
    __tablename__ = "workout_sources"
    __table_args__ = (
        UniqueConstraint("raw_record_id", name="uq_workout_source_raw_record"),
        UniqueConstraint(
            "user_id", "provider", "source_record_id", name="uq_workout_source_identity"
        ),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    workout_id: Mapped[str] = cascading_key("workouts.id", index=True)
    raw_record_id: Mapped[RawRecordId | None]
    provider: Mapped[str] = mapped_column(String(40))
    source_record_id: Mapped[str] = mapped_column(Text)
    source_platform: Mapped[str | None] = mapped_column(String(80))
    source_device: Mapped[str | None] = mapped_column(String(160))
    start_time: Mapped[datetime | None]
    end_time: Mapped[datetime | None]
    payload: Mapped[dict[str, Any]] = mapped_column(default=dict)
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class WorkoutExercise(Base):
    __tablename__ = "workout_exercises"
    __table_args__ = (
        UniqueConstraint("workout_id", "order_index", name="uq_workout_exercise_order"),
        Index("ix_workout_exercises_workout_order", "workout_id", "order_index"),
    )

    id: Mapped[Identifier]
    workout_id: Mapped[str] = cascading_key("workouts.id", index=True)
    exercise_id: Mapped[CatalogItemId | None]
    order_index: Mapped[int]
    group_id: Mapped[str | None] = mapped_column(String(36))
    name_snapshot: Mapped[str] = mapped_column(String(180))
    measurement_schema: Mapped[str] = mapped_column(String(40))
    primary_muscles: Mapped[list[str]] = mapped_column(default=list)
    secondary_muscles: Mapped[list[str]] = mapped_column(default=list)
    rest_seconds: Mapped[int | None]
    notes: Mapped[str | None] = mapped_column(Text)
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class WorkoutSet(Base):
    __tablename__ = "workout_sets"
    __table_args__ = (
        UniqueConstraint("workout_exercise_id", "order_index", name="uq_workout_set_order"),
    )

    id: Mapped[Identifier]
    workout_exercise_id: Mapped[str] = cascading_key("workout_exercises.id", index=True)
    order_index: Mapped[int]
    set_type: Mapped[str] = mapped_column(String(24), default="working")
    status: Mapped[str] = mapped_column(String(24), default="planned")
    drop_group_id: Mapped[str | None] = mapped_column(String(36))
    reps: Mapped[int | None]
    load_value: Mapped[float | None]
    load_unit: Mapped[str | None] = mapped_column(String(16))
    load_per_implement: Mapped[float | None]
    implement_count: Mapped[int | None]
    side_count: Mapped[int | None]
    duration_seconds: Mapped[int | None]
    distance_meters: Mapped[float | None]
    assistance_kg: Mapped[float | None]
    added_load_kg: Mapped[float | None]
    rir: Mapped[float | None]
    notes: Mapped[str | None] = mapped_column(Text)
    completed_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class WorkoutRoutine(Base):
    __tablename__ = "workout_routines"
    __table_args__ = (Index("ix_workout_routines_user_archived", "user_id", "is_archived"),)

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    name: Mapped[str] = mapped_column(String(160))
    notes: Mapped[str | None] = mapped_column(Text)
    scheduled_weekdays: Mapped[list[int]] = mapped_column(default=list)
    is_favorite: Mapped[bool] = mapped_column(default=False)
    is_archived: Mapped[bool] = mapped_column(default=False)
    last_performed_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class RoutineExercise(Base):
    __tablename__ = "routine_exercises"
    __table_args__ = (
        UniqueConstraint("routine_id", "order_index", name="uq_routine_exercise_order"),
    )

    id: Mapped[Identifier]
    routine_id: Mapped[str] = cascading_key("workout_routines.id", index=True)
    exercise_id: Mapped[CatalogItemId | None]
    order_index: Mapped[int]
    group_id: Mapped[str | None] = mapped_column(String(36))
    name_snapshot: Mapped[str] = mapped_column(String(180))
    measurement_schema: Mapped[str] = mapped_column(String(40))
    target_sets: Mapped[int | None]
    target_reps_min: Mapped[int | None]
    target_reps_max: Mapped[int | None]
    target_load_value: Mapped[float | None]
    target_load_unit: Mapped[str | None] = mapped_column(String(16))
    target_duration_seconds: Mapped[int | None]
    target_distance_meters: Mapped[float | None]
    target_rir: Mapped[float | None]
    rest_seconds: Mapped[int | None]
    notes: Mapped[str | None] = mapped_column(Text)
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class WorkoutMatchRejection(Base):
    __tablename__ = "workout_match_rejections"
    __table_args__ = (
        UniqueConstraint(
            "user_id", "left_workout_id", "right_workout_id", name="uq_workout_match_rejection"
        ),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    left_workout_id: Mapped[str] = cascading_key("workouts.id")
    right_workout_id: Mapped[str] = cascading_key("workouts.id")
    reason: Mapped[str | None] = mapped_column(String(120))
    created_at: Mapped[CreatedAt]


class DailySummary(Base):
    __tablename__ = "daily_summaries"
    __table_args__ = (UniqueConstraint("user_id", "summary_date", name="uq_daily_summary_user_date"),)

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    summary_date: Mapped[date] = mapped_column(index=True)
    steps: Mapped[int | None]
    active_calories: Mapped[float | None]
    total_calories: Mapped[float | None]
    distance_meters: Mapped[float | None]
    resting_heart_rate: Mapped[float | None]
    heart_rate_variability: Mapped[float | None]
    heart_rate_variability_type: Mapped[str | None] = mapped_column(String(16))
    hrv_rmssd: Mapped[float | None]
    hrv_sdnn: Mapped[float | None]
    oxygen_saturation: Mapped[float | None]
    respiratory_rate: Mapped[float | None]
    sleep_minutes: Mapped[int | None]
    workout_count: Mapped[int] = mapped_column(default=0)
    data_quality: Mapped[str] = mapped_column(String(32), default="weak")
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class DailyBaseline(Base):
    __tablename__ = "daily_baselines"
    __table_args__ = (
        UniqueConstraint(
            "user_id",
            "baseline_date",
            "metric",
            "algorithm_version",
            name="uq_daily_baseline_user_date_metric_version",
        ),
        Index("ix_daily_baselines_user_metric_date", "user_id", "metric", "baseline_date"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    baseline_date: Mapped[date] = mapped_column(index=True)
    metric: Mapped[str] = mapped_column(String(80))
    algorithm_version: Mapped[str] = mapped_column(String(40))
    window_days: Mapped[int]
    valid_day_count: Mapped[int] = mapped_column(default=0)
    mean_value: Mapped[float | None]
    median_value: Mapped[float | None]
    spread_value: Mapped[float | None]
    lower_bound: Mapped[float | None]
    upper_bound: Mapped[float | None]
    confidence_phase: Mapped[str] = mapped_column(String(32), default="missing")
    included_dates: Mapped[list[str]] = mapped_column(default=list)
    exclusions: Mapped[list[dict[str, Any]]] = mapped_column(default=list)
    metadata_json: Mapped[dict[str, Any]] = mapped_column(default=dict)
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class DailyScore(Base):
    __tablename__ = "daily_scores"
    __table_args__ = (
        UniqueConstraint(
            "user_id",
            "score_date",
            "score_type",
            "algorithm_version",
            name="uq_daily_score_user_date_type_version",
        ),
        Index("ix_daily_scores_user_type_date", "user_id", "score_type", "score_date"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    score_date: Mapped[date] = mapped_column(index=True)
    score_type: Mapped[str] = mapped_column(String(40))
    algorithm_version: Mapped[str] = mapped_column(String(40))
    value: Mapped[float | None]
    value_unit: Mapped[str] = mapped_column(String(32))
    status: Mapped[ScoreStatus] = mapped_column(default=ScoreStatus.missing_data)
    confidence_phase: Mapped[str] = mapped_column(String(32), default="missing")
    data_quality: Mapped[str] = mapped_column(String(32), default="missing")
    components: Mapped[dict[str, Any]] = mapped_column(default=dict)
    inputs: Mapped[dict[str, Any]] = mapped_column(default=dict)
    reasons: Mapped[list[dict[str, Any]]] = mapped_column(default=list)
    computed_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class StrainTarget(Base):
    __tablename__ = "strain_targets"
    __table_args__ = (
        UniqueConstraint(
            "user_id",
            "week_start_date",
            "algorithm_version",
            name="uq_strain_target_user_week_version",
        ),
        Index("ix_strain_targets_user_week", "user_id", "week_start_date"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    week_start_date: Mapped[date] = mapped_column(index=True)
    algorithm_version: Mapped[str] = mapped_column(String(40))
    target_load_points: Mapped[float | None]
    chronic_load_points: Mapped[float | None]
    acute_load_points: Mapped[float | None]
    progress_load_points: Mapped[float] = mapped_column(default=0.0)
    progress_ratio: Mapped[float | None]
    load_band: Mapped[str] = mapped_column(String(32), default="unknown")
    confidence_phase: Mapped[str] = mapped_column(String(32), default="missing")
    components: Mapped[dict[str, Any]] = mapped_column(default=dict)
    inputs: Mapped[dict[str, Any]] = mapped_column(default=dict)
    computed_at: Mapped[datetime | None]
    created_at: Mapped[CreatedAt]
    updated_at: Mapped[UpdatedAt]


class BehaviourAnalysisRun(Base):
    __tablename__ = "behaviour_analysis_runs"
    __table_args__ = (
        Index("ix_behaviour_analysis_runs_user_started", "user_id", "started_at"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[str] = cascading_key("users.id")
    algorithm_version: Mapped[str] = mapped_column(String(40))
    map_version: Mapped[str] = mapped_column(String(40))
    catalogue_version: Mapped[int]
    trigger: Mapped[str] = mapped_column(String(24))
    status: Mapped[str] = mapped_column(String(24), default="running")
    error_code: Mapped[str | None] = mapped_column(String(80))
    window_start: Mapped[date]
    window_end: Mapped[date]
    tracking_day: Mapped[int] = mapped_column(default=0)
    checkpoint_day: Mapped[int | None]
    analysis_revision: Mapped[int] = mapped_column(default=0)
    settings: Mapped[dict[str, Any]] = mapped_column(default=dict)
    started_at: Mapped[datetime] = mapped_column(default=utcnow)
    completed_at: Mapped[datetime | None]


class BehaviourAnalysisResult(Base):
    __tablename__ = "behaviour_analysis_results"
    __table_args__ = (
        Index("ix_behaviour_analysis_results_run", "run_id"),
        Index("ix_behaviour_analysis_results_user_pair", "user_id", "pair_id"),
    )

    id: Mapped[Identifier]
    run_id: Mapped[str] = cascading_key("behaviour_analysis_runs.id")
    user_id: Mapped[str] = cascading_key("users.id")
    pair_id: Mapped[str] = mapped_column(String(120))
    input_id: Mapped[str] = mapped_column(String(80))
    outcome_id: Mapped[str] = mapped_column(String(80))
    lag_days: Mapped[int]
    tier: Mapped[str] = mapped_column(String(24))
    stratum: Mapped[str] = mapped_column(String(24), default="all")
    stage: Mapped[str] = mapped_column(String(32))
    suppression_reason: Mapped[str | None] = mapped_column(String(80))
    held_reason: Mapped[str | None] = mapped_column(String(80))
    coding: Mapped[str] = mapped_column(String(24))
    exposed_days: Mapped[int] = mapped_column(default=0)
    comparison_days: Mapped[int] = mapped_column(default=0)
    estimates: Mapped[list[dict[str, Any]]] = mapped_column(default=list)
    p_value: Mapped[float | None]
    q_value: Mapped[float | None]
    checks: Mapped[dict[str, Any]] = mapped_column(default=dict)
    labels: Mapped[list[str]] = mapped_column(default=list)
    included_dates: Mapped[list[str]] = mapped_column(default=list)
    excluded_days: Mapped[list[dict[str, Any]]] = mapped_column(default=list)
    created_at: Mapped[CreatedAt]


class BehaviourPatternView(Base):
    __tablename__ = "behaviour_pattern_views"
    __table_args__ = (
        UniqueConstraint("user_id", "pair_id", "stratum", name="uq_behaviour_pattern_views_pair"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[str] = cascading_key("users.id")
    pair_id: Mapped[str] = mapped_column(String(120))
    stratum: Mapped[str] = mapped_column(String(24), default="all")
    stage_when_seen: Mapped[str] = mapped_column(String(32))
    checkpoint_day: Mapped[int | None]
    first_seen_at: Mapped[datetime] = mapped_column(default=utcnow)


class BehaviourExperiment(Base):
    __tablename__ = "behaviour_experiments"
    __table_args__ = (
        Index("ix_behaviour_experiments_user_started", "user_id", "started_at"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[str] = cascading_key("users.id")
    behaviour_id: Mapped[str] = mapped_column(String(40))
    input_id: Mapped[str] = mapped_column(String(80))
    pair_id: Mapped[str] = mapped_column(String(120))
    outcome_id: Mapped[str] = mapped_column(String(80))
    stratum: Mapped[str] = mapped_column(String(24), default="all")
    status: Mapped[str] = mapped_column(String(24), default="active")
    start_date: Mapped[date]
    end_date: Mapped[date]
    started_at: Mapped[datetime] = mapped_column(default=utcnow)
    stopped_at: Mapped[datetime | None]
    completed_at: Mapped[datetime | None]


class DailyContext(Base):
    __tablename__ = "daily_contexts"
    __table_args__ = (
        Index("ix_daily_contexts_user_date_type", "user_id", "context_date", "context_type"),
    )

    id: Mapped[Identifier]
    user_id: Mapped[OwnerId]
    context_date: Mapped[date] = mapped_column(index=True)
    context_type: Mapped[str] = mapped_column(String(80))
    source: Mapped[str] = mapped_column(String(32), default="manual")
    severity: Mapped[str | None] = mapped_column(String(32))
    value: Mapped[dict[str, Any]] = mapped_column(default=dict)
    created_at: Mapped[CreatedAt]

class SyncCursor(Base):
    __tablename__ = "sync_cursors"
    __table_args__ = (UniqueConstraint("connection_id", "data_type", name="uq_sync_cursor"),)

    id: Mapped[Identifier]
    connection_id: Mapped[ConnectionId]
    data_type: Mapped[str] = mapped_column(String(80))
    last_successful_start: Mapped[date | None]
    last_successful_end: Mapped[date | None]
    last_successful_start_at: Mapped[datetime | None]
    last_successful_end_at: Mapped[datetime | None]
    status: Mapped[SyncStatus] = mapped_column(default=SyncStatus.pending)
    last_page_token: Mapped[str | None] = mapped_column(Text)
    last_error: Mapped[str | None] = mapped_column(Text)
    updated_at: Mapped[UpdatedAt]


class DeviceSyncProgress(Base):
    __tablename__ = "device_sync_progress"
    __table_args__ = (
        UniqueConstraint("connection_id", "data_type", "phase", name="uq_device_sync_progress"),
    )

    id: Mapped[Identifier]
    connection_id: Mapped[ConnectionId]
    data_type: Mapped[str] = mapped_column(String(80))
    phase: Mapped[str] = mapped_column(String(16))
    range_start: Mapped[date | None]
    range_end: Mapped[date | None]
    anchor: Mapped[str | None] = mapped_column(Text)
    status: Mapped[SyncStatus] = mapped_column(default=SyncStatus.running)
    samples_received: Mapped[int] = mapped_column(default=0)
    deletions_received: Mapped[int] = mapped_column(default=0)
    pending_rebuild_start: Mapped[date | None]
    pending_rebuild_end: Mapped[date | None]
    completed_at: Mapped[datetime | None]
    updated_at: Mapped[UpdatedAt]


class DeletedDeviceRecord(Base):
    __tablename__ = "deleted_device_records"
    __table_args__ = (
        UniqueConstraint("connection_id", "source_record_id", name="uq_deleted_device_record"),
    )

    id: Mapped[Identifier]
    connection_id: Mapped[ConnectionId]
    source_record_id: Mapped[str] = mapped_column(String(64))
    deleted_at: Mapped[datetime] = mapped_column(default=utcnow)


class HistoricalBackfill(Base):
    __tablename__ = "historical_backfills"
    __table_args__ = (
        UniqueConstraint(
            "connection_id",
            "data_type",
            "range_start",
            "range_end",
            name="uq_historical_backfill_range",
        ),
    )

    id: Mapped[Identifier]
    connection_id: Mapped[ConnectionId]
    data_type: Mapped[str] = mapped_column(String(80))
    range_start: Mapped[date]
    range_end: Mapped[date]
    last_successful_start: Mapped[date | None]
    last_successful_end: Mapped[date | None]
    last_successful_start_at: Mapped[datetime | None]
    last_successful_end_at: Mapped[datetime | None]
    last_page_token: Mapped[str | None] = mapped_column(Text)
    status: Mapped[SyncStatus] = mapped_column(default=SyncStatus.pending)
    last_error: Mapped[str | None] = mapped_column(Text)
    completed_at: Mapped[datetime | None]
    updated_at: Mapped[UpdatedAt]
