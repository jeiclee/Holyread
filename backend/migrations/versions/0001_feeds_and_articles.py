"""Create feed and article tables."""

import sqlalchemy as sa
from alembic import op

revision = "0001"
down_revision = None
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "feeds",
        sa.Column("id", sa.Integer(), primary_key=True),
        sa.Column("url", sa.String(2048), nullable=False, unique=True),
        sa.Column("title", sa.String(300), nullable=False),
        sa.Column("site_url", sa.String(2048)),
        sa.Column("description", sa.Text(), nullable=False),
        sa.Column("fetched_at", sa.String(20), nullable=False),
        sa.Column("etag", sa.Text()),
        sa.Column("last_modified", sa.Text()),
    )
    op.create_table(
        "articles",
        sa.Column("id", sa.Integer(), primary_key=True),
        sa.Column(
            "feed_id", sa.Integer(), sa.ForeignKey("feeds.id", ondelete="CASCADE"), nullable=False
        ),
        sa.Column("guid", sa.String(2048)),
        sa.Column("url", sa.String(2048)),
        sa.Column("fingerprint", sa.String(64), nullable=False),
        sa.Column("title", sa.String(500), nullable=False),
        sa.Column("author", sa.String(300)),
        sa.Column("summary", sa.String(700), nullable=False),
        sa.Column("body", sa.Text(), nullable=False),
        sa.Column("body_is_summary", sa.Boolean(), nullable=False),
        sa.Column("published_at", sa.String(20)),
        sa.Column("sort_at", sa.String(20), nullable=False),
        sa.Column("is_read", sa.Boolean(), nullable=False),
        sa.Column("saved_at", sa.String(20)),
    )
    op.create_index("ix_articles_feed_date", "articles", ["feed_id", "sort_at", "id"])
    op.create_index("ix_articles_date", "articles", ["sort_at", "id"])
    op.create_index("ix_articles_saved_at", "articles", ["saved_at", "id"])


def downgrade() -> None:
    op.drop_table("articles")
    op.drop_table("feeds")
