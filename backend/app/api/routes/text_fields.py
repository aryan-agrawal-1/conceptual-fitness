from __future__ import annotations

from fastapi import HTTPException


def required_text(value: str) -> str:
    cleaned = value.strip()
    if not cleaned:
        raise HTTPException(status_code=422, detail="String fields cannot be blank")
    return cleaned


def blank_as_none(value: str | None) -> str | None:
    return (value or "").strip() or None
