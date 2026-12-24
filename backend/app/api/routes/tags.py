from __future__ import annotations

from datetime import date as date_type, datetime
from typing import Any

from fastapi import APIRouter, HTTPException, Query, status
from pydantic import BaseModel, Field
from sqlalchemy import select

from app.api.deps import CurrentUser, DbSession
from app.api.routes.text_fields import required_text
from app.models import DailyContext
from app.services.scores import rebuild_after_health_edit


router = APIRouter(prefix="/tags", tags=["tags"])

DEFAULT_TAG_TYPES = {
    "alcohol",
    "caffeine",
    "illness",
    "soreness",
    "stress",
    "travel",
    "poor_sleep",
    "late_meal",
    "unusual_workout",
}


class TagPayload(BaseModel):
    id: str
    date: date_type
    type: str
    source: str
    severity: str | None
    value: dict[str, Any]
    created_at: datetime


class TagCreate(BaseModel):
    date: date_type
    type: str = Field(..., min_length=1, max_length=80)
    severity: str | None = Field(default=None, max_length=32)
    value: dict[str, Any] = Field(default_factory=dict)


class TagUpdate(BaseModel):
    date: date_type | None = None
    type: str | None = Field(default=None, min_length=1, max_length=80)
    severity: str | None = Field(default=None, max_length=32)
    value: dict[str, Any] | None = None

@router.get("/types")
def tag_types() -> dict[str, list[str]]:
    return {"types": sorted(DEFAULT_TAG_TYPES)}

@router.get("", response_model=list[TagPayload])
def list_tags(
    session: DbSession,
    user: CurrentUser,
    start: date_type | None = Query(default=None),
    end: date_type | None = Query(default=None),
    type: str | None = Query(default=None),
) -> list[TagPayload]:
    statement = select(DailyContext).where(DailyContext.user_id == user.id)
    if start is not None:
        statement = statement.where(DailyContext.context_date >= start)
    if end is not None:
        statement = statement.where(DailyContext.context_date <= end)
    if type is not None:
        statement = statement.where(DailyContext.context_type == required_text(type))
    tags = session.scalars(
        statement.order_by(DailyContext.context_date.desc(), DailyContext.created_at.desc())
    ).all()
    return [_tag_payload(tag) for tag in tags]


@router.post("", response_model=TagPayload, status_code=status.HTTP_201_CREATED)
def create_tag(payload: TagCreate, session: DbSession, user: CurrentUser) -> TagPayload:
    tag = DailyContext(
        user_id=user.id,
        context_date=payload.date,
        context_type=required_text(payload.type),
        source="manual",
        severity=_optional_text(payload.severity),
        value=payload.value,
    )
    session.add(tag)
    rebuild_after_health_edit(session, user_id=user.id, days={tag.context_date})
    session.commit()
    session.refresh(tag)
    return _tag_payload(tag)


@router.patch("/{tag_id}", response_model=TagPayload)
def update_tag(
    tag_id: str,
    payload: TagUpdate,
    session: DbSession,
    user: CurrentUser,
) -> TagPayload:
    tag = _get_user_tag(session, user.id, tag_id)
    changed_days = {tag.context_date}
    updates = payload.model_dump(exclude_unset=True)
    if "date" in updates:
        tag.context_date = updates["date"]
    if "type" in updates:
        tag.context_type = required_text(updates["type"])
    if "severity" in updates:
        tag.severity = _optional_text(updates["severity"])
    if "value" in updates:
        tag.value = updates["value"] or {}
    session.add(tag)
    rebuild_after_health_edit(session, user_id=user.id, days=changed_days | {tag.context_date})
    session.commit()
    session.refresh(tag)
    return _tag_payload(tag)


@router.delete("/{tag_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_tag(tag_id: str, session: DbSession, user: CurrentUser) -> None:
    tag = _get_user_tag(session, user.id, tag_id)
    session.delete(tag)
    rebuild_after_health_edit(session, user_id=user.id, days={tag.context_date})
    session.commit()


def _get_user_tag(session: DbSession, user_id: str, tag_id: str) -> DailyContext:
    tag = session.get(DailyContext, tag_id)
    if tag is None or tag.user_id != user_id:
        raise HTTPException(status_code=404, detail="Tag not found")
    return tag


def _tag_payload(tag: DailyContext) -> TagPayload:
    return TagPayload(
        id=tag.id,
        date=tag.context_date,
        type=tag.context_type,
        source=tag.source,
        severity=tag.severity,
        value=tag.value,
        created_at=tag.created_at,
    )


def _optional_text(value: str | None) -> str | None:
    return None if value is None else required_text(value)
