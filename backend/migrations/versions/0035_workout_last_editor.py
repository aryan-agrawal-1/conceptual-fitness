import sqlalchemy as sa
from alembic import op

revision = "0035_workout_last_editor"
down_revision = "0034_device_body_source"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.add_column("workouts", sa.Column("last_editor_id", sa.String(36), nullable=True))


def downgrade() -> None:
    op.drop_column("workouts", "last_editor_id")
