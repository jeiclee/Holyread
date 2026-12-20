"""Store the current translation for each article."""

import sqlalchemy as sa
from alembic import op

revision = "0002"
down_revision = "0001"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "article_translations",
        sa.Column(
            "article_id",
            sa.Integer(),
            sa.ForeignKey("articles.id", ondelete="CASCADE"),
            primary_key=True,
        ),
        sa.Column("source_hash", sa.String(64), nullable=False),
        sa.Column("model", sa.String(64), nullable=False),
        sa.Column("translated_content", sa.Text()),
        sa.Column("translated_at", sa.String(20)),
        sa.Column("request_token", sa.String(32)),
        sa.Column("lease_until", sa.Integer()),
    )


def downgrade() -> None:
    op.drop_table("article_translations")
