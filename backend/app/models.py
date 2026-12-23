from __future__ import annotations

import enum
from datetime import date, datetime
from typing import Any
from uuid import uuid4

from sqlalchemy import (
    Boolean,
    Date,
    DateTime,
    Enum,
    Float,
    ForeignKey,
    Index,
    Integer,
    JSON,
    String,
    Text,
    UniqueConstraint,
    text,
)
from sqlalchemy.orm import Mapped, mapped_column, relationship

from app.core.security import utcnow
from app.db.sealed_json import SealedJSON
from app.db.session import Base


def new_uuid() -> str:
    return str(uuid4())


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
    stale = "stale"
    missing_data = "missing_data"


class User(Base):
    __tablename__ = "users"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    email: Mapped[str | None] = mapped_column(String(320), nullable=True)
    first_name: Mapped[str | None] = mapped_column(String(80), nullable=True)
    last_name: Mapped[str | None] = mapped_column(String(80), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )
    deletion_requested_at: Mapped[datetime | None] = mapped_column(
        DateTime(timezone=True), nullable=True
    )
    deletion_scheduled_for: Mapped[datetime | None] = mapped_column(
        DateTime(timezone=True), nullable=True, index=True
    )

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

    user_id: Mapped[str] = mapped_column(
        ForeignKey("users.id", ondelete="CASCADE"), primary_key=True,
    )
    revision: Mapped[int] = mapped_column(Integer, default=0)
    analysis_revision: Mapped[int] = mapped_column(Integer, default=0)
    analysis_dirty_from: Mapped[date | None] = mapped_column(Date, nullable=True)


class JournalEntry(Base):
    __tablename__ = "journal_entries"
    __table_args__ = (
        UniqueConstraint("user_id", "journal_date", "behaviour_id", name="uq_journal_entry_day_item"),
        Index("ix_journal_entries_user_revision", "user_id", "revision"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    journal_date: Mapped[date] = mapped_column(Date)
    behaviour_id: Mapped[str] = mapped_column(String(80))
    edited_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    mutation_id: Mapped[str] = mapped_column(String(36))
    deleted: Mapped[bool] = mapped_column(Boolean, default=False)
    response: Mapped[dict | None] = mapped_column(SealedJSON, nullable=True)
    normalized: Mapped[dict | None] = mapped_column(SealedJSON, nullable=True)
    revision: Mapped[int] = mapped_column(Integer)


class JournalPreference(Base):
    __tablename__ = "journal_preferences"
    __table_args__ = (
        UniqueConstraint("user_id", "key", name="uq_journal_preference_key"),
        Index("ix_journal_preferences_user_revision", "user_id", "revision"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    key: Mapped[str] = mapped_column(String(100))
    value: Mapped[bool] = mapped_column(Boolean)
    edited_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    mutation_id: Mapped[str] = mapped_column(String(36))
    revision: Mapped[int] = mapped_column(Integer)


class JournalCompletion(Base):
    __tablename__ = "journal_completions"
    __table_args__ = (
        UniqueConstraint("user_id", "journal_date", name="uq_journal_completion_day"),
        Index("ix_journal_completions_user_revision", "user_id", "revision"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    journal_date: Mapped[date] = mapped_column(Date)
    completed: Mapped[bool] = mapped_column(Boolean)
    first_completed_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    timezone: Mapped[str] = mapped_column(String(80))
    edited_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    mutation_id: Mapped[str] = mapped_column(String(36))
    revision: Mapped[int] = mapped_column(Integer)


class UserProfile(Base):
    __tablename__ = "user_profiles"
    __table_args__ = (UniqueConstraint("user_id", name="uq_user_profiles_user_id"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    timezone: Mapped[str] = mapped_column(String(80), default="UTC")
    date_of_birth: Mapped[date | None] = mapped_column(Date, nullable=True)
    birth_year: Mapped[int | None] = mapped_column(Integer, nullable=True)
    sex: Mapped[str | None] = mapped_column(String(32), nullable=True)
    height_cm: Mapped[float | None] = mapped_column(Float, nullable=True)
    weight_kg: Mapped[float | None] = mapped_column(Float, nullable=True)
    weather_enabled: Mapped[bool] = mapped_column(Boolean, default=False)
    location_permission_status: Mapped[str | None] = mapped_column(String(32), nullable=True)
    height_source_preference: Mapped[str] = mapped_column(String(32), default="device")
    weight_source_preference: Mapped[str] = mapped_column(String(32), default="device")
    fitness_goal: Mapped[str | None] = mapped_column(String(80), nullable=True)
    secondary_goals: Mapped[list[str]] = mapped_column(JSON, default=list)
    constraints: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    unit_system: Mapped[str] = mapped_column(String(16), default="metric")
    sleep_target_minutes: Mapped[int] = mapped_column(Integer, default=480)
    onboarding_completed_at: Mapped[datetime | None] = mapped_column(
        DateTime(timezone=True), nullable=True
    )
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )

    user: Mapped[User] = relationship(back_populates="profile")


class SignInIdentity(Base):
    __tablename__ = "sign_in_identities"
    __table_args__ = (
        UniqueConstraint("provider", "subject", name="uq_sign_in_identities_provider_subject"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    provider: Mapped[str] = mapped_column(String(32))
    subject: Mapped[str] = mapped_column(String(255))
    email: Mapped[str | None] = mapped_column(String(320), nullable=True)
    encrypted_refresh_token: Mapped[str | None] = mapped_column(Text, nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    last_signed_in_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)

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

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    provider: Mapped[str] = mapped_column(String(32), default="google_health")
    external_user_id: Mapped[str | None] = mapped_column(String(128), nullable=True)
    external_legacy_user_id: Mapped[str | None] = mapped_column(String(128), nullable=True)
    account_subject: Mapped[str | None] = mapped_column(String(255), nullable=True, index=True)
    granted_scopes: Mapped[list[str]] = mapped_column(JSON, default=list)
    encrypted_refresh_token: Mapped[str | None] = mapped_column(Text, nullable=True)
    access_token_expires_at: Mapped[datetime | None] = mapped_column(
        DateTime(timezone=True), nullable=True
    )
    status: Mapped[ConnectionStatus] = mapped_column(
        Enum(ConnectionStatus), default=ConnectionStatus.connected
    )
    connected_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    disconnected_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    last_token_refresh_at: Mapped[datetime | None] = mapped_column(
        DateTime(timezone=True), nullable=True
    )
    last_sync_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    sync_started_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    last_error: Mapped[str | None] = mapped_column(Text, nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )

    user: Mapped[User] = relationship(back_populates="health_connections")


class OAuthState(Base):
    __tablename__ = "oauth_states"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    state_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    user_id: Mapped[str | None] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    device_id_hash: Mapped[str | None] = mapped_column(String(64), nullable=True)
    redirect_after: Mapped[str | None] = mapped_column(Text, nullable=True)
    provider: Mapped[str] = mapped_column(String(32), default="google")
    purpose: Mapped[str] = mapped_column(String(32), default="sign_in")
    device_public_key: Mapped[str | None] = mapped_column(String(88), nullable=True)
    source_session_id: Mapped[str | None] = mapped_column(String(36), nullable=True)
    scopes: Mapped[list[str]] = mapped_column(JSON, default=list)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    consumed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class AppSession(Base):
    __tablename__ = "app_sessions"
    __table_args__ = (Index("ix_app_sessions_user_active", "user_id", "revoked_at"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    device_id_hash: Mapped[str] = mapped_column(String(64), index=True)
    device_public_key: Mapped[str | None] = mapped_column(String(88), nullable=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), index=True)
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    last_used_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    user_agent: Mapped[str | None] = mapped_column(String(256), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )

    user: Mapped[User] = relationship(back_populates="app_sessions")
    access_tokens: Mapped[list[AppAccessToken]] = relationship(
        back_populates="session", cascade="all, delete-orphan"
    )
    refresh_tokens: Mapped[list[AppRefreshToken]] = relationship(
        back_populates="session", cascade="all, delete-orphan"
    )


class AppAccessToken(Base):
    __tablename__ = "app_access_tokens"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    session_id: Mapped[str] = mapped_column(
        ForeignKey("app_sessions.id", ondelete="CASCADE"), index=True
    )
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    token_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), index=True)
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)

    session: Mapped[AppSession] = relationship(back_populates="access_tokens")


class AppRefreshToken(Base):
    __tablename__ = "app_refresh_tokens"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    session_id: Mapped[str] = mapped_column(
        ForeignKey("app_sessions.id", ondelete="CASCADE"), index=True
    )
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    token_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), index=True)
    used_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)

    session: Mapped[AppSession] = relationship(back_populates="refresh_tokens")


class AppAuthCode(Base):
    __tablename__ = "app_auth_codes"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    code_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    device_id_hash: Mapped[str] = mapped_column(String(64), index=True)
    device_public_key: Mapped[str | None] = mapped_column(String(88), nullable=True)
    source_session_id: Mapped[str | None] = mapped_column(String(36), nullable=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), index=True)
    consumed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class SensitiveActionGrant(Base):
    __tablename__ = "sensitive_action_grants"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    device_id_hash: Mapped[str] = mapped_column(String(64), index=True)
    session_id: Mapped[str | None] = mapped_column(
        ForeignKey("app_sessions.id", ondelete="CASCADE"), index=True, nullable=True
    )
    device_public_key: Mapped[str | None] = mapped_column(String(88), nullable=True)
    purpose: Mapped[str] = mapped_column(String(32), index=True)
    token_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), index=True)
    consumed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    verified_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class RawHealthRecord(Base):
    __tablename__ = "raw_health_records"
    __table_args__ = (
        UniqueConstraint("connection_id", "data_type", "source_record_id", name="uq_raw_record"),
        Index("ix_raw_records_user_data_type_date", "user_id", "data_type", "civil_date"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    connection_id: Mapped[str] = mapped_column(
        ForeignKey("health_connections.id", ondelete="CASCADE"), index=True
    )
    data_type: Mapped[str] = mapped_column(String(80))
    source_record_id: Mapped[str] = mapped_column(Text)
    source_platform: Mapped[str | None] = mapped_column(String(80), nullable=True)
    source_device: Mapped[str | None] = mapped_column(String(160), nullable=True)
    start_time: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    end_time: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    civil_date: Mapped[date | None] = mapped_column(Date, nullable=True)
    raw_json: Mapped[dict[str, Any]] = mapped_column(JSON)
    content_hash: Mapped[str] = mapped_column(String(64))
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )

class MetricSample(Base):
    __tablename__ = "metric_samples"
    __table_args__ = (
        UniqueConstraint("raw_record_id", "metric", "observed_at", name="uq_metric_sample"),
        Index("ix_metric_samples_user_metric_time", "user_id", "metric", "observed_at"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    raw_record_id: Mapped[str | None] = mapped_column(
        ForeignKey("raw_health_records.id", ondelete="SET NULL"), nullable=True
    )
    metric: Mapped[str] = mapped_column(String(80))
    observed_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    civil_date: Mapped[date | None] = mapped_column(Date, nullable=True)
    value: Mapped[float] = mapped_column(Float)
    unit: Mapped[str] = mapped_column(String(32))
    source_platform: Mapped[str | None] = mapped_column(String(80), nullable=True)
    source_device: Mapped[str | None] = mapped_column(String(160), nullable=True)
    measurement_type: Mapped[str | None] = mapped_column(String(16), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)

class MetricInterval(Base):
    __tablename__ = "metric_intervals"
    __table_args__ = (
        UniqueConstraint("raw_record_id", "metric", "start_time", "end_time", name="uq_metric_interval"),
        Index("ix_metric_intervals_user_metric_date", "user_id", "metric", "civil_date"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    raw_record_id: Mapped[str | None] = mapped_column(
        ForeignKey("raw_health_records.id", ondelete="SET NULL"), nullable=True
    )
    metric: Mapped[str] = mapped_column(String(80))
    start_time: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    end_time: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    civil_date: Mapped[date | None] = mapped_column(Date, nullable=True)
    value: Mapped[float] = mapped_column(Float)
    unit: Mapped[str] = mapped_column(String(32))
    source_platform: Mapped[str | None] = mapped_column(String(80), nullable=True)
    source_device: Mapped[str | None] = mapped_column(String(160), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class MetricMinuteRollup(Base):
    __tablename__ = "metric_minute_rollups"
    __table_args__ = (
        UniqueConstraint("user_id", "metric", "bucket_start", name="uq_metric_minute_rollup"),
        Index("ix_metric_minute_rollups_user_metric_date", "user_id", "metric", "civil_date"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    metric: Mapped[str] = mapped_column(String(80))
    bucket_start: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    civil_date: Mapped[date] = mapped_column(Date)
    avg_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    min_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    max_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    sum_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    sample_count: Mapped[int] = mapped_column(Integer, default=0)
    unit: Mapped[str] = mapped_column(String(32))
    source_platform: Mapped[str | None] = mapped_column(String(80), nullable=True)
    source_device: Mapped[str | None] = mapped_column(String(160), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class MetricHourlyRollup(Base):
    __tablename__ = "metric_hourly_rollups"
    __table_args__ = (
        UniqueConstraint("user_id", "metric", "bucket_start", name="uq_metric_hourly_rollup"),
        Index("ix_metric_hourly_rollups_user_metric_date", "user_id", "metric", "civil_date"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    metric: Mapped[str] = mapped_column(String(80))
    bucket_start: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    civil_date: Mapped[date] = mapped_column(Date)
    avg_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    min_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    max_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    sum_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    sample_count: Mapped[int] = mapped_column(Integer, default=0)
    unit: Mapped[str] = mapped_column(String(32))
    source_platform: Mapped[str | None] = mapped_column(String(80), nullable=True)
    source_device: Mapped[str | None] = mapped_column(String(160), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class MetricDailyRollup(Base):
    __tablename__ = "metric_daily_rollups"
    __table_args__ = (
        UniqueConstraint("user_id", "metric", "civil_date", name="uq_metric_daily_rollup"),
        Index("ix_metric_daily_rollups_user_metric_date", "user_id", "metric", "civil_date"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    metric: Mapped[str] = mapped_column(String(80))
    civil_date: Mapped[date] = mapped_column(Date)
    avg_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    min_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    max_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    sum_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    sample_count: Mapped[int] = mapped_column(Integer, default=0)
    unit: Mapped[str] = mapped_column(String(32))
    metadata_json: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class SleepSession(Base):
    __tablename__ = "sleep_sessions"
    __table_args__ = (UniqueConstraint("raw_record_id", name="uq_sleep_session_raw_record"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    raw_record_id: Mapped[str | None] = mapped_column(
        ForeignKey("raw_health_records.id", ondelete="SET NULL"), nullable=True
    )
    start_time: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    end_time: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    civil_date: Mapped[date | None] = mapped_column(Date, nullable=True)
    minutes_asleep: Mapped[int | None] = mapped_column(Integer, nullable=True)
    minutes_awake: Mapped[int | None] = mapped_column(Integer, nullable=True)
    minutes_in_sleep_period: Mapped[int | None] = mapped_column(Integer, nullable=True)
    stages_summary: Mapped[list[dict[str, Any]]] = mapped_column(JSON, default=list)
    stages: Mapped[list[dict[str, Any]]] = mapped_column(JSON, default=list)
    is_main_sleep: Mapped[bool] = mapped_column(Boolean, default=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class Workout(Base):
    __tablename__ = "workouts"
    __table_args__ = (
        UniqueConstraint("raw_record_id", name="uq_workout_raw_record"),
        UniqueConstraint("user_id", "client_id", name="uq_workout_user_client_id"),
        Index("ix_workouts_user_status_start", "user_id", "status", "start_time"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    raw_record_id: Mapped[str | None] = mapped_column(
        ForeignKey("raw_health_records.id", ondelete="SET NULL"), nullable=True
    )
    workout_type: Mapped[str | None] = mapped_column(String(120), nullable=True)
    start_time: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    end_time: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    civil_date: Mapped[date | None] = mapped_column(Date, nullable=True)
    duration_seconds: Mapped[int | None] = mapped_column(Integer, nullable=True)
    raw_summary: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    client_id: Mapped[str | None] = mapped_column(String(36), nullable=True)
    routine_id: Mapped[str | None] = mapped_column(String(36), nullable=True, index=True)
    title: Mapped[str | None] = mapped_column(String(160), nullable=True)
    status: Mapped[str] = mapped_column(String(24), default="completed")
    origin: Mapped[str] = mapped_column(String(24), default="wearable")
    timezone: Mapped[str] = mapped_column(String(80), default="UTC")
    notes: Mapped[str | None] = mapped_column(Text, nullable=True)
    session_rpe: Mapped[float | None] = mapped_column(Float, nullable=True)
    revision: Mapped[int] = mapped_column(Integer, default=1)
    last_editor_id: Mapped[str | None] = mapped_column(String(36), nullable=True)
    is_user_edited: Mapped[bool] = mapped_column(Boolean, default=False)
    awaiting_wearable: Mapped[bool] = mapped_column(Boolean, default=False)
    completed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    deleted_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class ExerciseCatalogItem(Base):
    __tablename__ = "exercise_catalog"
    __table_args__ = (
        UniqueConstraint("source", "external_id", name="uq_exercise_catalog_source_external"),
        Index("ix_exercise_catalog_user_name", "user_id", "name"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str | None] = mapped_column(
        ForeignKey("users.id", ondelete="CASCADE"), nullable=True, index=True
    )
    external_id: Mapped[str | None] = mapped_column(String(180), nullable=True)
    source: Mapped[str] = mapped_column(String(40), default="custom")
    source_version: Mapped[str | None] = mapped_column(String(64), nullable=True)
    name: Mapped[str] = mapped_column(String(180))
    aliases: Mapped[list[str]] = mapped_column(JSON, default=list)
    instructions: Mapped[list[str]] = mapped_column(JSON, default=list)
    media: Mapped[list[dict[str, Any]]] = mapped_column(JSON, default=list)
    force: Mapped[str | None] = mapped_column(String(32), nullable=True)
    level: Mapped[str | None] = mapped_column(String(32), nullable=True)
    mechanic: Mapped[str | None] = mapped_column(String(32), nullable=True)
    equipment: Mapped[str | None] = mapped_column(String(80), nullable=True)
    category: Mapped[str | None] = mapped_column(String(80), nullable=True)
    movement_pattern: Mapped[str | None] = mapped_column(String(80), nullable=True)
    primary_muscles: Mapped[list[str]] = mapped_column(JSON, default=list)
    secondary_muscles: Mapped[list[str]] = mapped_column(JSON, default=list)
    measurement_schema: Mapped[str] = mapped_column(String(40), default="reps_load")
    is_unilateral: Mapped[bool] = mapped_column(Boolean, default=False)
    default_rest_seconds: Mapped[int | None] = mapped_column(Integer, nullable=True)
    is_curated: Mapped[bool] = mapped_column(Boolean, default=False)
    is_archived: Mapped[bool] = mapped_column(Boolean, default=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class ExerciseFavorite(Base):
    __tablename__ = "exercise_favorites"
    __table_args__ = (
        UniqueConstraint("user_id", "exercise_id", name="uq_exercise_favorite_user_exercise"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    exercise_id: Mapped[str] = mapped_column(
        ForeignKey("exercise_catalog.id", ondelete="CASCADE"), index=True
    )
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class WorkoutSource(Base):
    __tablename__ = "workout_sources"
    __table_args__ = (
        UniqueConstraint("raw_record_id", name="uq_workout_source_raw_record"),
        UniqueConstraint(
            "user_id", "provider", "source_record_id", name="uq_workout_source_identity"
        ),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    workout_id: Mapped[str] = mapped_column(
        ForeignKey("workouts.id", ondelete="CASCADE"), index=True
    )
    raw_record_id: Mapped[str | None] = mapped_column(
        ForeignKey("raw_health_records.id", ondelete="SET NULL"), nullable=True
    )
    provider: Mapped[str] = mapped_column(String(40))
    source_record_id: Mapped[str] = mapped_column(Text)
    source_platform: Mapped[str | None] = mapped_column(String(80), nullable=True)
    source_device: Mapped[str | None] = mapped_column(String(160), nullable=True)
    start_time: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    end_time: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    payload: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class WorkoutExercise(Base):
    __tablename__ = "workout_exercises"
    __table_args__ = (
        UniqueConstraint("workout_id", "order_index", name="uq_workout_exercise_order"),
        Index("ix_workout_exercises_workout_order", "workout_id", "order_index"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    workout_id: Mapped[str] = mapped_column(
        ForeignKey("workouts.id", ondelete="CASCADE"), index=True
    )
    exercise_id: Mapped[str | None] = mapped_column(
        ForeignKey("exercise_catalog.id", ondelete="SET NULL"), nullable=True, index=True
    )
    order_index: Mapped[int] = mapped_column(Integer)
    group_id: Mapped[str | None] = mapped_column(String(36), nullable=True)
    name_snapshot: Mapped[str] = mapped_column(String(180))
    measurement_schema: Mapped[str] = mapped_column(String(40))
    primary_muscles: Mapped[list[str]] = mapped_column(JSON, default=list)
    secondary_muscles: Mapped[list[str]] = mapped_column(JSON, default=list)
    rest_seconds: Mapped[int | None] = mapped_column(Integer, nullable=True)
    notes: Mapped[str | None] = mapped_column(Text, nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class WorkoutSet(Base):
    __tablename__ = "workout_sets"
    __table_args__ = (
        UniqueConstraint("workout_exercise_id", "order_index", name="uq_workout_set_order"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    workout_exercise_id: Mapped[str] = mapped_column(
        ForeignKey("workout_exercises.id", ondelete="CASCADE"), index=True
    )
    order_index: Mapped[int] = mapped_column(Integer)
    set_type: Mapped[str] = mapped_column(String(24), default="working")
    status: Mapped[str] = mapped_column(String(24), default="planned")
    drop_group_id: Mapped[str | None] = mapped_column(String(36), nullable=True)
    reps: Mapped[int | None] = mapped_column(Integer, nullable=True)
    load_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    load_unit: Mapped[str | None] = mapped_column(String(16), nullable=True)
    load_per_implement: Mapped[float | None] = mapped_column(Float, nullable=True)
    implement_count: Mapped[int | None] = mapped_column(Integer, nullable=True)
    side_count: Mapped[int | None] = mapped_column(Integer, nullable=True)
    duration_seconds: Mapped[int | None] = mapped_column(Integer, nullable=True)
    distance_meters: Mapped[float | None] = mapped_column(Float, nullable=True)
    assistance_kg: Mapped[float | None] = mapped_column(Float, nullable=True)
    added_load_kg: Mapped[float | None] = mapped_column(Float, nullable=True)
    rir: Mapped[float | None] = mapped_column(Float, nullable=True)
    notes: Mapped[str | None] = mapped_column(Text, nullable=True)
    completed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class WorkoutRoutine(Base):
    __tablename__ = "workout_routines"
    __table_args__ = (Index("ix_workout_routines_user_archived", "user_id", "is_archived"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    name: Mapped[str] = mapped_column(String(160))
    notes: Mapped[str | None] = mapped_column(Text, nullable=True)
    scheduled_weekdays: Mapped[list[int]] = mapped_column(JSON, default=list)
    is_favorite: Mapped[bool] = mapped_column(Boolean, default=False)
    is_archived: Mapped[bool] = mapped_column(Boolean, default=False)
    last_performed_at: Mapped[datetime | None] = mapped_column(
        DateTime(timezone=True), nullable=True
    )
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class RoutineExercise(Base):
    __tablename__ = "routine_exercises"
    __table_args__ = (
        UniqueConstraint("routine_id", "order_index", name="uq_routine_exercise_order"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    routine_id: Mapped[str] = mapped_column(
        ForeignKey("workout_routines.id", ondelete="CASCADE"), index=True
    )
    exercise_id: Mapped[str | None] = mapped_column(
        ForeignKey("exercise_catalog.id", ondelete="SET NULL"), nullable=True, index=True
    )
    order_index: Mapped[int] = mapped_column(Integer)
    group_id: Mapped[str | None] = mapped_column(String(36), nullable=True)
    name_snapshot: Mapped[str] = mapped_column(String(180))
    measurement_schema: Mapped[str] = mapped_column(String(40))
    target_sets: Mapped[int | None] = mapped_column(Integer, nullable=True)
    target_reps_min: Mapped[int | None] = mapped_column(Integer, nullable=True)
    target_reps_max: Mapped[int | None] = mapped_column(Integer, nullable=True)
    target_load_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    target_load_unit: Mapped[str | None] = mapped_column(String(16), nullable=True)
    target_duration_seconds: Mapped[int | None] = mapped_column(Integer, nullable=True)
    target_distance_meters: Mapped[float | None] = mapped_column(Float, nullable=True)
    target_rir: Mapped[float | None] = mapped_column(Float, nullable=True)
    rest_seconds: Mapped[int | None] = mapped_column(Integer, nullable=True)
    notes: Mapped[str | None] = mapped_column(Text, nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class WorkoutMatchRejection(Base):
    __tablename__ = "workout_match_rejections"
    __table_args__ = (
        UniqueConstraint(
            "user_id", "left_workout_id", "right_workout_id", name="uq_workout_match_rejection"
        ),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    left_workout_id: Mapped[str] = mapped_column(
        ForeignKey("workouts.id", ondelete="CASCADE")
    )
    right_workout_id: Mapped[str] = mapped_column(
        ForeignKey("workouts.id", ondelete="CASCADE")
    )
    reason: Mapped[str | None] = mapped_column(String(120), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class DailySummary(Base):
    __tablename__ = "daily_summaries"
    __table_args__ = (UniqueConstraint("user_id", "summary_date", name="uq_daily_summary_user_date"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    summary_date: Mapped[date] = mapped_column(Date, index=True)
    steps: Mapped[int | None] = mapped_column(Integer, nullable=True)
    active_calories: Mapped[float | None] = mapped_column(Float, nullable=True)
    total_calories: Mapped[float | None] = mapped_column(Float, nullable=True)
    distance_meters: Mapped[float | None] = mapped_column(Float, nullable=True)
    resting_heart_rate: Mapped[float | None] = mapped_column(Float, nullable=True)
    heart_rate_variability: Mapped[float | None] = mapped_column(Float, nullable=True)
    heart_rate_variability_type: Mapped[str | None] = mapped_column(String(16), nullable=True)
    hrv_rmssd: Mapped[float | None] = mapped_column(Float, nullable=True)
    hrv_sdnn: Mapped[float | None] = mapped_column(Float, nullable=True)
    oxygen_saturation: Mapped[float | None] = mapped_column(Float, nullable=True)
    respiratory_rate: Mapped[float | None] = mapped_column(Float, nullable=True)
    sleep_minutes: Mapped[int | None] = mapped_column(Integer, nullable=True)
    workout_count: Mapped[int] = mapped_column(Integer, default=0)
    data_quality: Mapped[str] = mapped_column(String(32), default="weak")
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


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

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    baseline_date: Mapped[date] = mapped_column(Date, index=True)
    metric: Mapped[str] = mapped_column(String(80))
    algorithm_version: Mapped[str] = mapped_column(String(40))
    window_days: Mapped[int] = mapped_column(Integer)
    valid_day_count: Mapped[int] = mapped_column(Integer, default=0)
    mean_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    median_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    spread_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    lower_bound: Mapped[float | None] = mapped_column(Float, nullable=True)
    upper_bound: Mapped[float | None] = mapped_column(Float, nullable=True)
    confidence_phase: Mapped[str] = mapped_column(String(32), default="missing")
    included_dates: Mapped[list[str]] = mapped_column(JSON, default=list)
    exclusions: Mapped[list[dict[str, Any]]] = mapped_column(JSON, default=list)
    metadata_json: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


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

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    score_date: Mapped[date] = mapped_column(Date, index=True)
    score_type: Mapped[str] = mapped_column(String(40))
    algorithm_version: Mapped[str] = mapped_column(String(40))
    value: Mapped[float | None] = mapped_column(Float, nullable=True)
    value_unit: Mapped[str] = mapped_column(String(32))
    status: Mapped[ScoreStatus] = mapped_column(
        Enum(ScoreStatus), default=ScoreStatus.missing_data
    )
    confidence_phase: Mapped[str] = mapped_column(String(32), default="missing")
    data_quality: Mapped[str] = mapped_column(String(32), default="missing")
    components: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    inputs: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    reasons: Mapped[list[dict[str, Any]]] = mapped_column(JSON, default=list)
    computed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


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

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    week_start_date: Mapped[date] = mapped_column(Date, index=True)
    algorithm_version: Mapped[str] = mapped_column(String(40))
    target_load_points: Mapped[float | None] = mapped_column(Float, nullable=True)
    chronic_load_points: Mapped[float | None] = mapped_column(Float, nullable=True)
    acute_load_points: Mapped[float | None] = mapped_column(Float, nullable=True)
    progress_load_points: Mapped[float] = mapped_column(Float, default=0.0)
    progress_ratio: Mapped[float | None] = mapped_column(Float, nullable=True)
    load_band: Mapped[str] = mapped_column(String(32), default="unknown")
    confidence_phase: Mapped[str] = mapped_column(String(32), default="missing")
    components: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    inputs: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    computed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class BehaviourAnalysisRun(Base):
    __tablename__ = "behaviour_analysis_runs"
    __table_args__ = (
        Index("ix_behaviour_analysis_runs_user_started", "user_id", "started_at"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    algorithm_version: Mapped[str] = mapped_column(String(40))
    map_version: Mapped[str] = mapped_column(String(40))
    catalogue_version: Mapped[int] = mapped_column(Integer)
    trigger: Mapped[str] = mapped_column(String(24))
    status: Mapped[str] = mapped_column(String(24), default="running")
    error_code: Mapped[str | None] = mapped_column(String(80), nullable=True)
    window_start: Mapped[date] = mapped_column(Date)
    window_end: Mapped[date] = mapped_column(Date)
    tracking_day: Mapped[int] = mapped_column(Integer, default=0)
    checkpoint_day: Mapped[int | None] = mapped_column(Integer, nullable=True)
    analysis_revision: Mapped[int] = mapped_column(Integer, default=0)
    settings: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    started_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    completed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)


class BehaviourAnalysisResult(Base):
    __tablename__ = "behaviour_analysis_results"
    __table_args__ = (
        Index("ix_behaviour_analysis_results_run", "run_id"),
        Index("ix_behaviour_analysis_results_user_pair", "user_id", "pair_id"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    run_id: Mapped[str] = mapped_column(ForeignKey("behaviour_analysis_runs.id", ondelete="CASCADE"))
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    pair_id: Mapped[str] = mapped_column(String(120))
    input_id: Mapped[str] = mapped_column(String(80))
    outcome_id: Mapped[str] = mapped_column(String(80))
    lag_days: Mapped[int] = mapped_column(Integer)
    tier: Mapped[str] = mapped_column(String(24))
    stratum: Mapped[str] = mapped_column(String(24), default="all")
    stage: Mapped[str] = mapped_column(String(32))
    suppression_reason: Mapped[str | None] = mapped_column(String(80), nullable=True)
    held_reason: Mapped[str | None] = mapped_column(String(80), nullable=True)
    coding: Mapped[str] = mapped_column(String(24))
    exposed_days: Mapped[int] = mapped_column(Integer, default=0)
    comparison_days: Mapped[int] = mapped_column(Integer, default=0)
    estimates: Mapped[list[dict[str, Any]]] = mapped_column(JSON, default=list)
    p_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    q_value: Mapped[float | None] = mapped_column(Float, nullable=True)
    checks: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    labels: Mapped[list[str]] = mapped_column(JSON, default=list)
    included_dates: Mapped[list[str]] = mapped_column(JSON, default=list)
    excluded_days: Mapped[list[dict[str, Any]]] = mapped_column(JSON, default=list)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class BehaviourPatternView(Base):
    __tablename__ = "behaviour_pattern_views"
    __table_args__ = (
        UniqueConstraint("user_id", "pair_id", "stratum", name="uq_behaviour_pattern_views_pair"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    pair_id: Mapped[str] = mapped_column(String(120))
    stratum: Mapped[str] = mapped_column(String(24), default="all")
    stage_when_seen: Mapped[str] = mapped_column(String(32))
    checkpoint_day: Mapped[int | None] = mapped_column(Integer, nullable=True)
    first_seen_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


class BehaviourExperiment(Base):
    __tablename__ = "behaviour_experiments"
    __table_args__ = (
        Index("ix_behaviour_experiments_user_started", "user_id", "started_at"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"))
    behaviour_id: Mapped[str] = mapped_column(String(40))
    input_id: Mapped[str] = mapped_column(String(80))
    pair_id: Mapped[str] = mapped_column(String(120))
    outcome_id: Mapped[str] = mapped_column(String(80))
    stratum: Mapped[str] = mapped_column(String(24), default="all")
    status: Mapped[str] = mapped_column(String(24), default="active")
    start_date: Mapped[date] = mapped_column(Date)
    end_date: Mapped[date] = mapped_column(Date)
    started_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)
    stopped_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    completed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)


class DailyContext(Base):
    __tablename__ = "daily_contexts"
    __table_args__ = (
        Index("ix_daily_contexts_user_date_type", "user_id", "context_date", "context_type"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"), index=True)
    context_date: Mapped[date] = mapped_column(Date, index=True)
    context_type: Mapped[str] = mapped_column(String(80))
    source: Mapped[str] = mapped_column(String(32), default="manual")
    severity: Mapped[str | None] = mapped_column(String(32), nullable=True)
    value: Mapped[dict[str, Any]] = mapped_column(JSON, default=dict)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)

class SyncCursor(Base):
    __tablename__ = "sync_cursors"
    __table_args__ = (UniqueConstraint("connection_id", "data_type", name="uq_sync_cursor"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    connection_id: Mapped[str] = mapped_column(
        ForeignKey("health_connections.id", ondelete="CASCADE"), index=True
    )
    data_type: Mapped[str] = mapped_column(String(80))
    last_successful_start: Mapped[date | None] = mapped_column(Date, nullable=True)
    last_successful_end: Mapped[date | None] = mapped_column(Date, nullable=True)
    last_successful_start_at: Mapped[datetime | None] = mapped_column(
        DateTime(timezone=True), nullable=True
    )
    last_successful_end_at: Mapped[datetime | None] = mapped_column(
        DateTime(timezone=True), nullable=True
    )
    status: Mapped[SyncStatus] = mapped_column(Enum(SyncStatus), default=SyncStatus.pending)
    last_page_token: Mapped[str | None] = mapped_column(Text, nullable=True)
    last_error: Mapped[str | None] = mapped_column(Text, nullable=True)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class DeviceSyncProgress(Base):
    __tablename__ = "device_sync_progress"
    __table_args__ = (
        UniqueConstraint("connection_id", "data_type", "phase", name="uq_device_sync_progress"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    connection_id: Mapped[str] = mapped_column(
        ForeignKey("health_connections.id", ondelete="CASCADE"), index=True
    )
    data_type: Mapped[str] = mapped_column(String(80))
    phase: Mapped[str] = mapped_column(String(16))
    range_start: Mapped[date | None] = mapped_column(Date, nullable=True)
    range_end: Mapped[date | None] = mapped_column(Date, nullable=True)
    anchor: Mapped[str | None] = mapped_column(Text, nullable=True)
    status: Mapped[SyncStatus] = mapped_column(Enum(SyncStatus), default=SyncStatus.running)
    samples_received: Mapped[int] = mapped_column(Integer, default=0)
    deletions_received: Mapped[int] = mapped_column(Integer, default=0)
    pending_rebuild_start: Mapped[date | None] = mapped_column(Date, nullable=True)
    pending_rebuild_end: Mapped[date | None] = mapped_column(Date, nullable=True)
    completed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )


class DeletedDeviceRecord(Base):
    __tablename__ = "deleted_device_records"
    __table_args__ = (
        UniqueConstraint("connection_id", "source_record_id", name="uq_deleted_device_record"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    connection_id: Mapped[str] = mapped_column(
        ForeignKey("health_connections.id", ondelete="CASCADE"), index=True
    )
    source_record_id: Mapped[str] = mapped_column(String(64))
    deleted_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=utcnow)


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

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    connection_id: Mapped[str] = mapped_column(
        ForeignKey("health_connections.id", ondelete="CASCADE"), index=True
    )
    data_type: Mapped[str] = mapped_column(String(80))
    range_start: Mapped[date] = mapped_column(Date)
    range_end: Mapped[date] = mapped_column(Date)
    last_successful_start: Mapped[date | None] = mapped_column(Date, nullable=True)
    last_successful_end: Mapped[date | None] = mapped_column(Date, nullable=True)
    last_successful_start_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    last_successful_end_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    last_page_token: Mapped[str | None] = mapped_column(Text, nullable=True)
    status: Mapped[SyncStatus] = mapped_column(Enum(SyncStatus), default=SyncStatus.pending)
    last_error: Mapped[str | None] = mapped_column(Text, nullable=True)
    completed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True), nullable=True)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), default=utcnow, onupdate=utcnow
    )
