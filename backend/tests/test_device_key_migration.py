from importlib import import_module

import sqlalchemy as sa
from alembic.migration import MigrationContext
from alembic.operations import Operations


def test_device_key_migration_round_trip() -> None:
    engine = sa.create_engine("sqlite://")
    metadata = sa.MetaData()
    for name in ("users", "app_sessions", "oauth_states", "app_auth_codes", "sensitive_action_grants"):
        sa.Table(name, metadata, sa.Column("id", sa.String(36), primary_key=True))
    metadata.create_all(engine)
    migration = import_module("migrations.versions.0023_device_key_step_up")

    with engine.begin() as connection:

        def has_column(table: str, column: str) -> bool:
            columns = sa.inspect(connection).get_columns(table)
            return column in {item["name"] for item in columns}

        migration.op = Operations(MigrationContext.configure(connection))
        migration.upgrade()
        assert has_column("app_sessions", "device_public_key")
        assert has_column("sensitive_action_grants", "session_id")

        migration.downgrade()
        assert not has_column("app_sessions", "device_public_key")
        assert not has_column("sensitive_action_grants", "session_id")
