from concurrent.futures import ThreadPoolExecutor
from threading import Event
from time import monotonic, sleep
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.database import Article, ArticleFullTextJob, Feed, Subscription
from app.feed_refresh import run_source, start_refresh
from app.fetch import FeedError, FetchedFeed
from app.main import create_app

API = "/api/v1"
REFRESH = f"{API}/feeds/refresh"
OLD_DATE = "2000-01-01T00:00:00Z"
WAIT_SECONDS = 8


@pytest.fixture(autouse=True)
def no_feed_spacing(monkeypatch):
    monkeypatch.setattr("app.feed_refresh.FEED_SPACING_SECONDS", 0)


def source(app, title, *, subscribed=True, etag=None):
    with Session(app.state.engine) as db, db.begin():
        feed = Feed(
            url=f"https://example.org/{title}.xml",
            title=title,
            description="",
            fetched_at=OLD_DATE,
            etag=etag,
        )
        db.add(feed)
        db.flush()
        if subscribed:
            db.add(Subscription(feed_id=feed.id, created_at=OLD_DATE))
        return feed.id


def refresh(client, key=None):
    key = key or str(uuid4())
    response = client.post(REFRESH, json={"operation_id": key})
    response.raise_for_status()
    return response.json()


def receipt(client, key, *, terminal=True):
    deadline = monotonic() + WAIT_SECONDS
    while True:
        response = client.get(f"{REFRESH}/{key}")
        response.raise_for_status()
        result = response.json()
        if not terminal or result["status"] in ("completed", "failed"):
            return result
        if monotonic() >= deadline:
            pytest.fail(f"Refresh stayed in {result['status']}")
        sleep(0.01)


def test_startup_never_resumes_rss_and_retains_committed_source_results(
    database, sample, monkeypatch
):
    called = Event()

    def fetch(*_args):
        called.set()
        raise AssertionError("startup must not fetch RSS")

    app = create_app(database, fetch)
    source(app, "earlier")
    source(app, "interrupted")
    not_requested = source(app, "never")
    # The active batch contains earlier and interrupted only.
    with Session(app.state.engine) as db:
        db.delete(db.get(Subscription, not_requested))
        db.commit()
        batch, _ = start_refresh(db, uuid4())

    stop = Event()

    def first_source(url, *_args):
        return FetchedFeed(url, sample("rss"))

    # Commit exactly one source result and leave the next source unfinished.
    run_source(app.state.engine, first_source, str(batch.id), batch.sources[0].feed_id, stop)
    monkeypatch.setenv("RSS_REFRESH_INTERVAL_SECONDS", "1")

    restarted = create_app(database, fetch)
    with TestClient(restarted) as client:
        result = receipt(client, str(batch.id))
        assert result["status"] == "failed"
        assert result["new_articles"] == 2
        assert result["successful_sources"] == 1
        assert result["completed_sources"] == result["total_sources"] == 2
        assert [item["status"] for item in result["sources"]] == ["updated", "failed"]
        assert result["sources"][1]["message"]
        assert client.get("/health").is_success
        assert not called.wait(1.1)


def test_reports_each_real_outcome_without_fetching_unsubscribed_sources(database, sample):
    requests = []

    def fetch(url, etag, last_modified):
        requests.append((url, etag, last_modified))
        if url.endswith("/failed.xml"):
            raise FeedError("feed_timeout", "模拟超时", 504)
        if url.endswith("/unchanged.xml"):
            return FetchedFeed(url, None, etag, last_modified)
        return FetchedFeed(url, sample("rss"), '"fixture"')

    app = create_app(database, fetch)
    updated = source(app, "updated")
    zero = source(app, "zero")
    unchanged = source(app, "unchanged", etag='"fixture"')
    failed = source(app, "failed")
    source(app, "unsubscribed", subscribed=False)

    with TestClient(app) as client:
        client.post(f"{API}/feeds/{zero}/refresh").raise_for_status()
        requests.clear()
        queued = refresh(client)
        assert queued["status"] == "queued"
        finished = receipt(client, queued["id"])
        assert finished["status"] == "completed"
        assert finished["successful_sources"] == 3
        assert finished["completed_sources"] == finished["total_sources"] == 4
        assert finished["new_articles"] == 2
        assert [item["feed_id"] for item in finished["sources"]] == [
            updated,
            zero,
            unchanged,
            failed,
        ]
        assert [item["status"] for item in finished["sources"]] == [
            "updated",
            "no_new_articles",
            "not_modified",
            "failed",
        ]
        assert finished["sources"][-1]["message"] == "模拟超时"
        assert [url for url, *_ in requests] == [
            "https://example.org/updated.xml",
            "https://example.org/zero.xml",
            "https://example.org/unchanged.xml",
            "https://example.org/failed.xml",
        ]
        assert requests[2][1] == '"fixture"'
        assert refresh(client, queued["id"]) == finished
        assert len(requests) == 4


def test_empty_subscriptions_finish_without_network(database):
    def fetch(*_args):
        raise AssertionError("empty subscription set must not touch RSS")

    with TestClient(create_app(database, fetch)) as client:
        result = refresh(client)
        assert result["status"] == "completed" and result["sources"] == []
        assert result["new_articles"] == result["total_sources"] == 0
        assert receipt(client, result["id"]) == result
        assert client.get(f"{REFRESH}/{uuid4()}").status_code == 404


def test_parallel_requests_and_replayed_alias_do_not_start_a_second_round(database, sample):
    entered, release = Event(), Event()
    calls = []

    def fetch(url, *_args):
        calls.append(url)
        entered.set()
        assert release.wait(WAIT_SECONDS)
        return FetchedFeed(url, sample("rss"))

    app = create_app(database, fetch)
    feed_id = source(app, "only")
    operation, another = str(uuid4()), str(uuid4())
    with TestClient(app) as client, ThreadPoolExecutor(max_workers=2) as pool:
        first = pool.submit(refresh, client, operation)
        try:
            assert entered.wait(WAIT_SECONDS)
            assert receipt(client, operation, terminal=False)["status"] == "running"
            assert refresh(client, operation)["id"] == operation
            assert refresh(client, another)["id"] == operation
            assert client.post(f"{API}/feeds/{feed_id}/refresh").status_code == 409
        finally:
            release.set()
        assert first.result(timeout=WAIT_SECONDS)["id"] == operation
        assert receipt(client, operation)["new_articles"] == 2
        assert receipt(client, another) == receipt(client, operation)
        assert refresh(client, another) == receipt(client, operation)
    assert len(calls) == 1


@pytest.mark.parametrize("single", [False, True])
def test_unsubscribe_during_fetch_discards_results_even_if_resubscribed(database, sample, single):
    entered, release = Event(), Event()

    def fetch(url, *_args):
        entered.set()
        assert release.wait(WAIT_SECONDS)
        return FetchedFeed(url, sample("rss"))

    app = create_app(database, fetch)
    feed_id = source(app, "during")
    with TestClient(app) as client, ThreadPoolExecutor(max_workers=1) as pool:
        request = (
            pool.submit(client.post, f"{API}/feeds/{feed_id}/refresh")
            if single
            else pool.submit(refresh, client)
        )
        try:
            assert entered.wait(WAIT_SECONDS)
            assert client.delete(f"{API}/subscriptions/{feed_id}").status_code == 204
            assert client.put(f"{API}/subscriptions/{feed_id}").status_code == 200
        finally:
            release.set()
        result = request.result(timeout=WAIT_SECONDS)
        if single:
            assert result.status_code == 404
        else:
            assert receipt(client, result["id"])["sources"][0]["status"] == "skipped"
        assert client.get(f"{API}/articles").json()["items"] == []
    with Session(app.state.engine) as db:
        assert db.get(Feed, feed_id).fetched_at == OLD_DATE
        assert list(db.scalars(select(ArticleFullTextJob))) == []


@pytest.mark.parametrize("single", [False, True])
def test_every_new_article_is_linked_but_only_fetchable_articles_are_queued(
    database, sample, monkeypatch, single
):
    monkeypatch.setattr("app.article_content.MAX_PENDING_JOBS", 1)
    items = sample("rss").replace(
        b"</channel>",
        b'<item><title>No source URL</title><guid isPermaLink="false">no-link</guid>'
        b"<description>Summary without link.</description></item></channel>",
    )

    def fetch(url, *_args):
        return FetchedFeed(url, items)

    app = create_app(database, fetch)
    feed_id = source(app, "history")
    with Session(app.state.engine) as db, db.begin():
        db.add(
            Article(
                feed_id=feed_id,
                guid="old",
                url="https://example.org/old",
                title="Old article",
                fingerprint="old",
                summary="old",
                body="old",
                body_is_summary=True,
                sort_at=OLD_DATE,
            )
        )
    with TestClient(app) as client:
        if single:
            client.post(f"{API}/feeds/{feed_id}/refresh").raise_for_status()
        else:
            batch = refresh(client)
            assert receipt(client, batch["id"])["new_articles"] == 3
        articles = {
            row["title"]: row["id"] for row in client.get(f"{API}/articles").json()["items"]
        }
        expected = {
            articles["Article & notes"]: "completed",
            articles["Earlier article"]: "queued",
            articles["No source URL"]: "failed",
        }
        historical = articles["Old article"]
        for article_id, status in expected.items():
            result = client.get(f"{API}/articles/{article_id}/full-text").raise_for_status().json()
            assert result["status"] == status
            assert bool(result["message"]) == (status == "failed")
        assert client.get(f"{API}/articles/{historical}/full-text").status_code == 404
        items = items.replace(b"Summary only.", b"Corrected summary.")
        assert receipt(client, refresh(client)["id"])["new_articles"] == 0
        assert client.get(f"{API}/articles/{historical}/full-text").status_code == 404
    with Session(app.state.engine) as db:
        jobs = list(db.scalars(select(ArticleFullTextJob)))
        assert {job.article_id: job.status for job in jobs} == expected
        (refresh_id,) = {job.refresh_id for job in jobs}
        assert refresh_id and (single or refresh_id == batch["id"])
        assert all(not job.explicit for job in jobs)


def test_subscription_preview_and_add_do_not_import_articles_or_prime_conditionals(
    database, sample
):
    calls = []

    def fetch(url, etag, modified):
        calls.append((etag, modified))
        return FetchedFeed(url, sample("rss"), '"fixture"', "Tue, 24 Nov 2026 07:00:00 GMT")

    app = create_app(database, fetch)
    with TestClient(app) as client:
        payload = {"url": "https://example.org/custom.xml"}
        assert client.post(f"{API}/feeds/preview", json=payload).json()["articles"]
        added = client.post(f"{API}/feeds", json=payload).raise_for_status().json()
        assert client.get(f"{API}/articles").json()["items"] == []
        client.post(f"{API}/feeds/{added['id']}/refresh").raise_for_status()
        assert len(client.get(f"{API}/articles").json()["items"]) == 2
    assert calls == [(None, None)] * 3


def test_failed_batch_does_not_report_success(database):
    def fetch(*_args):
        raise FeedError("feed_timeout", "模拟超时", 504)

    app = create_app(database, fetch)
    source(app, "failed")
    with TestClient(app) as client:
        result = receipt(client, refresh(client)["id"])
        assert result["status"] == "failed"
        assert result["completed_sources"] == result["total_sources"] == 1
        assert result["successful_sources"] == result["new_articles"] == 0
