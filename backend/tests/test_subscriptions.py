from concurrent.futures import ThreadPoolExecutor
from threading import Barrier

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import MetaData, Table
from sqlalchemy.exc import IntegrityError

from app.database import make_engine
from app.fetch import FetchedFeed
from app.main import create_app

API = "/api/v1"
FEED_URL = "https://example.org/feed.xml"
DATE = "2026-11-20T09:00:00Z"


def test_migration_preserves_existing_library(empty_database, migrate):
    migrate("0002")
    engine = make_engine(empty_database)
    metadata = MetaData()
    feeds, articles, translations = (
        Table(name, metadata, autoload_with=engine)
        for name in ("feeds", "articles", "article_translations")
    )
    with engine.begin() as connection:
        connection.execute(
            feeds.insert(),
            [
                dict(
                    id=i,
                    url=f"{FEED_URL}?id={i}",
                    title=f"Feed {i}",
                    description="",
                    fetched_at=DATE,
                )
                for i in (1, 2)
            ],
        )
        connection.execute(
            articles.insert(),
            [
                dict(
                    id=i,
                    feed_id=1 if i <= 17 else 2,
                    fingerprint=str(i),
                    title=f"Article {i}",
                    summary="Summary",
                    body="Article body",
                    body_is_summary=False,
                    sort_at=DATE,
                    is_read=i % 2 == 0,
                    saved_at=DATE if i % 3 == 0 else None,
                )
                for i in range(1, 35)
            ],
        )
        connection.execute(
            translations.insert().values(
                article_id=6,
                source_hash="6",
                model="qwen-mt-flash",
                translated_content="中文译文",
                translated_at=DATE,
            )
        )
        original = [
            connection.execute(table.select().order_by(key)).all()
            for table, key in (
                (feeds, feeds.c.id),
                (articles, articles.c.id),
                (translations, translations.c.article_id),
            )
        ]

    migrate("0003")
    subscriptions = Table("subscriptions", MetaData(), autoload_with=engine)
    with engine.connect() as connection:
        assert connection.execute(
            subscriptions.select().order_by(subscriptions.c.feed_id)
        ).scalars().all() == [1, 2]
        for (table, key), before in zip(
            (
                (feeds, feeds.c.id),
                (articles, articles.c.id),
                (translations, translations.c.article_id),
            ),
            original,
            strict=True,
        ):
            assert connection.execute(table.select().order_by(key)).all() == before
    for feed_id in (1, 99):
        with pytest.raises(IntegrityError), engine.begin() as connection:
            connection.execute(subscriptions.insert().values(feed_id=feed_id, created_at=DATE))
    engine.dispose()


def test_subscription_lifecycle_preserves_articles_and_translation(database, sample):
    rss = sample("rss")
    fetches = []
    translations = []

    def fetcher(url, etag, last_modified):
        fetches.append(url)
        return FetchedFeed(url, None if etag else rss, '"original"', last_modified)

    class Translator:
        def translate(self, source: str) -> str:
            translations.append(source)
            return "中文译文"

    app = create_app(database, fetcher, translation_provider=Translator())
    with TestClient(app) as client:

        def articles(stream, **params):
            response = client.get(f"{API}/articles", params={"stream": stream, **params})
            assert response.status_code == 200
            return response.json()["items"]

        url_payload = {"url": FEED_URL}
        assert client.post(f"{API}/feeds/preview", json=url_payload).status_code == 200
        assert client.get(f"{API}/feeds").json() == []
        feed = client.post(f"{API}/feeds", json=url_payload).json()
        feed_id = feed["id"]
        subscription = f"{API}/subscriptions/{feed_id}"
        assert client.post(f"{API}/feeds", json=url_payload).json() == feed
        assert client.put(subscription).json() == feed
        assert client.get(f"{API}/feeds").json() == [feed]
        assert not articles("all")
        refreshed = client.post(f"{API}/feeds/{feed_id}/refresh").json()

        first, second = articles("all")
        detail = f"{API}/articles/{first['id']}"
        assert (
            client.patch(f"{detail}/state", json={"is_read": True, "is_saved": True}).status_code
            == 200
        )
        before = client.post(f"{detail}/translate").json()
        assert before["translated_content"] == "中文译文"
        assert [item["id"] for item in articles("unread")] == [second["id"]]

        for _ in range(2):
            response = client.delete(subscription)
            assert response.status_code == 204 and not response.content
        assert client.get(f"{API}/feeds").json() == []
        assert articles("all") == articles("unread") == []
        assert [item["id"] for item in articles("feed", feed_id=feed_id)] == [
            first["id"],
            second["id"],
        ]
        (saved,) = articles("saved")
        assert saved["id"] == first["id"] and saved["is_read"] and saved["is_saved"]
        assert client.get(detail).json()["translation"]["translated_content"] == "中文译文"
        assert client.post(f"{detail}/translate").json() == {**before, "cached": True}

        assert client.post(f"{API}/feeds/{feed_id}/refresh").status_code == 404
        assert client.get(f"{API}/feeds").json() == []
        assert client.post(f"{API}/feeds", json=url_payload).json() == refreshed
        assert articles("all") == [saved, second]
        assert client.delete(subscription).status_code == 204
        assert client.put(subscription).json() == refreshed
        assert client.get(f"{API}/feeds").json() == [refreshed]
        assert client.put(f"{API}/subscriptions/999").status_code == 404
        assert fetches == [FEED_URL] * 3
        assert len(translations) == 1


def test_concurrent_manual_add_keeps_one_subscription(database, sample):
    rss = sample("rss")
    both_fetching = Barrier(2, timeout=5)

    def fetcher(url, _etag, _last_modified):
        both_fetching.wait()
        return FetchedFeed(url, rss)

    with TestClient(create_app(database, fetcher)) as client, ThreadPoolExecutor(2) as executor:
        requests = [
            executor.submit(client.post, f"{API}/feeds", json={"url": FEED_URL}) for _ in range(2)
        ]
        first, second = [request.result(timeout=10) for request in requests]
        assert first.status_code == second.status_code == 200
        assert first.json()["id"] == second.json()["id"]
        assert len(client.get(f"{API}/feeds").json()) == 1
        assert client.get(f"{API}/articles").json()["items"] == []
