import sqlalchemy as sa
from alembic import op

revision = "0040_nutrition_corrections"
down_revision = "0039_nutrition_goals"
branch_labels = None
depends_on = None

LOG_TABLES = ("food_logs", "water_logs")


def upgrade() -> None:
    for name in LOG_TABLES:
        op.add_column(name, sa.Column("correction", sa.JSON(), nullable=True))
        op.add_column(name, sa.Column("corrected_at", sa.DateTime(timezone=True), nullable=True))
        op.add_column(name, sa.Column("correction_id", sa.String(36), nullable=True))


def downgrade() -> None:
    for name in LOG_TABLES:
        for column in ("correction_id", "corrected_at", "correction"):
            op.drop_column(name, column)
