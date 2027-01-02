from __future__ import annotations

import logging

from sqlalchemy import update
from sqlalchemy.orm import Session

from app.core.security import decrypt_secret, utcnow
from app.google_health.client import GoogleHealthAPIError, GoogleHealthClient
from app.models import ConnectionStatus, HealthConnection

logger = logging.getLogger(__name__)

GOOGLE_ACCESS_ENDED = "google_access_ended"


class GoogleAccessEndedError(RuntimeError):
    """Google refuses the saved access for good, so only the person can allow it again."""


async def google_access_token(
    session: Session, account: HealthConnection, client: GoogleHealthClient
) -> str:
    used_token = account.encrypted_refresh_token
    try:
        payload = await client.refresh_access_token(decrypt_secret(used_token))
    except GoogleHealthAPIError as exc:
        if exc.code != "invalid_grant":
            raise
        logger.warning("Google access ended connection=%s reason=%s", account.id, exc.code)
        # Access may have been allowed again while Google was refusing the old token.
        session.execute(
            update(HealthConnection).where(
                HealthConnection.id == account.id,
                HealthConnection.encrypted_refresh_token == used_token,
                HealthConnection.status == ConnectionStatus.connected,
            ).values(status=ConnectionStatus.errored, last_error=GOOGLE_ACCESS_ENDED)
        )
        session.commit()
        raise GoogleAccessEndedError("Google access has ended") from exc
    account.last_token_refresh_at = utcnow()
    return payload["access_token"]
