from __future__ import annotations

from dataclasses import dataclass
from datetime import timedelta

from sqlalchemy import select, update
from sqlalchemy.orm import Session, contains_eager

from app.core.config import get_settings
from app.core.security import generate_app_token, token_digest, utcnow, verify_token_digest
from app.models import AppAccessToken, AppAuthCode, AppRefreshToken, AppSession, User
from app.services.device_keys import DeviceKeyError, auth_code_transcript, verify_signature


LAST_USED_RESOLUTION = timedelta(minutes=1)


class AppAuthError(RuntimeError):
    pass


@dataclass(frozen=True)
class TokenPair:
    access_token: str
    refresh_token: str
    token_type: str
    expires_in: int
    session_id: str


def device_id_digest(device_id: str) -> str:
    return token_digest(device_id)


def create_app_auth_code(
    session: Session,
    *,
    user_id: str,
    device_id_hash: str,
    device_public_key: str | None = None,
    source_session_id: str | None = None,
) -> str:
    settings = get_settings()
    code = generate_app_token()
    app_code = AppAuthCode(
        user_id=user_id,
        code_hash=token_digest(code),
        device_id_hash=device_id_hash,
        device_public_key=device_public_key,
        source_session_id=source_session_id,
        expires_at=utcnow() + timedelta(minutes=settings.app_auth_code_ttl_minutes),
    )
    session.add(app_code)
    session.commit()
    return code


def exchange_auth_code(
    session: Session,
    *,
    code: str,
    device_id: str,
    signature: str | None = None,
    user_agent: str | None = None,
) -> TokenPair:
    app_code = _get_auth_code(session, code)
    now = utcnow()
    if (
        app_code is None
        or app_code.consumed_at is not None
        or _aware(app_code.expires_at) < now
        or not verify_token_digest(device_id, app_code.device_id_hash)
    ):
        raise AppAuthError("Invalid or expired authorization code")
    if app_code.device_public_key:
        if not signature:
            raise AppAuthError("Invalid or expired authorization code")
        try:
            verify_signature(
                app_code.device_public_key,
                signature,
                auth_code_transcript(code, device_id),
            )
        except DeviceKeyError as exc:
            raise AppAuthError("Invalid or expired authorization code") from exc
    user = session.get(User, app_code.user_id, with_for_update=True, populate_existing=True)
    if user is None or user.deletion_scheduled_for is not None:
        raise AppAuthError("Invalid or expired authorization code")

    consumed = session.execute(
        update(AppAuthCode)
        .where(AppAuthCode.id == app_code.id, AppAuthCode.consumed_at.is_(None))
        .values(consumed_at=now)
    )
    if consumed.rowcount != 1:
        session.rollback()
        raise AppAuthError("Invalid or expired authorization code")
    app_session = AppSession(
        user_id=app_code.user_id,
        device_id_hash=app_code.device_id_hash,
        device_public_key=app_code.device_public_key,
        expires_at=now + timedelta(days=get_settings().refresh_token_ttl_days),
        last_used_at=now,
        user_agent=(user_agent or "")[:256] or None,
    )
    session.add(app_session)
    session.flush()
    token_pair = _issue_token_pair(session, app_session)
    if app_code.source_session_id:
        source_session = session.get(AppSession, app_code.source_session_id)
        if (
            source_session is None
            or source_session.user_id != app_code.user_id
            or source_session.device_public_key is not None
            or source_session.revoked_at is not None
        ):
            session.rollback()
            raise AppAuthError("Invalid or expired authorization code")
        revoke_session(session, source_session)
    session.commit()
    return token_pair


def refresh_tokens(
    session: Session,
    *,
    refresh_token: str,
    device_id: str,
) -> TokenPair:
    token = _get_refresh_token(session, refresh_token)
    if token is None:
        raise AppAuthError("Invalid or expired token")

    app_session = session.get(AppSession, token.session_id)
    user = session.get(User, token.user_id)
    now = utcnow()
    compromised = (
        token.used_at is not None
        or token.revoked_at is not None
        or app_session is None
        or user is None
        or user.deletion_scheduled_for is not None
        or app_session.revoked_at is not None
        or _aware(token.expires_at) < now
        or (app_session is not None and _aware(app_session.expires_at) < now)
        or (app_session is not None and not verify_token_digest(device_id, app_session.device_id_hash))
    )
    if compromised:
        if app_session is not None:
            revoke_session(session, app_session)
            session.commit()
        raise AppAuthError("Invalid or expired token")

    token.used_at = now
    token.revoked_at = now
    app_session.last_used_at = now
    session.add(token)
    session.add(app_session)
    token_pair = _issue_token_pair(session, app_session)
    session.commit()
    return token_pair


def authenticate_access_token(session: Session, raw_token: str) -> User:
    user, app_session = authenticate_access_token_with_session(session, raw_token)
    del app_session
    return user


def authenticate_access_token_with_session(
    session: Session,
    raw_token: str,
) -> tuple[User, AppSession]:
    credentials = session.execute(
        select(AppAccessToken.revoked_at, AppAccessToken.expires_at, AppSession, User)
        .join(AppSession, AppSession.id == AppAccessToken.session_id)
        .join(User, User.id == AppAccessToken.user_id)
        .outerjoin(User.profile)
        .options(contains_eager(User.profile))
        .where(AppAccessToken.token_hash == token_digest(raw_token))
        .execution_options(populate_existing=True)
    ).one_or_none()
    now = utcnow()
    if credentials is None:
        raise AppAuthError("Invalid or expired token")
    token_revoked_at, token_expires_at, app_session, user = credentials
    if token_revoked_at is not None or _aware(token_expires_at) < now:
        raise AppAuthError("Invalid or expired token")
    if app_session.revoked_at is not None or _aware(app_session.expires_at) < now:
        raise AppAuthError("Invalid or expired token")
    if user.deletion_scheduled_for is not None:
        raise AppAuthError("Invalid or expired token")
    if app_session.last_used_at is None or now - _aware(app_session.last_used_at) >= LAST_USED_RESOLUTION:
        app_session.last_used_at = now
        session.add(app_session)
        session.commit()
    return user, app_session


def revoke_with_refresh_token(session: Session, *, refresh_token: str, device_id: str | None = None) -> None:
    token = _get_refresh_token(session, refresh_token)
    if token is None:
        return
    app_session = session.get(AppSession, token.session_id)
    if app_session is None:
        return
    if device_id and not verify_token_digest(device_id, app_session.device_id_hash):
        return
    revoke_session(session, app_session)
    session.commit()


def revoke_with_access_token(session: Session, *, access_token: str) -> None:
    token = session.scalar(
        select(AppAccessToken).where(AppAccessToken.token_hash == token_digest(access_token))
    )
    if token is None:
        return
    app_session = session.get(AppSession, token.session_id)
    if app_session is not None:
        revoke_session(session, app_session)
        session.commit()


def revoke_session(session: Session, app_session: AppSession) -> None:
    now = utcnow()
    app_session.revoked_at = app_session.revoked_at or now
    session.add(app_session)
    session.execute(
        update(AppAccessToken)
        .where(AppAccessToken.session_id == app_session.id, AppAccessToken.revoked_at.is_(None))
        .values(revoked_at=now)
    )
    session.execute(
        update(AppRefreshToken)
        .where(AppRefreshToken.session_id == app_session.id, AppRefreshToken.revoked_at.is_(None))
        .values(revoked_at=now)
    )


def create_session_for_device(
    session: Session,
    *,
    user_id: str,
    device_id: str,
    device_public_key: str | None = None,
    user_agent: str | None = None,
) -> TokenPair:
    user = session.get(User, user_id, with_for_update=True, populate_existing=True)
    if user is None or user.deletion_scheduled_for is not None:
        raise AppAuthError("Account is unavailable")
    now = utcnow()
    app_session = AppSession(
        user_id=user_id,
        device_id_hash=device_id_digest(device_id),
        device_public_key=device_public_key,
        expires_at=now + timedelta(days=get_settings().refresh_token_ttl_days),
        last_used_at=now,
        user_agent=(user_agent or "")[:256] or None,
    )
    session.add(app_session)
    session.flush()
    token_pair = _issue_token_pair(session, app_session)
    session.commit()
    return token_pair


def _issue_token_pair(session: Session, app_session: AppSession) -> TokenPair:
    settings = get_settings()
    access_token = generate_app_token()
    refresh_token = generate_app_token()
    access_expires_at = utcnow() + timedelta(minutes=settings.access_token_ttl_minutes)
    refresh_expires_at = min(
        _aware(app_session.expires_at),
        utcnow() + timedelta(days=settings.refresh_token_ttl_days),
    )
    access = AppAccessToken(
        session_id=app_session.id,
        user_id=app_session.user_id,
        token_hash=token_digest(access_token),
        expires_at=access_expires_at,
    )
    refresh = AppRefreshToken(
        session_id=app_session.id,
        user_id=app_session.user_id,
        token_hash=token_digest(refresh_token),
        expires_at=refresh_expires_at,
    )
    session.add(access)
    session.add(refresh)
    session.flush()
    return TokenPair(
        access_token=access_token,
        refresh_token=refresh_token,
        token_type="bearer",
        expires_in=settings.access_token_ttl_minutes * 60,
        session_id=app_session.id,
    )


def _get_auth_code(session: Session, code: str) -> AppAuthCode | None:
    return session.scalar(select(AppAuthCode).where(AppAuthCode.code_hash == token_digest(code)))


def _get_refresh_token(session: Session, refresh_token: str) -> AppRefreshToken | None:
    return session.scalar(
        select(AppRefreshToken).where(AppRefreshToken.token_hash == token_digest(refresh_token))
    )


def _aware(value):
    if value.tzinfo is None:
        return value.replace(tzinfo=utcnow().tzinfo)
    return value
