from dataclasses import asdict

from sqlalchemy import select, update
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.dialects.sqlite import insert as sqlite_insert
from sqlalchemy.orm import Session

from .database import Article, Feed, Subscription, timestamp
from .fetch import FetchedFeed
from .parser import ParsedArticle, ParsedFeed, article_fingerprint


def feed_values(parsed: ParsedFeed, fetched: FetchedFeed, fetched_at: str) -> dict:
    return {
        "title": parsed.title,
        "site_url": parsed.site_url,
        "description": parsed.description,
        "fetched_at": fetched_at,
        "etag": fetched.etag,
        "last_modified": fetched.last_modified,
    }


def save_feed(
    db: Session, url: str, parsed: ParsedFeed, fetched: FetchedFeed, fetched_at: str
) -> int:
    values = feed_values(parsed, fetched, fetched_at)
    # The initial fetch saved no articles. The first refresh needs a full feed response.
    values.update(etag=None, last_modified=None)
    insert = pg_insert if db.get_bind().dialect.name == "postgresql" else sqlite_insert
    statement = (
        insert(Feed).values(url=url, **values).on_conflict_do_nothing(index_elements=[Feed.url])
    )
    feed_id = db.scalar(statement.returning(Feed.id))
    if feed_id is not None:
        return feed_id
    return db.execute(select(Feed.id).where(Feed.url == url)).scalar_one()


def save_refresh(
    db: Session,
    feed_id: int,
    parsed: ParsedFeed | None,
    fetched: FetchedFeed,
    fetched_at: str,
) -> list[int] | None:
    statement = update(Feed).where(Feed.id == feed_id)
    subscription = select(Subscription.feed_id).where(Subscription.feed_id == feed_id)
    statement = statement.where(subscription.exists())
    values = (
        feed_values(parsed, fetched, fetched_at)
        if parsed is not None
        else {"fetched_at": fetched_at}
    )
    if db.execute(statement.values(**values).returning(Feed.id)).scalar_one_or_none() is None:
        return None
    # Lock the feed first to serialize article writes, then keep the subscription through commit.
    if db.scalar(subscription.with_for_update()) is None:
        return None
    if parsed is None:
        return []
    return store_articles(db, feed_id, parsed.articles, fetched_at)


def save_subscription(db: Session, feed_id: int) -> None:
    insert = pg_insert if db.get_bind().dialect.name == "postgresql" else sqlite_insert
    db.execute(
        insert(Subscription)
        .values(feed_id=feed_id, created_at=timestamp())
        .on_conflict_do_nothing(index_elements=[Subscription.feed_id])
    )


def article_update_fields(db: Session, article_id: int, entry: ParsedArticle) -> dict:
    fields = asdict(entry)
    if entry.body_is_summary or not entry.body:
        current = db.execute(
            select(Article.body, Article.body_is_summary)
            .where(Article.id == article_id)
            .with_for_update()
        ).one()
        if current.body and not current.body_is_summary:
            fields.pop("body")
            fields.pop("body_is_summary")
            fields["fingerprint"] = article_fingerprint(entry.title, current.body)
            return fields
    fields["body_image_urls"] = None
    return fields


def store_articles(
    db: Session,
    feed_id: int,
    entries: list[ParsedArticle],
    fetched_at: str,
) -> list[int]:
    rows = db.execute(
        select(Article.id, Article.url, Article.guid, Article.fingerprint)
        .where(Article.feed_id == feed_id)
        .order_by(Article.id.desc())
    )
    by_url: dict[str, int] = {}
    by_guid: dict[str, int] = {}
    by_text: dict[str, int] = {}
    for article_id, url, guid, fingerprint in rows:
        if url:
            by_url[url] = article_id
        if guid:
            by_guid[guid] = article_id
        by_text[fingerprint] = article_id

    inserted = []
    for entry in entries:
        article_id = by_url.get(entry.url) if entry.url else None
        if article_id is None and entry.guid:
            article_id = by_guid.get(entry.guid)
        if article_id is None and not (entry.url or entry.guid):
            article_id = by_text.get(entry.fingerprint)

        if article_id is None:
            article = Article(
                **asdict(entry), feed_id=feed_id, sort_at=entry.published_at or fetched_at
            )
            db.add(article)
            db.flush()
            article_id = article.id
            inserted.append(article_id)
        else:
            fields = article_update_fields(db, article_id, entry)
            if entry.published_at:
                fields["sort_at"] = entry.published_at
            else:
                # Preserve a known date when the feed omits it in a later fetch.
                fields.pop("published_at")
            db.execute(update(Article).where(Article.id == article_id).values(**fields))

        if entry.url:
            by_url[entry.url] = article_id
        if entry.guid:
            by_guid[entry.guid] = article_id
        by_text[entry.fingerprint] = article_id
    return inserted
