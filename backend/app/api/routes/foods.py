from __future__ import annotations

import logging

from fastapi import APIRouter, HTTPException, Path, Request
from pydantic import Field

from app.api.deps import CurrentUser
from app.api.routes.nutrition import NutritionRoute
from app.journal import JournalModel
from app.services import food_search
from app.services.rate_limit import FOOD_SEARCH_LIMIT, enforce_rate_limit
from app.usda.client import FoodDataError, FoodNotFound

logger = logging.getLogger(__name__)


class FoodSearch(JournalModel):
    query: str = Field(min_length=1, max_length=100)
    page: int = Field(default=1, ge=1, le=40)


router = APIRouter(prefix="/nutrition/foods", tags=["nutrition"], route_class=NutritionRoute)


# A POST keeps what someone searched for out of the server's request log.
@router.post("/search")
def search_foods(payload: FoodSearch, request: Request, user: CurrentUser) -> dict:
    enforce_rate_limit(request, FOOD_SEARCH_LIMIT, user.id)
    try:
        return food_search.search(payload.query, payload.page)
    except FoodDataError as exc:
        raise unavailable(exc) from exc


@router.get("/{food_id}")
def get_food(request: Request, user: CurrentUser, food_id: int = Path(ge=1)) -> dict:
    enforce_rate_limit(request, FOOD_SEARCH_LIMIT, user.id)
    try:
        return food_search.lookup(food_id)
    except FoodNotFound as exc:
        raise HTTPException(404, "Food not found") from exc
    except FoodDataError as exc:
        raise unavailable(exc) from exc


def unavailable(error: FoodDataError) -> HTTPException:
    logger.warning("Food search unavailable reason=%s", error.reason)
    return HTTPException(503, {
        "code": "food_search_unavailable",
        "message": "Food search is unavailable. Try again later, or enter the food yourself.",
    })
