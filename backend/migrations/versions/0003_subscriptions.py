"""Separate subscriptions from feed records."""

from datetime import UTC, datetime

import sqlalchemy as sa
from alembic import op

revision = "0003"
down_revision = "0002"
branch_labels = None
depends_on = None


def upgrade() -> None:
    subscriptions = op.create_table(
        "subscriptions",
        sa.Column("feed_id", sa.Integer(), sa.ForeignKey("feeds.id"), primary_key=True),
        sa.Column("created_at", sa.String(20), nullable=False),
    )
    feeds = sa.table("feeds", sa.column("id", sa.Integer()))
    created_at = datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    op.execute(
        subscriptions.insert().from_select(
            ["feed_id", "created_at"], sa.select(feeds.c.id, op.inline_literal(created_at))
        )
    )


def downgrade() -> None:
    op.drop_table("subscriptions")
