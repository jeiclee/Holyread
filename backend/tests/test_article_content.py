from pathlib import Path
from threading import Event

import pytest
from alembic import command
from alembic.config import Config
from fastapi.testclient import TestClient
from sqlalchemy import MetaData, Table, event, select
from sqlalchemy.orm import Session

from app.article_content import MAX_ATTEMPTS, run_article_cycle, run_article_loop
from app.article_page import extract_article
from app.database import Article, ArticleFullTextJob, make_engine, timestamp
from app.fetch import FeedError, FetchedFeed, FetchedResource
from app.main import create_app

FEED_URL = "https://example.org/feed.xml"
ARTICLE_URL = "https://example.org/earlier"
OLD_DATE = "2000-01-01T00:00:00Z"
RSS_FULL = (
    b"<content:encoded><![CDATA[<p>Full text supplied by the publisher.</p>]]></content:encoded>"
)
SUMMARY = b"<description><![CDATA[<p>Summary only.</p>]]></description>"
WAIT_SECONDS = 10


@pytest.fixture
def reader(database, sample, monkeypatch):
    monkeypatch.setattr("app.article_content.REQUEST_SPACING_SECONDS", 0)
    messages = []
    rss = {"body": sample("rss")}

    def fetch(url, _etag, _last_modified):
        return FetchedFeed(url, rss["body"])

    class Translator:
        def translate(self, text):
            messages.append(text)
            return "模拟译文"

    app = create_app(database, fetch, translation_provider=Translator())
    yield app, rss, messages
    app.state.engine.dispose()


def add_feed(client):
    response = client.post("/api/v1/feeds", json={"url": FEED_URL})
    assert response.status_code == 200
    feed_id = response.json()["id"]
    client.post(f"/api/v1/feeds/{feed_id}/refresh").raise_for_status()
    return feed_id


def article_id(client, title="Earlier article"):
    items = client.get("/api/v1/articles").json()["items"]
    return next(item["id"] for item in items if item["title"] == title)


def from_web(url, article_html):
    return extract_article(FetchedResource(url, article_html, {"Content-Type": "text/html"}))


def test_fills_summary_only_and_keeps_reading_state(reader, article_html):
    app, _, messages = reader
    requested = []

    def extract(url):
        requested.append(url)
        return from_web(url, article_html)

    with TestClient(app) as client:
        add_feed(client)
        path = f"/api/v1/articles/{article_id(client)}"
        initial = client.get(path).json()
        assert initial["body"] == "Summary only."
        assert initial["body_is_summary"] is True
        assert client.patch(f"{path}/state", json={"is_saved": True, "is_read": True}).is_success
        original = client.post(f"{path}/translate").json()
        assert original["cached"] is False
        assert "Summary only." in messages[-1]

        run_article_cycle(app.state.engine, extract, Event())
        detail = client.get(path).json()
        assert detail["body_is_summary"] is False
        assert "Researchers in the field" in detail["body"]
        assert detail["image_urls"][0] == "https://example.org/images/lake.jpg?size=full"
        assert detail["summary"] == "Summary only."
        assert detail["is_read"] and detail["is_saved"]
        assert detail["translation"] is None
        assert client.post(f"{path}/translate").json()["cached"] is False
        assert "Researchers in the field" in messages[-1]
        assert client.post(f"{path}/translate").json()["cached"] is True

    assert requested == [ARTICLE_URL]
    assert len(messages) == 2


def test_refresh_keeps_web_body_until_rss_supplies_full_text(reader, article_html):
    app, rss, _ = reader
    requested = []

    def extract(url):
        requested.append(url)
        return from_web(url, article_html)

    with TestClient(app) as client:
        feed_id = add_feed(client)
        path = f"/api/v1/articles/{article_id(client)}"
        run_article_cycle(app.state.engine, extract, Event())
        extracted = client.get(path).json()
        assert client.post(f"/api/v1/feeds/{feed_id}/refresh").is_success
        run_article_cycle(app.state.engine, extract, Event())
        assert client.get(path).json() == extracted

        rss["body"] = rss["body"].replace(SUMMARY, SUMMARY + RSS_FULL)
        assert client.post(f"/api/v1/feeds/{feed_id}/refresh").is_success
        run_article_cycle(app.state.engine, extract, Event())
        latest = client.get(path).json()
        assert latest["body"] == "Full text supplied by the publisher."
        assert latest["body_is_summary"] is False
        assert latest["image_urls"] == []
        assert len(client.get("/api/v1/articles").json()["items"]) == 2
    assert requested == [ARTICLE_URL]


def test_article_failure_retains_summary_and_limits_durable_retries(reader, database):
    app, _, _ = reader
    requested = []

    def extract(url):
        requested.append(url)
        raise FeedError("feed_timeout", "模拟超时", 504)

    with TestClient(app) as client:
        add_feed(client)
        target = article_id(client)
        for attempt in range(1, MAX_ATTEMPTS + 1):
            restarted_engine = make_engine(database)
            try:
                run_article_cycle(restarted_engine, extract, Event())
                run_article_cycle(restarted_engine, extract, Event())
                assert requested == [ARTICLE_URL] * attempt
                with Session(restarted_engine) as db:
                    row = db.get(Article, target)
                    assert row.web_fetch_attempts == attempt
                    if attempt < MAX_ATTEMPTS:
                        assert row.web_fetch_after > timestamp()
                        row.web_fetch_after = OLD_DATE
                        db.commit()
            finally:
                restarted_engine.dispose()
        detail = client.get(f"/api/v1/articles/{target}").json()
        assert detail["body"] == "Summary only."
        assert detail["body_is_summary"] is True
        assert detail["image_urls"] == []
        assert client.get(f"/api/v1/articles/{target}/full-text").json()["status"] == "failed"


def test_restart_resumes_claimed_job_with_persisted_retry_budget(reader, article_html):
    app, _, _ = reader
    with TestClient(app) as client:
        add_feed(client)
        target = article_id(client)
    with Session(app.state.engine) as db, db.begin():
        job = db.get(ArticleFullTextJob, target)
        article = db.get(Article, target)
        job.status = "running"
        article.web_fetch_attempts = 1
        article.web_fetch_after = OLD_DATE

    calls = []

    def extract(url):
        calls.append(url)
        return from_web(url, article_html)

    engine = make_engine(app.state.engine.url)
    try:
        run_article_cycle(engine, extract, Event())
        run_article_cycle(engine, extract, Event())
        with Session(engine) as db:
            assert db.get(ArticleFullTextJob, target).status == "completed"
            assert db.get(Article, target).web_fetch_attempts == 2
    finally:
        engine.dispose()
    assert calls == [ARTICLE_URL]


def test_full_text_queue_limit_rolls_back_automatic_ingestion(reader, monkeypatch):
    app, _, _ = reader
    monkeypatch.setattr("app.article_content.MAX_PENDING_JOBS", 0)
    with TestClient(app) as client:
        feed = client.post("/api/v1/feeds", json={"url": FEED_URL}).raise_for_status().json()
        response = client.post(f"/api/v1/feeds/{feed['id']}/refresh")
        assert response.status_code == 503
        assert response.json()["code"] == "full_text_queue_full"
        assert client.get("/api/v1/articles").json()["items"] == []
        assert client.get("/api/v1/feeds").json() == [feed]


def test_complete_rss_body_never_needs_to_fetch_the_origin(reader):
    app, _, _ = reader
    with TestClient(app) as client:
        add_feed(client)
        path = f"/api/v1/articles/{article_id(client, 'Article & notes')}/full-text"
        assert client.get(path).raise_for_status().json()["status"] == "completed"
        assert client.post(path).raise_for_status().json()["status"] == "completed"
        assert client.get(path).json()["status"] == "completed"


@pytest.mark.parametrize("stop_phase", ["download", "fetcher", "write"])
def test_shutdown_does_not_use_the_last_article_retry(reader, article_html, stop_phase):
    app, _, _ = reader
    engine = app.state.engine
    stop = Event()

    def extract(url):
        if stop_phase != "write":
            stop.set()
        if stop_phase == "fetcher":
            raise FeedError("article_fetch_stopped", "正文抓取已停止。")
        return from_web(url, article_html)

    def stop_before_commit(_connection, _cursor, statement, *_other):
        values = statement.split(" WHERE ", 1)[0]
        if values.startswith("UPDATE articles SET ") and "body=" in values:
            stop.set()

    with TestClient(app) as client:
        add_feed(client)
        target = article_id(client)
        with Session(engine) as db:
            article = db.get(Article, target)
            article.web_fetch_attempts = MAX_ATTEMPTS - 1
            article.web_fetch_after = OLD_DATE
            db.commit()

        if stop_phase == "write":
            event.listen(engine, "after_cursor_execute", stop_before_commit)
        try:
            run_article_cycle(engine, extract, stop)
        finally:
            if stop_phase == "write":
                event.remove(engine, "after_cursor_execute", stop_before_commit)

        assert stop.is_set()
        with Session(engine) as db:
            article = db.get(Article, target)
            assert article.web_fetch_attempts == MAX_ATTEMPTS - 1
            assert article.web_fetch_after is None or article.web_fetch_after <= timestamp()
        path = f"/api/v1/articles/{target}"
        assert client.get(path).json()["body_is_summary"] is True
        assert client.get(path).json()["image_urls"] == []

        run_article_cycle(engine, lambda url: from_web(url, article_html), Event())
        detail = client.get(path).json()
        assert detail["body_is_summary"] is False
        assert detail["image_urls"]
        with Session(engine) as db:
            assert db.get(Article, target).web_fetch_attempts == MAX_ATTEMPTS


def test_failure_does_not_block_the_next_article(reader, article_html):
    app, rss, _ = reader
    rss["body"] = rss["body"].replace(
        b"<content:encoded><![CDATA[<p>First paragraph.</p><script>bad()</script>"
        b"<p>Second paragraph.</p>]]></content:encoded>",
        b"",
    )
    requested = []

    def extract(url):
        requested.append(url)
        if url.endswith("/new"):
            raise FeedError("invalid_html", "模拟无效网页")
        return from_web(url, article_html)

    with TestClient(app) as client:
        add_feed(client)
        run_article_cycle(app.state.engine, extract, Event())
        failed = client.get(f"/api/v1/articles/{article_id(client, 'Article & notes')}").json()
        successful = client.get(f"/api/v1/articles/{article_id(client)}").json()
    assert failed["body"] == "Short summary" and failed["body_is_summary"]
    assert not successful["body_is_summary"]
    assert requested == ["https://example.org/new", ARTICLE_URL]


def test_new_rss_body_wins_if_it_arrives_during_web_fetch(reader, article_html):
    app, rss, _ = reader

    with TestClient(app) as client:
        feed_id = add_feed(client)
        target = article_id(client)

        def extract(url):
            rss["body"] = rss["body"].replace(SUMMARY, SUMMARY + RSS_FULL)
            assert client.post(f"/api/v1/feeds/{feed_id}/refresh").is_success
            return from_web(url, article_html)

        run_article_cycle(app.state.engine, extract, Event())
        detail = client.get(f"/api/v1/articles/{target}").json()
    assert detail["body"] == "Full text supplied by the publisher."
    assert detail["image_urls"] == []


def test_resubscribing_does_not_requeue_history_and_manual_request_can_fetch_after_unsubscribe(
    reader, article_html
):
    app, _, _ = reader
    requested = []

    with TestClient(app) as client:
        feed_id = add_feed(client)
        target = article_id(client)
        endpoint = f"/api/v1/subscriptions/{feed_id}"
        path = f"/api/v1/articles/{target}"
        assert client.delete(endpoint).status_code == 204

        def extract(url):
            requested.append(url)
            return from_web(url, article_html)

        run_article_cycle(app.state.engine, extract, Event())
        assert requested == []
        assert client.put(endpoint).is_success
        run_article_cycle(app.state.engine, extract, Event())
        assert requested == []
        assert client.delete(endpoint).status_code == 204
        assert client.post(f"{path}/full-text").json()["status"] == "queued"
        run_article_cycle(app.state.engine, extract, Event())
        assert requested == [ARTICLE_URL]
        assert client.get(f"{path}/full-text").json()["status"] == "completed"
        assert client.get(path).json()["image_urls"]


def test_late_automatic_full_text_is_discarded_after_unsubscribe(reader, article_html):
    app, _, _ = reader
    with TestClient(app) as client:
        feed_id = add_feed(client)
        target = article_id(client)
        endpoint = f"/api/v1/subscriptions/{feed_id}"

        def extract(url):
            assert client.delete(endpoint).status_code == 204
            assert client.put(endpoint).is_success
            return from_web(url, article_html)

        run_article_cycle(app.state.engine, extract, Event())
        path = f"/api/v1/articles/{target}"
        assert client.get(f"{path}/full-text").json()["status"] == "failed"
        assert client.get(path).json()["body"] == "Summary only."


def test_web_fetch_runs_separately_from_rss_and_api(reader, monkeypatch, article_html):
    app, _, _ = reader
    with TestClient(app) as client:
        feed_id = add_feed(client)

    started, rss_finished, release = Event(), Event(), Event()

    def web_extract(url):
        started.set()
        assert release.wait(WAIT_SECONDS)
        return from_web(url, article_html)

    def rss_fetch(url, _etag, _last_modified):
        assert started.wait(WAIT_SECONDS)
        rss_finished.set()
        return FetchedFeed(url, None)

    app.state.fetch = rss_fetch
    app.state.extract = web_extract
    monkeypatch.setattr("app.main.run_article_loop", run_article_loop)
    with TestClient(app) as client:
        try:
            assert started.wait(WAIT_SECONDS)
            assert not rss_finished.is_set()
            assert client.get("/health").json() == {"status": "ok"}
            assert client.post(f"/api/v1/feeds/{feed_id}/refresh").is_success
            assert rss_finished.is_set()
            assert len(client.get("/api/v1/articles").json()["items"]) == 2
        finally:
            release.set()


def test_web_content_migration_preserves_article_and_translation(empty_database, migrate):
    migrate("0004")
    engine = make_engine(empty_database)
    schema = MetaData()
    feeds = Table("feeds", schema, autoload_with=engine)
    articles = Table("articles", schema, autoload_with=engine)
    translations = Table("article_translations", schema, autoload_with=engine)
    with engine.begin() as db:
        db.execute(
            feeds.insert(),
            dict(id=1, url=FEED_URL, title="Feed", description="", fetched_at=OLD_DATE),
        )
        db.execute(
            articles.insert(),
            dict(
                id=2,
                feed_id=1,
                fingerprint="original",
                title="Original",
                summary="Summary",
                body="Original body",
                body_is_summary=True,
                sort_at=OLD_DATE,
                is_read=True,
                saved_at=OLD_DATE,
            ),
        )
        db.execute(
            translations.insert(),
            dict(
                article_id=2,
                source_hash="original",
                model="mock",
                translated_content="已有译文",
                translated_at=OLD_DATE,
            ),
        )
        before = [db.execute(table.select()).all() for table in (feeds, articles, translations)]

    migrate("0005")
    with Session(engine) as db:
        article = db.scalar(select(Article).where(Article.id == 2))
        assert article.body == "Original body"
        assert article.web_fetch_attempts == 0
        assert article.web_fetch_after is None
        assert article.body_image_urls is None
        assert article.is_read and article.saved_at == OLD_DATE

    config = Config(Path(__file__).parents[1] / "alembic.ini")
    command.downgrade(config, "0004")
    with engine.connect() as db:
        assert [
            db.execute(table.select()).all() for table in (feeds, articles, translations)
        ] == before
    engine.dispose()
