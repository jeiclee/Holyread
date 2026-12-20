"""Add optional official catalog metadata to feeds."""

import sqlalchemy as sa
from alembic import op

revision = "0004"
down_revision = "0003"
branch_labels = None
depends_on = None


def upgrade() -> None:
    for column in (
        sa.Column("is_catalog_visible", sa.Boolean(), nullable=False, server_default=sa.false()),
        sa.Column("catalog_name", sa.String(300)),
        sa.Column("catalog_description", sa.Text()),
        sa.Column("category", sa.String(100)),
        sa.Column("keywords", sa.Text()),
        sa.Column("country", sa.String(100)),
        sa.Column("language", sa.String(40)),
        sa.Column("icon_url", sa.String(2048)),
    ):
        op.add_column("feeds", column)


def downgrade() -> None:
    for name in (
        "icon_url",
        "language",
        "country",
        "keywords",
        "category",
        "catalog_description",
        "catalog_name",
        "is_catalog_visible",
    ):
        op.drop_column("feeds", name)
