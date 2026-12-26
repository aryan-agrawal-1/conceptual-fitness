import sqlalchemy as sa
from alembic import op

revision = "0039_nutrition_goals"
down_revision = "0038_unnamed_google_readings"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "nutrition_goals",
        sa.Column("user_id", sa.String(36), sa.ForeignKey("users.id", ondelete="CASCADE"), primary_key=True),
        sa.Column("start_date", sa.Date(), primary_key=True),
        sa.Column("balance_from_kcal", sa.Integer(), nullable=True),
        sa.Column("balance_to_kcal", sa.Integer(), nullable=True),
        *(sa.Column(name, sa.Float(), nullable=True) for name in ("protein_g", "carbs_g", "fat_g")),
        sa.Column("edited_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("mutation_id", sa.String(36), nullable=False),
        sa.Column("revision", sa.Integer(), nullable=False),
    )
    op.create_index("ix_nutrition_goals_user_revision", "nutrition_goals", ["user_id", "revision"])


def downgrade() -> None:
    op.drop_table("nutrition_goals")
