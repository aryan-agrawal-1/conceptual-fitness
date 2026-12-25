import sqlalchemy as sa
from alembic import op

revision = "0036_nutrition_logs"
down_revision = "0035_workout_last_editor"
branch_labels = None
depends_on = None

NUTRIENTS = ("calories_kcal", "protein_g", "carbs_g", "fat_g", "fiber_g", "sugar_g", "sodium_mg")


def owner() -> sa.Column:
    return sa.Column(
        "user_id", sa.String(36), sa.ForeignKey("users.id", ondelete="CASCADE"), primary_key=True
    )


def create_log_table(name: str, *values: sa.Column) -> None:
    op.create_table(
        name,
        owner(),
        sa.Column("id", sa.String(36), primary_key=True),
        sa.Column("entry_date", sa.Date(), nullable=True),
        sa.Column("logged_at", sa.DateTime(timezone=True), nullable=True),
        sa.Column("origin", sa.String(16), nullable=False),
        sa.Column("source_name", sa.String(160), nullable=True),
        sa.Column("edited_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("mutation_id", sa.String(36), nullable=False),
        sa.Column("deleted", sa.Boolean(), nullable=False),
        sa.Column("revision", sa.Integer(), nullable=False),
        *values,
    )
    op.create_index(f"ix_{name}_user_revision", name, ["user_id", "revision"])
    op.create_index(f"ix_{name}_user_date", name, ["user_id", "entry_date"])


def upgrade() -> None:
    op.create_table("nutrition_states", owner(), sa.Column("revision", sa.Integer(), nullable=False))
    create_log_table(
        "food_logs",
        sa.Column("name", sa.String(200), nullable=True),
        sa.Column("meal", sa.String(16), nullable=True),
        *(sa.Column(nutrient, sa.Float(), nullable=True) for nutrient in NUTRIENTS),
    )
    create_log_table("water_logs", sa.Column("amount_ml", sa.Float(), nullable=True))
    # Nutrition was synced without permission, so these only hold failures over an outdated range.
    op.execute("DELETE FROM sync_cursors WHERE data_type = 'nutrition-log'")
    op.execute("DELETE FROM historical_backfills WHERE data_type = 'nutrition-log'")


def downgrade() -> None:
    op.drop_table("water_logs")
    op.drop_table("food_logs")
    op.drop_table("nutrition_states")
