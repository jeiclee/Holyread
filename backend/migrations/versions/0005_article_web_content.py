"""Add retry metadata and image URLs for article extraction."""

import sqlalchemy as sa
from alembic import op

revision = "0005"
down_revision = "0004"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.add_column("articles", sa.Column("body_image_urls", sa.JSON(none_as_null=True)))
    op.add_column(
        "articles",
        sa.Column("web_fetch_attempts", sa.Integer(), nullable=False, server_default=sa.text("0")),
    )
    op.add_column("articles", sa.Column("web_fetch_after", sa.String(20)))


def downgrade() -> None:
    for column in ("web_fetch_after", "web_fetch_attempts", "body_image_urls"):
        op.drop_column("articles", column)
