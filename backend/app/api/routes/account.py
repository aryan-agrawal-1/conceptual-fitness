from __future__ import annotations

import logging
from datetime import datetime
from typing import Literal

from fastapi import APIRouter, HTTPException, Request
from pydantic import BaseModel, Field
from sqlalchemy import select

from app.api.deps import CurrentUser, DbSession
from app.api.routes.auth import TokenResponse
from app.api.routes.session_auth import consume_reauthentication
from app.core.security import token_digest
from app.models import User
from app.services.account_deletion import schedule_account_deletion
from app.services.account_recovery import AccountRecoveryError, recover_account
from app.services.app_auth import AppAuthError, create_session_for_device
from app.services.rate_limit import CONNECTION_MUTATION_LIMIT, client_ip, enforce_rate_limit
from app.services.sensitive_actions import SensitiveActionError, consume_recovery_challenge


logger = logging.getLogger(__name__)
router = APIRouter(prefix="/account/deletion", tags=["account"])


class DeletionStatus(BaseModel):
    scheduled_for: datetime | None


class ScheduleDeletionRequest(BaseModel):
    confirmation: Literal["DELETE"]
    sensitive_action_grant: str = Field(min_length=1)
    device_id: str = Field(min_length=16)


class RecoverDeletionRequest(BaseModel):
    sensitive_action_grant: str = Field(min_length=1)
    device_id: str = Field(min_length=16)
    signature: str = Field(min_length=1)


@router.post("", response_model=DeletionStatus)
def schedule_deletion(
    payload: ScheduleDeletionRequest,
    request: Request,
    session: DbSession,
    user: CurrentUser,
) -> DeletionStatus:
    enforce_rate_limit(request, CONNECTION_MUTATION_LIMIT, user.id)
    consume_reauthentication(
        request,
        session,
        user,
        purpose="delete_account",
        grant=payload.sensitive_action_grant,
        device_id=payload.device_id,
    )

    schedule_account_deletion(session, user)
    logger.info("Account deletion scheduled user=%s", token_digest(user.id)[:12])
    return DeletionStatus(scheduled_for=user.deletion_scheduled_for)


@router.post("/recover", response_model=TokenResponse)
def recover_deletion(
    payload: RecoverDeletionRequest,
    request: Request,
    session: DbSession,
) -> TokenResponse:
    enforce_rate_limit(request, CONNECTION_MUTATION_LIMIT, client_ip(request), payload.device_id)
    try:
        grant = consume_recovery_challenge(
            session,
            challenge=payload.sensitive_action_grant,
            signature=payload.signature,
            device_id=payload.device_id,
        )
        user = session.scalar(select(User).where(User.id == grant.user_id).with_for_update())
        if user is None:
            raise AccountRecoveryError("Account was not found")
        recover_account(session, user)
        token_pair = create_session_for_device(
            session,
            user_id=user.id,
            device_id=payload.device_id,
            device_public_key=grant.device_public_key,
            user_agent=request.headers.get("user-agent"),
        )
    except (AccountRecoveryError, AppAuthError, SensitiveActionError) as exc:
        raise HTTPException(status_code=403, detail="Account recovery is unavailable") from exc

    logger.info("Account deletion recovered user=%s", token_digest(user.id)[:12])
    return TokenResponse.model_validate(token_pair, from_attributes=True)
