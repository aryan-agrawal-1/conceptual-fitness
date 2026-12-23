from __future__ import annotations

from fastapi import HTTPException, Request

from app.api.deps import DbSession, bearer_token_from_request
from app.models import AppSession, User
from app.services.app_auth import AppAuthError, authenticate_access_token_with_session
from app.services.sensitive_actions import SensitiveActionError, consume_sensitive_action_grant


def authenticated_session(request: Request, session: DbSession) -> tuple[User, AppSession]:
    try:
        return authenticate_access_token_with_session(session, bearer_token_from_request(request))
    except AppAuthError as exc:
        raise HTTPException(status_code=401, detail="Invalid or expired token") from exc


def consume_reauthentication(
    request: Request,
    session: DbSession,
    user: User,
    *,
    purpose: str,
    grant: str,
    device_id: str,
) -> None:
    try:
        authenticated_user, app_session = authenticate_access_token_with_session(
            session, bearer_token_from_request(request)
        )
        if authenticated_user.id != user.id:
            raise AppAuthError("Invalid or expired token")
        consume_sensitive_action_grant(
            session,
            token=grant,
            purpose=purpose,
            user_id=user.id,
            device_id=device_id,
            session_id=app_session.id,
        )
    except (AppAuthError, SensitiveActionError) as exc:
        raise HTTPException(status_code=403, detail="Reauthentication is required") from exc
