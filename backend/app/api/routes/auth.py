from __future__ import annotations

from datetime import datetime
import logging
from typing import Literal
from urllib.parse import urlencode

from fastapi import APIRouter, Body, HTTPException, Query, Request, Response
from fastapi.responses import RedirectResponse
from pydantic import BaseModel, Field
from sqlalchemy import select

from app.api.deps import CurrentUser, DbSession, bearer_token_from_request
from app.api.routes.session_auth import authenticated_session
from app.api.routes.text_fields import blank_as_none, required_text
from app.apple.client import AppleAuthError
from app.core.config import NUTRITION_SCOPE, get_settings
from app.core.security import utcnow
from app.google_health.client import GoogleHealthAPIError, GoogleHealthClient
from app.models import ConnectionStatus, HealthConnection, SignInIdentity, User
from app.services.apple_sign_in import (
    complete_apple_sign_in,
    create_apple_nonce,
    handle_apple_notification,
)
from app.services.health_dates import get_or_create_profile
from app.services.app_auth import (
    AppAuthError,
    TokenPair,
    create_app_auth_code,
    exchange_auth_code,
    refresh_tokens,
    revoke_with_access_token,
    revoke_with_refresh_token,
)
from app.services.device_keys import DeviceKeyError
from app.services.oauth import (
    CONNECT_HEALTH,
    GOOGLE_HEALTH_PROVIDER,
    SIGN_IN,
    OAuthConfigurationError,
    OAuthStateError,
    SignInCompletion,
    complete_google_oauth,
    create_authorization_url,
    latest_health_connection,
    revoke_replaced_tokens,
)
from app.services.rate_limit import (
    AUTH_EXCHANGE_LIMIT,
    AUTH_LOGOUT_LIMIT,
    AUTH_REFRESH_LIMIT,
    AUTH_START_LIMIT,
    CONNECTION_MUTATION_LIMIT,
    client_ip,
    enforce_rate_limit,
)
from app.services.sensitive_actions import (
    SensitiveActionError,
    authorize_sensitive_action_challenge,
    create_sensitive_action_challenge,
)
from app.services.nutrition_saving import (
    NutritionSavingStatus,
    lacks_write_permission,
    nutrition_saving_status,
)
from app.tasks.nutrition_saving import enqueue_nutrition_saving
from app.tasks.sync import enqueue_initial_backfill


router = APIRouter(prefix="/auth", tags=["auth"])
logger = logging.getLogger(__name__)


def sensitive_oauth_failure_reason(exc: Exception) -> str:
    if isinstance(exc, (GoogleHealthAPIError, AppleAuthError)):
        return f"provider_http_{exc.status_code}" if exc.status_code else "provider_request_failed"
    return {
        "Apple configuration is incomplete": "apple_not_configured",
        "Apple identity token nonce does not match": "nonce_mismatch",
        "Apple did not return tokens": "missing_apple_tokens",
        "Apple identity evidence does not match": "identity_mismatch",
        "OAuth state is bound to another device": "device_mismatch",
        "Google did not return authentication evidence": "missing_id_token",
        "Google authentication evidence is invalid": "invalid_id_token_claims",
        "Sensitive action requires an existing account": "account_not_found",
        "Authenticated account does not match the app session": "account_mismatch",
        "Pending-deletion accounts cannot authenticate": "account_pending_deletion",
        "Account is not pending deletion": "account_not_pending_deletion",
        "Account was not found": "account_not_found",
        "Health account is connected to another user": "health_account_in_use",
        "Google account is another account's data source": "google_account_in_use",
        "Google account signs in to another account": "google_account_in_use",
    }.get(str(exc).split(":")[0], "oauth_state_or_configuration")


class TokenExchangeRequest(BaseModel):
    code: str
    device_id: str
    signature: str | None = Field(default=None, max_length=256)


class TokenRefreshRequest(BaseModel):
    refresh_token: str
    device_id: str


class LogoutRequest(BaseModel):
    refresh_token: str | None = None
    device_id: str | None = None


class TokenResponse(BaseModel):
    access_token: str
    refresh_token: str
    token_type: str
    expires_in: int


class DeviceChallengeRequest(BaseModel):
    purpose: Literal["export", "delete_account"]


class DeviceChallengeResponse(BaseModel):
    challenge: str
    session_id: str


class DeviceAuthorizeRequest(DeviceChallengeRequest):
    challenge: str = Field(min_length=1, max_length=128)
    signature: str = Field(min_length=1, max_length=256)


class DeviceAuthorizeResponse(BaseModel):
    sensitive_action_grant: str


class UserPayload(BaseModel):
    id: str
    sign_in_provider: str | None
    email: str | None
    first_name: str | None
    last_name: str | None


class UserUpdate(BaseModel):
    first_name: str = Field(min_length=1, max_length=80)
    last_name: str | None = Field(default=None, max_length=80)


class HealthConnectionStatus(BaseModel):
    provider: str | None
    status: str
    connected_at: datetime | None
    last_sync_at: datetime | None
    nutrition_granted: bool | None = None


class MeProfileStatus(BaseModel):
    onboarding_completed_at: datetime | None
    weather_enabled: bool


class MeResponse(BaseModel):
    user: UserPayload
    health_connection: HealthConnectionStatus
    profile: MeProfileStatus


class AppleNonceResponse(BaseModel):
    nonce: str


class AppleCompletionRequest(BaseModel):
    nonce: str = Field(min_length=1, max_length=128)
    identity_token: str = Field(min_length=1, max_length=8192)
    authorization_code: str = Field(min_length=1, max_length=1024)
    device_id: str = Field(min_length=16)
    first_name: str | None = Field(default=None, max_length=200)
    last_name: str | None = Field(default=None, max_length=200)


class AppleCompletionResponse(BaseModel):
    status: Literal["signed_in", "authorized"]
    code: str | None = None
    grant: str | None = None
    purpose: str | None = None


class AppleNotificationRequest(BaseModel):
    payload: str = Field(min_length=1, max_length=16384)


@router.get("/google/start-url")
def start_google_oauth_url(
    request: Request,
    session: DbSession,
    device_id: str = Query(..., min_length=16),
    device_public_key: str | None = Query(default=None, max_length=128),
) -> dict[str, str]:
    enforce_rate_limit(request, AUTH_START_LIMIT, client_ip(request), device_id)
    url = _authorization_url(
        session,
        device_id=device_id,
        device_public_key=device_public_key,
    )
    return {"authorization_url": url}


@router.get("/google/sensitive-start-url")
def start_sensitive_google_oauth_url(
    request: Request,
    session: DbSession,
    device_id: str = Query(..., min_length=16),
    purpose: Literal["enroll_device", "recover_deletion"] = Query(...),
    device_public_key: str = Query(..., max_length=128),
) -> dict[str, str]:
    enforce_rate_limit(request, AUTH_START_LIMIT, client_ip(request), device_id)
    user_id, source_session_id = enrolling_session(request, session, purpose)
    url = _authorization_url(
        session,
        device_id=device_id,
        user_id=user_id,
        purpose=purpose,
        device_public_key=device_public_key,
        source_session_id=source_session_id,
    )
    return {"authorization_url": url}


@router.get("/google/callback")
async def google_oauth_callback(
    session: DbSession,
    code: str | None = Query(default=None),
    state: str | None = Query(default=None),
    error: str | None = Query(default=None),
) -> RedirectResponse:
    if error:
        return _deep_link_redirect(status="error", reason="oauth_error")
    if not code or not state:
        raise HTTPException(status_code=400, detail="Missing OAuth code or state")
    try:
        completion = await complete_google_oauth(session, code=code, state=state)
        if completion.purpose == CONNECT_HEALTH:
            queued = enqueue_initial_backfill(completion.connection_id)
            enqueue_nutrition_saving(session, completion.user_id)
            return _deep_link_redirect(status="health_connected_queued" if queued else "health_connected")
        outcome = _sign_in_outcome(session, completion)
    except (OAuthConfigurationError, OAuthStateError, GoogleHealthAPIError) as exc:
        reason = sensitive_oauth_failure_reason(exc)
        logger.warning("Google OAuth failed reason=%s", reason)
        is_account_in_use = reason.endswith("_account_in_use")
        return _deep_link_redirect(status="error", reason=reason if is_account_in_use else "oauth_failed")

    return _deep_link_redirect(**outcome)


@router.get("/apple/start", response_model=AppleNonceResponse)
def start_apple_sign_in(
    request: Request,
    session: DbSession,
    device_id: str = Query(..., min_length=16),
    purpose: Literal["sign_in", "enroll_device", "recover_deletion"] = Query(default=SIGN_IN),
    device_public_key: str | None = Query(default=None, max_length=128),
) -> AppleNonceResponse:
    enforce_rate_limit(request, AUTH_START_LIMIT, client_ip(request), device_id)
    user_id, source_session_id = enrolling_session(request, session, purpose)
    try:
        nonce = create_apple_nonce(
            session,
            device_id=device_id,
            purpose=purpose,
            user_id=user_id,
            device_public_key=device_public_key,
            source_session_id=source_session_id,
        )
    except (OAuthConfigurationError, DeviceKeyError) as exc:
        logger.warning("Apple sign-in start failed reason=%s", sensitive_oauth_failure_reason(exc))
        raise HTTPException(status_code=500, detail="Apple sign-in configuration is incomplete") from exc
    return AppleNonceResponse(nonce=nonce)


@router.post("/apple/complete", response_model=AppleCompletionResponse)
async def complete_apple(
    request: Request,
    payload: AppleCompletionRequest,
    session: DbSession,
) -> AppleCompletionResponse:
    enforce_rate_limit(request, AUTH_EXCHANGE_LIMIT, client_ip(request), payload.device_id)
    try:
        completion = await complete_apple_sign_in(
            session,
            nonce=payload.nonce,
            identity_token=payload.identity_token,
            authorization_code=payload.authorization_code,
            device_id=payload.device_id,
            first_name=payload.first_name,
            last_name=payload.last_name,
        )
        outcome = _sign_in_outcome(session, completion)
    except (OAuthConfigurationError, OAuthStateError, AppleAuthError) as exc:
        reason = sensitive_oauth_failure_reason(exc)
        logger.warning("Apple sign-in failed reason=%s", reason)
        raise HTTPException(status_code=403, detail={"code": public_failure_code(reason)}) from exc
    return AppleCompletionResponse(**outcome)


@router.post("/apple/notifications", status_code=204)
async def apple_notification(payload: AppleNotificationRequest, session: DbSession) -> Response:
    try:
        await handle_apple_notification(session, payload.payload)
    except AppleAuthError as exc:
        logger.warning("Apple notification rejected reason=%s", sensitive_oauth_failure_reason(exc))
        raise HTTPException(status_code=400, detail="Invalid notification") from exc
    return Response(status_code=204)


@router.post("/exchange", response_model=TokenResponse)
def exchange_token(
    request: Request,
    payload: TokenExchangeRequest,
    session: DbSession,
) -> TokenResponse:
    enforce_rate_limit(request, AUTH_EXCHANGE_LIMIT, client_ip(request), payload.device_id)
    try:
        token_pair = exchange_auth_code(
            session,
            code=payload.code,
            device_id=payload.device_id,
            signature=payload.signature,
            user_agent=request.headers.get("user-agent"),
        )
    except AppAuthError as exc:
        raise HTTPException(status_code=401, detail="Invalid or expired token") from exc
    return _token_response(token_pair)


@router.post("/device/challenge", response_model=DeviceChallengeResponse)
def device_challenge(
    request: Request,
    payload: DeviceChallengeRequest,
    session: DbSession,
) -> DeviceChallengeResponse:
    user, app_session = authenticated_session(request, session)
    enforce_rate_limit(request, CONNECTION_MUTATION_LIMIT, user.id, app_session.id)
    if not app_session.device_public_key:
        raise HTTPException(
            status_code=409,
            detail={"code": "device_key_enrollment_required"},
        )
    challenge = create_sensitive_action_challenge(
        session,
        user_id=user.id,
        device_id_hash=app_session.device_id_hash,
        purpose=payload.purpose,
        device_public_key=app_session.device_public_key,
        session_id=app_session.id,
    )
    return DeviceChallengeResponse(challenge=challenge, session_id=app_session.id)


@router.post("/device/authorize", response_model=DeviceAuthorizeResponse)
def authorize_device_challenge(
    request: Request,
    payload: DeviceAuthorizeRequest,
    session: DbSession,
) -> DeviceAuthorizeResponse:
    user, app_session = authenticated_session(request, session)
    enforce_rate_limit(request, CONNECTION_MUTATION_LIMIT, user.id, app_session.id)
    try:
        authorize_sensitive_action_challenge(
            session,
            challenge=payload.challenge,
            signature=payload.signature,
            purpose=payload.purpose,
            user_id=user.id,
            session_id=app_session.id,
        )
    except SensitiveActionError as exc:
        raise HTTPException(status_code=403, detail="Device authorization failed") from exc
    return DeviceAuthorizeResponse(sensitive_action_grant=payload.challenge)


@router.post("/refresh", response_model=TokenResponse)
def refresh_token(
    request: Request,
    payload: TokenRefreshRequest,
    session: DbSession,
) -> TokenResponse:
    enforce_rate_limit(request, AUTH_REFRESH_LIMIT, client_ip(request), payload.device_id)
    try:
        token_pair = refresh_tokens(
            session,
            refresh_token=payload.refresh_token,
            device_id=payload.device_id,
        )
    except AppAuthError as exc:
        raise HTTPException(status_code=401, detail="Invalid or expired token") from exc
    return _token_response(token_pair)


@router.post("/logout", status_code=204)
def logout(
    request: Request,
    session: DbSession,
    payload: LogoutRequest | None = Body(default=None),
) -> Response:
    enforce_rate_limit(request, AUTH_LOGOUT_LIMIT, client_ip(request), payload.device_id if payload else None)
    try:
        access_token = bearer_token_from_request(request)
    except HTTPException:
        access_token = None
    if access_token:
        revoke_with_access_token(session, access_token=access_token)
    if payload and payload.refresh_token:
        revoke_with_refresh_token(
            session,
            refresh_token=payload.refresh_token,
            device_id=payload.device_id,
        )
    return Response(status_code=204)


@router.get("/me", response_model=MeResponse)
def me(session: DbSession, user: CurrentUser) -> MeResponse:
    return _me_response(session, user)


@router.patch("/me", response_model=MeResponse)
def update_me(payload: UserUpdate, session: DbSession, user: CurrentUser) -> MeResponse:
    user.first_name = required_text(payload.first_name)
    user.last_name = blank_as_none(payload.last_name)
    return _me_response(session, user)


connections_router = APIRouter(prefix="/connections", tags=["connections"])


@connections_router.get("/google-health/start-url")
def start_google_health_connection_url(
    request: Request,
    session: DbSession,
    user: CurrentUser,
    device_id: str = Query(..., min_length=16),
    save_nutrition: bool = Query(default=False),
) -> dict[str, str]:
    enforce_rate_limit(request, AUTH_START_LIMIT, client_ip(request), device_id)
    url = _authorization_url(
        session,
        device_id=device_id,
        purpose=CONNECT_HEALTH,
        user_id=user.id,
        save_nutrition=save_nutrition,
    )
    return {"authorization_url": url}


class NutritionSavingUpdate(BaseModel):
    enabled: bool


def _active_connection(session: DbSession, user_id: str) -> HealthConnection:
    connection = latest_health_connection(session, user_id)
    if connection is None or connection.status == ConnectionStatus.disconnected:
        raise HTTPException(status_code=404, detail="Health connection not found")
    return connection


@connections_router.get("/nutrition-saving")
def get_nutrition_saving(session: DbSession, user: CurrentUser) -> NutritionSavingStatus:
    return nutrition_saving_status(session, _active_connection(session, user.id))


@connections_router.post("/nutrition-saving")
def set_nutrition_saving(
    payload: NutritionSavingUpdate, session: DbSession, user: CurrentUser
) -> NutritionSavingStatus:
    """Turning it on again also retries what is still waiting."""
    connection = _active_connection(session, user.id)
    if payload.enabled and lacks_write_permission(connection):
        raise HTTPException(status_code=409, detail={"code": "google_permission_needed"})
    connection.nutrition_saving_since = (
        connection.nutrition_saving_since or utcnow() if payload.enabled else None
    )
    session.commit()
    enqueue_nutrition_saving(session, user.id)
    return nutrition_saving_status(session, connection)


@connections_router.post("/google-health/disconnect")
async def disconnect_google_health(
    request: Request,
    session: DbSession,
    user: CurrentUser,
) -> dict[str, str]:
    enforce_rate_limit(request, CONNECTION_MUTATION_LIMIT, user.id)
    connection = latest_health_connection(session, user.id)
    if connection is None:
        raise HTTPException(status_code=404, detail="Health connection not found")
    if connection.encrypted_refresh_token:
        await revoke_replaced_tokens(GoogleHealthClient(), [connection.encrypted_refresh_token])
    connection.status = ConnectionStatus.disconnected
    connection.disconnected_at = utcnow()
    connection.encrypted_refresh_token = None
    connection.nutrition_saving_since = None
    session.add(connection)
    session.commit()
    return {"status": "disconnected", "account_id": connection.id}


def _authorization_url(session: DbSession, **options: str | bool | None) -> str:
    try:
        return create_authorization_url(session, **options)
    except (OAuthConfigurationError, DeviceKeyError) as exc:
        raise HTTPException(status_code=500, detail="OAuth configuration is incomplete") from exc


def _sign_in_outcome(session: DbSession, completion: SignInCompletion) -> dict[str, str]:
    if completion.purpose == "recover_deletion":
        grant = create_sensitive_action_challenge(
            session,
            user_id=completion.user_id,
            device_id_hash=completion.device_id_hash,
            purpose=completion.purpose,
            device_public_key=completion.device_public_key,
        )
        return {"status": "authorized", "grant": grant, "purpose": completion.purpose}
    code = create_app_auth_code(
        session,
        user_id=completion.user_id,
        device_id_hash=completion.device_id_hash,
        device_public_key=completion.device_public_key,
        source_session_id=completion.source_session_id,
    )
    return {"status": "signed_in", "code": code}


def enrolling_session(request: Request, session: DbSession, purpose: str) -> tuple[str | None, str | None]:
    if purpose != "enroll_device":
        return None, None
    user, app_session = authenticated_session(request, session)
    if app_session.device_public_key is not None:
        raise HTTPException(status_code=409, detail={"code": "device_key_already_enrolled"})
    return user.id, app_session.id


def public_failure_code(reason: str) -> str:
    if reason in {"account_pending_deletion", "account_not_pending_deletion", "account_not_found"}:
        return reason
    return "sign_in_failed"


def _deep_link_redirect(**params: str) -> RedirectResponse:
    settings = get_settings()
    query = urlencode({key: value for key, value in params.items() if value})
    separator = "&" if "?" in settings.ios_deep_link_redirect else "?"
    return RedirectResponse(f"{settings.ios_deep_link_redirect}{separator}{query}")


def _token_response(token_pair: TokenPair) -> TokenResponse:
    return TokenResponse.model_validate(token_pair, from_attributes=True)


def _user_payload(session: DbSession, user: User) -> UserPayload:
    return UserPayload(
        id=user.id,
        sign_in_provider=session.scalar(
            select(SignInIdentity.provider).where(SignInIdentity.user_id == user.id)
        ),
        email=user.email,
        first_name=user.first_name,
        last_name=user.last_name,
    )


def _me_response(session: DbSession, user: User) -> MeResponse:
    profile = get_or_create_profile(session, user.id)
    session.commit()
    return MeResponse(
        user=_user_payload(session, user),
        health_connection=_health_connection_status(session, user.id),
        profile=MeProfileStatus.model_validate(profile, from_attributes=True),
    )


def _health_connection_status(session: DbSession, user_id: str) -> HealthConnectionStatus:
    connection = latest_health_connection(session, user_id)
    if connection is None:
        return HealthConnectionStatus(
            provider=None,
            status="disconnected",
            connected_at=None,
            last_sync_at=None,
        )
    return HealthConnectionStatus(
        provider=connection.provider,
        status=connection.status.value,
        connected_at=connection.connected_at,
        last_sync_at=connection.last_sync_at,
        # Apple Health never says what was allowed, so only the phone can tell for an Apple Watch.
        nutrition_granted=(
            NUTRITION_SCOPE in connection.granted_scopes
            if connection.provider == GOOGLE_HEALTH_PROVIDER else None
        ),
    )
