from concurrent.futures import ThreadPoolExecutor
from threading import Event
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, event, select
from sqlalchemy.exc import InvalidRequestError, OperationalError
from sqlalchemy.orm import Session

from app.database import Article, ArticleTranslation, Feed, Subscription
from app.main import create_app

MARK = "/api/v1/articles/mark-all-read"
DATE = "2026-11-24T00:00:00Z"
WAIT = 8


def add_feed(db, key, *, subscribed):
    row = Feed(url=f"https://example.org/{key}.xml", title=key, description="", fetched_at=DATE)
    db.add(row)
    db.flush()
    if subscribed:
        db.add(Subscription(feed_id=row.id, created_at=DATE))
    return row.id


def add_article(db, feed_id, title, *, saved=False, read=False):
    article = Article(
        feed_id=feed_id,
        title=title,
        summary="",
        body="Original full text.",
        body_is_summary=False,
        body_image_urls=["https://example.org/image.webp"],
        fingerprint="fixture",
        sort_at=DATE,
        saved_at=DATE if saved else None,
        is_read=read,
    )
    db.add(article)
    db.flush()
    return article.id


def test_marks_unread_across_all_sources_pages_and_saved_without_touching_content(database):
    app = create_app(database)
    with Session(app.state.engine) as db, db.begin():
        active = add_feed(db, "active", subscribed=True)
        hidden = add_feed(db, "hidden", subscribed=False)
        for i in range(126):
            add_article(db, active, f"Story {i}")
        add_article(db, active, "Already read", read=True)
        saved = add_article(db, hidden, "Unsubscribed saved article", saved=True)
        db.add(
            ArticleTranslation(
                article_id=saved,
                source_hash="fixture",
                model="mock",
                translated_content="已缓存译文",
                translated_at=DATE,
            )
        )

    key = str(uuid4())
    with TestClient(app) as client:
        assert client.get(f"{MARK}/{key}").status_code == 404
        before = client.get(f"/api/v1/articles/{saved}").raise_for_status().json()
        assert before["is_read"] is False and before["is_saved"]
        expected = {"operation_id": key, "updated_count": 127}
        assert client.post(MARK, json={"operation_id": key}).raise_for_status().json() == expected
        assert client.get(f"{MARK}/{key}").raise_for_status().json() == expected
        assert client.get(f"/api/v1/articles/{saved}").json() == {**before, "is_read": True}
        assert client.get("/api/v1/articles?stream=unread").json()["items"] == []
        with Session(app.state.engine) as db:
            assert db.scalar(select(Article.id).where(Article.is_read.is_(False))) is None

        updated = client.patch(f"/api/v1/articles/{saved}/state", json={"is_read": False})
        assert not updated.raise_for_status().json()["is_read"]
        assert client.post(MARK, json={"operation_id": key}).json() == expected
        assert client.get(f"/api/v1/articles/{saved}").json() == before

    with TestClient(create_app(database)) as restarted:
        assert restarted.get(f"{MARK}/{key}").json() == expected


def test_concurrent_new_article_after_update_boundary_stays_unread(database):
    app = create_app(database)
    engine = app.state.engine
    with Session(engine) as db, db.begin():
        feed_id = add_feed(db, "active", subscribed=True)
        old_id = add_article(db, feed_id, "Present before operation")

    read_applied, release = Event(), Event()
    is_sqlite = engine.dialect.name == "sqlite"
    writer_engine = create_engine(engine.url, connect_args={"timeout": 0}) if is_sqlite else engine

    def block_after_update(_connection, _cursor, statement, *_extra):
        if statement.startswith("UPDATE articles SET is_read="):
            read_applied.set()
            assert release.wait(2 * WAIT)

    def add_new():
        with Session(writer_engine) as db, db.begin():
            return add_article(db, feed_id, "Arrived during operation")

    key = str(uuid4())
    event.listen(engine, "after_cursor_execute", block_after_update)
    try:
        with TestClient(app) as client, ThreadPoolExecutor(max_workers=2) as pool:
            marking = pool.submit(client.post, MARK, json={"operation_id": key})
            try:
                assert read_applied.wait(WAIT)
                writer = pool.submit(add_new)
                if is_sqlite:
                    with pytest.raises(OperationalError, match="database is locked"):
                        writer.result(timeout=WAIT)
                else:
                    new_id = writer.result(timeout=WAIT)
            finally:
                release.set()
            assert marking.result(timeout=WAIT).raise_for_status().json()["updated_count"] == 1
            if is_sqlite:
                new_id = add_new()
            assert client.post(MARK, json={"operation_id": key}).json()["updated_count"] == 1
            assert client.get(f"/api/v1/articles/{old_id}").json()["is_read"]
            assert not client.get(f"/api/v1/articles/{new_id}").json()["is_read"]
    finally:
        event.remove(engine, "after_cursor_execute", block_after_update)
        if is_sqlite:
            writer_engine.dispose()


def test_failed_receipt_write_rolls_back_read_state_and_key(database):
    app = create_app(database)
    with Session(app.state.engine) as db, db.begin():
        feed_id = add_feed(db, "active", subscribed=True)
        article_id = add_article(db, feed_id, "Original unread")

    def fail_receipt(_connection, _cursor, statement, *_rest):
        if statement.startswith("UPDATE mark_all_read_operations SET"):
            raise InvalidRequestError("simulated receipt write failure")

    key = str(uuid4())
    with TestClient(app) as client:
        event.listen(app.state.engine, "before_cursor_execute", fail_receipt)
        try:
            assert client.post(MARK, json={"operation_id": key}).status_code == 503
        finally:
            event.remove(app.state.engine, "before_cursor_execute", fail_receipt)
        assert client.get(f"{MARK}/{key}").status_code == 404
        assert not client.get(f"/api/v1/articles/{article_id}").json()["is_read"]
        assert client.post(MARK, json={"operation_id": key}).json()["updated_count"] == 1
