import os
import sqlite3
from datetime import UTC, datetime
from pathlib import Path

from sqlalchemy import JSON, ForeignKey, Index, String, Text, create_engine, event, false, text
from sqlalchemy.engine import Engine
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column


class Base(DeclarativeBase):
    pass


class Feed(Base):
    __tablename__ = "feeds"

    id: Mapped[int] = mapped_column(primary_key=True)
    url: Mapped[str] = mapped_column(String(2048), unique=True)
    title: Mapped[str] = mapped_column(String(300))
    site_url: Mapped[str | None] = mapped_column(String(2048))
    description: Mapped[str] = mapped_column(Text)
    fetched_at: Mapped[str] = mapped_column(String(20))
    etag: Mapped[str | None] = mapped_column(Text)
    last_modified: Mapped[str | None] = mapped_column(Text)
    is_catalog_visible: Mapped[bool] = mapped_column(server_default=false())
    catalog_name: Mapped[str | None] = mapped_column(String(300))
    catalog_description: Mapped[str | None] = mapped_column(Text)
    category: Mapped[str | None] = mapped_column(String(100))
    keywords: Mapped[str | None] = mapped_column(Text)
    country: Mapped[str | None] = mapped_column(String(100))
    language: Mapped[str | None] = mapped_column(String(40))
    icon_url: Mapped[str | None] = mapped_column(String(2048))


class Subscription(Base):
    __tablename__ = "subscriptions"

    feed_id: Mapped[int] = mapped_column(ForeignKey("feeds.id"), primary_key=True)
    created_at: Mapped[str] = mapped_column(String(20))


class Article(Base):
    __tablename__ = "articles"
    __table_args__ = (
        Index("ix_articles_feed_date", "feed_id", "sort_at", "id"),
        Index("ix_articles_date", "sort_at", "id"),
        Index("ix_articles_saved_at", "saved_at", "id"),
    )

    id: Mapped[int] = mapped_column(primary_key=True)
    feed_id: Mapped[int] = mapped_column(ForeignKey("feeds.id", ondelete="CASCADE"))
    guid: Mapped[str | None] = mapped_column(String(2048))
    url: Mapped[str | None] = mapped_column(String(2048))
    fingerprint: Mapped[str] = mapped_column(String(64))
    title: Mapped[str] = mapped_column(String(500))
    author: Mapped[str | None] = mapped_column(String(300))
    summary: Mapped[str] = mapped_column(String(700))
    body: Mapped[str] = mapped_column(Text, deferred=True, deferred_group="article_body")
    body_is_summary: Mapped[bool]
    body_image_urls: Mapped[list[str] | None] = mapped_column(
        JSON(none_as_null=True), deferred=True, deferred_group="article_body"
    )
    web_fetch_attempts: Mapped[int] = mapped_column(server_default=text("0"))
    web_fetch_after: Mapped[str | None] = mapped_column(String(20))
    published_at: Mapped[str | None] = mapped_column(String(20))
    sort_at: Mapped[str] = mapped_column(String(20))
    is_read: Mapped[bool] = mapped_column(default=False)
    saved_at: Mapped[str | None] = mapped_column(String(20))

    @property
    def is_saved(self) -> bool:
        return self.saved_at is not None


class ArticleTranslation(Base):
    __tablename__ = "article_translations"

    article_id: Mapped[int] = mapped_column(
        ForeignKey("articles.id", ondelete="CASCADE"), primary_key=True
    )
    source_hash: Mapped[str] = mapped_column(String(64))
    model: Mapped[str] = mapped_column(String(64))
    translated_content: Mapped[str | None] = mapped_column(Text)
    translated_at: Mapped[str | None] = mapped_column(String(20))
    request_token: Mapped[str | None] = mapped_column(String(32))
    lease_until: Mapped[int | None]


class FeedRefreshBatch(Base):
    __tablename__ = "feed_refresh_batches"

    id: Mapped[str] = mapped_column(String(36), primary_key=True)
    canonical_id: Mapped[str | None] = mapped_column(
        ForeignKey("feed_refresh_batches.id", ondelete="CASCADE")
    )
    active_slot: Mapped[int | None] = mapped_column(unique=True)
    status: Mapped[str] = mapped_column(String(16))


class FeedRefreshSource(Base):
    __tablename__ = "feed_refresh_sources"
    __table_args__ = (Index("ix_feed_refresh_sources_feed_status", "feed_id", "status"),)

    batch_id: Mapped[str] = mapped_column(
        ForeignKey("feed_refresh_batches.id", ondelete="CASCADE"), primary_key=True
    )
    feed_id: Mapped[int] = mapped_column(primary_key=True)
    title: Mapped[str] = mapped_column(String(300))
    status: Mapped[str] = mapped_column(String(20))
    new_articles: Mapped[int] = mapped_column(default=0)
    message: Mapped[str | None] = mapped_column(String(300))


class ArticleFullTextJob(Base):
    __tablename__ = "article_full_text_jobs"
    __table_args__ = (Index("ix_article_full_text_jobs_status", "status", "article_id"),)

    article_id: Mapped[int] = mapped_column(
        ForeignKey("articles.id", ondelete="CASCADE"), primary_key=True
    )
    refresh_id: Mapped[str | None] = mapped_column(ForeignKey("feed_refresh_batches.id"))
    explicit: Mapped[bool] = mapped_column(default=False)
    status: Mapped[str] = mapped_column(String(16))
    message: Mapped[str | None] = mapped_column(String(300))


class MarkAllReadOperation(Base):
    __tablename__ = "mark_all_read_operations"

    operation_id: Mapped[str] = mapped_column(String(36), primary_key=True)
    updated_count: Mapped[int]


def timestamp(value: datetime | None = None) -> str:
    return (value or datetime.now(UTC)).astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def database_url() -> str:
    if configured := os.environ.get("DATABASE_URL"):
        return configured
    path = Path(__file__).resolve().parents[1] / "data" / "reader.sqlite3"
    path.parent.mkdir(parents=True, exist_ok=True)
    return f"sqlite:///{path}"


def make_engine(url: str) -> Engine:
    engine = create_engine(url)
    if engine.dialect.name == "sqlite":

        @event.listens_for(engine, "connect")
        def enable_foreign_keys(connection: sqlite3.Connection, _record: object) -> None:
            connection.execute("PRAGMA foreign_keys = ON")

    return engine
