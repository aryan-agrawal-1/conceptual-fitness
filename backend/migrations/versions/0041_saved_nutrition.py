import sqlalchemy as sa
from alembic import op

revision = "0041_saved_nutrition"
down_revision = "0040_nutrition_corrections"
branch_labels = None
depends_on = None

CONNECTION_COLUMNS = ("nutrition_saving_since", "nutrition_saving_active_at")


def upgrade() -> None:
    for name in CONNECTION_COLUMNS:
        op.add_column("health_connections", sa.Column(name, sa.DateTime(timezone=True), nullable=True))
    op.create_table(
        "saved_nutrition",
        sa.Column(
            "connection_id", sa.String(36),
            sa.ForeignKey("health_connections.id", ondelete="CASCADE"), primary_key=True,
        ),
        sa.Column("log_id", sa.String(36), primary_key=True),
        sa.Column("kind", sa.String(8), primary_key=True),
        sa.Column("name", sa.String(255), nullable=True),
        sa.Column("creating_at", sa.DateTime(timezone=True), nullable=True),
        sa.Column("saved_revision", sa.Integer(), nullable=True),
        sa.Column("refused", sa.Boolean(), nullable=False),
    )


def downgrade() -> None:
    op.drop_table("saved_nutrition")
    for name in CONNECTION_COLUMNS:
        op.drop_column("health_connections", name)
