from uuid import uuid4

from fastapi.testclient import TestClient

from app.database import Article, ArticleTranslation, Base, Feed, Subscription
from app.fetch import FetchedFeed
from app.main import create_app

FEED_URL = "https://example.org/feed.xml"
API = "/api/v1"


def test_article_flow_and_persistence(database, sample):
    requests = []
    original = sample("rss")
    refreshed = original.replace(b"/new#comments", b"/new-url").replace(
        b"Article &amp; notes", b"Updated article"
    )

    def fetcher(address, etag, last_modified):
        requests.append((address, etag, last_modified))
        if etag == '"updated"':
            return FetchedFeed(address, None, etag, last_modified)
        if etag:
            return FetchedFeed(address, refreshed, '"updated"')
        return FetchedFeed(address, original, '"original"')

    with TestClient(create_app(database, fetcher)) as client:
        assert client.get("/health").json() == {"status": "ok"}
        assert client.get(f"{API}/feeds").json() == []
        payload = {"url": " https://EXAMPLE.org:443/feed.xml#anchor "}
        preview = client.post(f"{API}/feeds/preview", json=payload).json()
        assert preview["articles"][0]["title"] == "Article & notes"
        assert client.get(f"{API}/feeds").json() == []

        feed = client.post(f"{API}/feeds", json=payload).json()
        assert feed["url"] == FEED_URL
        assert client.post(f"{API}/feeds", json=payload).json()["id"] == feed["id"]
        assert client.get(f"{API}/articles").json()["items"] == []
        assert client.post(f"{API}/feeds/{feed['id']}/refresh").status_code == 200

        page = client.get(f"{API}/articles", params={"limit": 1}).json()
        (article,) = page["items"]
        assert "body" not in article
        assert article["feed_title"] == "Fixture Tech"
        assert article["published_at"] == "2026-11-20T09:00:00Z"
        next_page = client.get(f"{API}/articles", params={"cursor": page["next_cursor"]}).json()
        assert next_page["items"][0]["title"] == "Earlier article"
        path = f"{API}/articles/{article['id']}"
        detail = client.get(path).json()
        assert detail["body"] == "First paragraph.\n\nSecond paragraph."
        assert not detail["is_read"]
        assert not detail["is_saved"]

        saved = client.patch(f"{path}/state", json={"is_saved": True}).json()
        assert saved["is_saved"] and not saved["is_read"]
        read = client.patch(f"{path}/state", json={"is_read": True}).json()
        assert read["is_saved"] and read["is_read"]
        assert client.get(f"{API}/articles?stream=unread").json()["items"][0]["id"] != article["id"]

        for _ in range(2):
            assert client.post(f"{API}/feeds/{feed['id']}/refresh").status_code == 200
        filtered = client.get(
            f"{API}/articles", params={"stream": "feed", "feed_id": feed["id"]}
        ).json()["items"]
        assert len(filtered) == 2
        assert filtered[0]["title"] == "Updated article"
        assert filtered[0]["id"] == article["id"]
        assert requests == [
            (FEED_URL, None, None),
            (FEED_URL, None, None),
            (FEED_URL, None, None),
            (FEED_URL, '"original"', None),
            (FEED_URL, '"updated"', None),
        ]

    with TestClient(create_app(database, fetcher)) as restarted:
        (saved_article,) = restarted.get(f"{API}/articles?stream=saved").json()["items"]
        assert saved_article["id"] == article["id"]
        assert saved_article["is_saved"] and saved_article["is_read"]
        unread = restarted.patch(f"{path}/state", json={"is_read": False}).json()
        assert unread["is_saved"] and not unread["is_read"]
        cleared = restarted.patch(f"{path}/state", json={"is_saved": False}).json()
        assert not cleared["is_saved"] and not cleared["is_read"]
        assert restarted.get(f"{API}/articles?stream=saved").json()["items"] == []


def test_errors_have_retryable_context(database):
    with TestClient(create_app(database)) as client:
        for path, status, code in [
            (f"{API}/articles/99", 404, "article_not_found"),
            (f"{API}/articles?cursor=invalid", 422, "invalid_cursor"),
            (f"{API}/articles?limit=101", 422, "invalid_request"),
        ]:
            result = client.get(path)
            assert result.status_code == status
            assert result.json()["code"] == code
            assert result.json()["request_id"] == result.headers["X-Request-ID"]


def test_health_requires_m1_database_schema(empty_database, migrate):
    app = create_app(empty_database)
    try:
        with TestClient(app) as client:
            for revision in (None, "0004"):
                if revision:
                    migrate(revision)
                result = client.get("/health")
                assert result.status_code == 503
                assert result.json()["code"] == "database_unavailable"
                assert result.json()["request_id"] == result.headers["X-Request-ID"]

            migrate("head")
            result = client.get("/health")
            assert result.status_code == 200
            assert result.json() == {"status": "ok"}
    finally:
        app.state.engine.dispose()


def test_legacy_schema_supports_reads_without_starting_refreshes(empty_database):
    def fetch(*_args):
        raise AssertionError("startup must not fetch RSS")

    app = create_app(empty_database, fetch)
    Base.metadata.create_all(
        app.state.engine,
        tables=[
            Feed.__table__,
            Subscription.__table__,
            Article.__table__,
            ArticleTranslation.__table__,
        ],
    )
    with TestClient(app) as client:
        assert client.get("/health").json() == {"status": "ok"}
        assert client.get(f"{API}/articles").json()["items"] == []
        payload = {"operation_id": str(uuid4())}
        for url, body in [
            ("/feeds/refresh", payload),
            ("/articles/mark-all-read", payload),
            ("/articles/1/full-text", None),
            ("/feeds/1/refresh", None),
        ]:
            result = client.post(API + url, json=body)
            assert result.status_code == 503
            assert result.json()["code"] == "m1_schema_required"
    app.state.engine.dispose()
