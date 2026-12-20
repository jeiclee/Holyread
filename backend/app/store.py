from dataclasses import asdict

from sqlalchemy import select, update
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.dialects.sqlite import insert as sqlite_insert
from sqlalchemy.orm import Session

from .database import Article, Feed, Subscription, timestamp
from .fetch import FetchedFeed
from .parser import ParsedArticle, ParsedFeed


def save_feed(
    db: Session, url: str, parsed: ParsedFeed, fetched: FetchedFeed, fetched_at: str
) -> int:
    values = {
        "title": parsed.title,
        "site_url": parsed.site_url,
        "description": parsed.description,
        "fetched_at": fetched_at,
        "etag": fetched.etag,
        "last_modified": fetched.last_modified,
    }
    insert = pg_insert if db.get_bind().dialect.name == "postgresql" else sqlite_insert
    # The upsert holds the feed's write lock until its articles have been saved.
    statement = (
        insert(Feed)
        .values(url=url, **values)
        .on_conflict_do_update(index_elements=[Feed.url], set_=values)
    )
    feed_id = db.execute(statement.returning(Feed.id)).scalar_one()
    store_articles(db, feed_id, parsed.articles, fetched_at)
    return feed_id


def save_subscription(db: Session, feed_id: int) -> None:
    insert = pg_insert if db.get_bind().dialect.name == "postgresql" else sqlite_insert
    db.execute(
        insert(Subscription)
        .values(feed_id=feed_id, created_at=timestamp())
        .on_conflict_do_nothing(index_elements=[Subscription.feed_id])
    )


def store_articles(
    db: Session, feed_id: int, entries: list[ParsedArticle], fetched_at: str
) -> None:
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

    for entry in entries:
        article_id = by_url.get(entry.url) if entry.url else None
        if article_id is None and entry.guid:
            article_id = by_guid.get(entry.guid)
        if article_id is None and not (entry.url or entry.guid):
            article_id = by_text.get(entry.fingerprint)

        fields = asdict(entry)
        if article_id is None:
            article = Article(**fields, feed_id=feed_id, sort_at=entry.published_at or fetched_at)
            db.add(article)
            db.flush()
            article_id = article.id
        else:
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
