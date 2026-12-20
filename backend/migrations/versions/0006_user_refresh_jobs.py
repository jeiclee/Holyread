"""Persist user refresh jobs, article jobs and mark-all-read receipts."""

import sqlalchemy as sa
from alembic import op

revision = "0006"
down_revision = "0005"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "feed_refresh_batches",
        sa.Column("id", sa.String(36), primary_key=True),
        sa.Column(
            "canonical_id",
            sa.String(36),
            sa.ForeignKey("feed_refresh_batches.id", ondelete="CASCADE"),
        ),
        sa.Column("active_slot", sa.Integer(), unique=True),
        sa.Column("status", sa.String(16), nullable=False),
    )
    op.create_table(
        "feed_refresh_sources",
        sa.Column(
            "batch_id",
            sa.String(36),
            sa.ForeignKey("feed_refresh_batches.id", ondelete="CASCADE"),
            primary_key=True,
        ),
        sa.Column("feed_id", sa.Integer(), primary_key=True),
        sa.Column("title", sa.String(300), nullable=False),
        sa.Column("status", sa.String(20), nullable=False),
        sa.Column("new_articles", sa.Integer(), nullable=False),
        sa.Column("message", sa.String(300)),
    )
    op.create_index(
        "ix_feed_refresh_sources_feed_status", "feed_refresh_sources", ["feed_id", "status"]
    )
    op.create_table(
        "article_full_text_jobs",
        sa.Column(
            "article_id",
            sa.Integer(),
            sa.ForeignKey("articles.id", ondelete="CASCADE"),
            primary_key=True,
        ),
        sa.Column("refresh_id", sa.String(36), sa.ForeignKey("feed_refresh_batches.id")),
        sa.Column("explicit", sa.Boolean(), nullable=False),
        sa.Column("status", sa.String(16), nullable=False),
        sa.Column("message", sa.String(300)),
    )
    op.create_index(
        "ix_article_full_text_jobs_status", "article_full_text_jobs", ["status", "article_id"]
    )
    op.create_table(
        "mark_all_read_operations",
        sa.Column("operation_id", sa.String(36), primary_key=True),
        sa.Column("updated_count", sa.Integer(), nullable=False),
    )


def downgrade() -> None:
    op.drop_table("mark_all_read_operations")
    op.drop_index("ix_article_full_text_jobs_status", table_name="article_full_text_jobs")
    op.drop_table("article_full_text_jobs")
    op.drop_index("ix_feed_refresh_sources_feed_status", table_name="feed_refresh_sources")
    op.drop_table("feed_refresh_sources")
    op.drop_table("feed_refresh_batches")
