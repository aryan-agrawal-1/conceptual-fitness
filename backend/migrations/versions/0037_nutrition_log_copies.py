"""Marks food and water that were imported through two connections, so that each entry counts once.

The matching repeats the rules in app/services/nutrition_storage.py as they were in this release,
because a migration must keep working when that code changes.
"""
from datetime import timedelta
from uuid import NAMESPACE_OID, uuid5

import sqlalchemy as sa
from alembic import op

revision = "0037_nutrition_log_copies"
down_revision = "0036_nutrition_logs"
branch_labels = None
depends_on = None

LOG_TABLES = ("food_logs", "water_logs")
APPLE_FOOD = "HKCorrelationTypeIdentifierFood"
NUTRITION_TYPES = ("nutrition-log", "hydration-log", APPLE_FOOD, "HKQuantityTypeIdentifierDietaryWater")

connections = sa.table(
    "health_connections", sa.column("id"), sa.column("user_id"), sa.column("status"),
    sa.column("connected_at", sa.DateTime(timezone=True)),
)
raw_records = sa.table(
    "raw_health_records", sa.column("id"), sa.column("user_id"), sa.column("connection_id"),
    sa.column("data_type"), sa.column("raw_json", sa.JSON()),
)
states = sa.table("nutrition_states", sa.column("user_id"), sa.column("revision"))


def log_table(name: str) -> sa.TableClause:
    amounts = ("name", "calories_kcal") if name == "food_logs" else ("amount_ml",)
    return sa.table(
        name, sa.column("user_id"), sa.column("id"), sa.column("origin"), sa.column("deleted", sa.Boolean()),
        sa.column("logged_at", sa.DateTime(timezone=True)), sa.column("connection_id"), sa.column("copy_of"),
        sa.column("revision"), *(sa.column(amount) for amount in amounts),
    )


def upgrade() -> None:
    for name in LOG_TABLES:
        op.add_column(name, sa.Column("connection_id", sa.String(36), nullable=True))
        op.add_column(name, sa.Column("copy_of", sa.String(36), nullable=True))
        op.create_index(f"ix_{name}_user_copy", name, ["user_id", "copy_of"])
    mark_existing_copies(op.get_bind())


def downgrade() -> None:
    for name in LOG_TABLES:
        op.drop_index(f"ix_{name}_user_copy", name)
        op.drop_column(name, "copy_of")
        op.drop_column(name, "connection_id")


def mark_existing_copies(bind: sa.Connection) -> None:
    for user_id, revision in bind.execute(sa.select(states.c.user_id, states.c.revision)).all():
        connection_of_log = {}
        for record in bind.execute(
            sa.select(raw_records).where(
                raw_records.c.user_id == user_id, raw_records.c.data_type.in_(NUTRITION_TYPES)
            )
        ):
            connection_of_log[log_id_for(record)] = record.connection_id
        # The connected source comes last, so that its logs are the ones that count.
        in_order = bind.scalars(
            sa.select(connections.c.id).where(connections.c.user_id == user_id)
            .order_by(sa.cast(connections.c.status, sa.String) != "disconnected", connections.c.connected_at)
        ).all()
        latest = revision
        for name in LOG_TABLES:
            latest = mark_copies(bind, log_table(name), user_id, connection_of_log, in_order, latest)
        if latest != revision:
            bind.execute(sa.update(states).where(states.c.user_id == user_id).values(revision=latest))


def log_id_for(record: sa.Row) -> str:
    sample = record.raw_json
    if record.data_type != APPLE_FOOD or not sample.get("standalone"):
        return record.id
    source = (sample.get("source") or {}).get("bundle_id")
    name = (sample.get("metadata") or {}).get("HKFoodType")
    name = str(name).replace("\x00", "").strip()[:200] if name is not None else ""
    return str(uuid5(
        NAMESPACE_OID, f"{record.connection_id}:{source}:{sample['start']}:{sample['end']}:{name}"
    ))


def mark_copies(
    bind: sa.Connection, logs: sa.TableClause, user_id: str, connection_of_log: dict[str, str],
    in_order: list[str], revision: int,
) -> int:
    def change(log_id: str, **values) -> None:
        bind.execute(sa.update(logs).where(logs.c.user_id == user_id, logs.c.id == log_id).values(**values))

    rows = {
        row.id: row
        for row in bind.execute(
            sa.select(logs).where(logs.c.user_id == user_id, logs.c.origin == "imported").order_by(logs.c.id)
        )
    }
    connection_of = {}
    for row in rows.values():
        connection_of[row.id] = row.connection_id or connection_of_log.get(row.id)
        if row.connection_id != connection_of[row.id]:
            change(row.id, connection_id=connection_of[row.id])

    copies = {}
    for row in rows.values():
        if row.copy_of is not None:
            copies.setdefault(row.copy_of, []).append(row.id)
    uncopied = [row for row in rows.values() if row.copy_of is None and not row.deleted]
    before = {row.id: row.copy_of for row in rows.values()}
    copy_of = dict(before)
    counted = []
    for connection_id in in_order:
        from_connection = [row for row in uncopied if connection_of[row.id] == connection_id]
        available = list(counted)
        for row in from_connection:
            if row.id not in copies:
                matches = [
                    other for other in available
                    if is_same_entry(row, other)
                    and connection_id not in {connection_of[copy] for copy in copies.get(other.id, [])}
                ]
                if matches:
                    match = min(matches, key=lambda other: abs(other.logged_at - row.logged_at))
                    available.remove(match)
                    counted.remove(match)
                    copies[row.id] = [match.id, *copies.pop(match.id, [])]
                    copy_of |= dict.fromkeys(copies[row.id], row.id)
            counted.append(row)

    marked = {log_id for log_id in rows if copy_of[log_id] != before[log_id]}
    for log_id in sorted(marked | {copy_of[log_id] for log_id in marked}):
        revision += 1
        change(log_id, copy_of=copy_of[log_id], revision=revision)
    return revision


def is_same_entry(row: sa.Row, other: sa.Row) -> bool:
    if abs(row.logged_at - other.logged_at) >= timedelta(minutes=1):
        return False
    if hasattr(row, "amount_ml"):
        return abs(row.amount_ml - other.amount_ml) <= 1
    if plain_name(row.name) != plain_name(other.name):
        return False
    if row.calories_kcal is None or other.calories_kcal is None:
        return row.name is not None and row.calories_kcal == other.calories_kcal
    return abs(row.calories_kcal - other.calories_kcal) <= 1


def plain_name(name: str | None) -> str:
    return " ".join((name or "").casefold().split())
