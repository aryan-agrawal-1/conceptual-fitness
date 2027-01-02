from __future__ import annotations

import logging

from fastapi import APIRouter, HTTPException, Request
from fastapi.exceptions import RequestValidationError
from fastapi.routing import APIRoute

from app.api.deps import CurrentUser, DbSession
from app.core.security import utcnow
from app.models import ConnectionStatus, HealthConnection
from app.services.device_ingestion import (
    DeviceBatch,
    DeviceIngestionError,
    active_apple_health_connection,
    connect_apple_health,
    ingest_device_batch,
    mark_rebuild_queued,
)
from app.services.rate_limit import CONNECTION_MUTATION_LIMIT, DEVICE_UPLOAD_LIMIT, enforce_rate_limit
from app.tasks.sync import enqueue_score_rebuild

logger = logging.getLogger(__name__)


class DeviceUploadRoute(APIRoute):
    def get_route_handler(self):
        handler = super().get_route_handler()

        async def handler_without_echoed_values(request: Request):
            try:
                return await handler(request)
            except RequestValidationError as exc:
                fields = sorted({".".join(str(part) for part in error["loc"][1:]) for error in exc.errors()})
                logger.warning("Device upload rejected reason=invalid_schema fields=%s", ",".join(fields[:10]))
                raise HTTPException(422, {"code": "invalid_batch", "fields": fields[:20]}) from exc

        return handler_without_echoed_values


connections_router = APIRouter(prefix="/connections/apple-health", tags=["connections"])
router = APIRouter(prefix="/ingest/apple-health", tags=["ingest"], route_class=DeviceUploadRoute)

@connections_router.post("")
async def connect(request: Request, session: DbSession, user: CurrentUser) -> dict[str, object]:
    enforce_rate_limit(request, CONNECTION_MUTATION_LIMIT, user.id)
    await connect_apple_health(session, user)
    return {}


@connections_router.post("/disconnect")
def disconnect(request: Request, session: DbSession, user: CurrentUser) -> dict[str, object]:
    enforce_rate_limit(request, CONNECTION_MUTATION_LIMIT, user.id)
    connection = active_apple_health_connection(session, user.id)
    if connection is None:
        raise HTTPException(status_code=404, detail="Apple Health connection not found")
    connection.status = ConnectionStatus.disconnected
    connection.disconnected_at = utcnow()
    connection.nutrition_saving_since = None
    session.add(connection)
    session.commit()
    return {}


@router.post("/batches")
def upload_batch(
    request: Request,
    payload: DeviceBatch,
    session: DbSession,
    user: CurrentUser,
) -> dict[str, object]:
    enforce_rate_limit(request, DEVICE_UPLOAD_LIMIT, user.id)
    connection = _connected_apple_health(session, user.id)
    try:
        result = ingest_device_batch(session, connection, payload)
    except DeviceIngestionError as exc:
        raise HTTPException(status_code=422, detail={"code": "unsupported_batch"}) from exc
    rebuild_queued = False
    if result.rebuild_range is not None:
        rebuild_queued = enqueue_score_rebuild(user.id, *result.rebuild_range)
        if rebuild_queued:
            mark_rebuild_queued(session, result.progress)
    return {
        "stored": result.stored,
        "unchanged": result.unchanged,
        "ignored": result.ignored,
        "deleted": result.deleted,
        "rebuild_queued": rebuild_queued,
    }


def _connected_apple_health(session: DbSession, user_id: str) -> HealthConnection:
    connection = active_apple_health_connection(session, user_id)
    if connection is None:
        raise HTTPException(status_code=409, detail={"code": "apple_health_not_connected"})
    return connection
