from __future__ import annotations

from fastapi import FastAPI

from app.api.routes import account, auth, body, dashboard, device_uploads, export, fitness, foods, health, insights, journal, metrics, nutrition, profile, scores, sync, tags
from app.core.config import get_settings, validate_production_settings


validate_production_settings(get_settings())


app = FastAPI(
    title="Conceptual Fitness Backend",
    version="0.1.0",
    description="Backend for Conceptual Fitness Google Health API OAuth, sync, and health summaries.",
)

app.include_router(health.router)
app.include_router(auth.router)
app.include_router(auth.connections_router)
app.include_router(sync.router)
app.include_router(device_uploads.connections_router)
app.include_router(device_uploads.router)
app.include_router(dashboard.router)
app.include_router(metrics.router)
app.include_router(scores.router)
app.include_router(profile.router)
app.include_router(tags.router)
app.include_router(body.router)
app.include_router(fitness.router)
app.include_router(export.router)
app.include_router(account.router)
app.include_router(journal.router)
app.include_router(insights.router)
app.include_router(nutrition.router)
app.include_router(foods.router)
