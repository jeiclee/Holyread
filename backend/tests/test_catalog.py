from pathlib import Path

import pytest
from alembic import command
from alembic.config import Config
from fastapi.testclient import TestClient
from sqlalchemy import MetaData, inspect, select, text
from sqlalchemy.orm import Session

from app.database import Feed, make_engine
from app.fetch import FetchedFeed
from app.main import create_app

API = "/api/v1"
CATALOG = f"{API}/catalog/feeds"
DATE = "2026-11-20T09:00:00Z"


@pytest.fixture
def catalog_client(database, sample):
    rss = sample("rss")

    def fetcher(url, _etag, _last_modified):
        return FetchedFeed(url, rss)

    app = create_app(database, fetcher)
    with Session(app.state.engine) as session, session.begin():
        sources = [
            dict(
                id=1,
                title="Harbor Science RSS",
                is_catalog_visible=True,
                catalog_name="北岸科学",
                catalog_description="从海岸阅读科学。",
                category="Science",
                keywords="海洋观测\nDeep Sea\n\n Marine_Notes ",
                country="CN",
                language="zh-CN",
                icon_url="https://example.test/icon.png",
            ),
            dict(
                id=2,
                title="Alpine Radio",
                is_catalog_visible=True,
                category="News",
                keywords="海洋观测\nMountain Climate",
            ),
            dict(
                id=3,
                title="Private Harbor Feed",
                is_catalog_visible=False,
                catalog_name="北岸科学私人订阅",
                category="Science",
                keywords="海洋观测\nDeep Sea",
            ),
            dict(id=4, title="Legacy Harbor Feed"),
            dict(id=5, title="ALPINE RADIO", is_catalog_visible=True, category="Science"),
        ]
        session.add_all(
            Feed(
                url=f"https://example.test/feed/{source['id']}",
                description="Publisher description.",
                fetched_at=DATE,
                **source,
            )
            for source in sources
        )
    with TestClient(app) as client:
        yield client
    app.state.engine.dispose()


def catalog(client, **params):
    response = client.get(CATALOG, params=params)
    assert response.status_code == 200
    return response.json()


def test_only_visible_feeds_with_catalog_and_fallback_fields(catalog_client):
    private = catalog_client.post(f"{API}/feeds", json={"url": "https://example.test/feed/3"})
    assert private.status_code == 200 and private.json()["id"] == 3
    feeds = {feed["feed_id"]: feed for feed in catalog(catalog_client)}
    assert set(feeds) == {1, 2, 5}
    assert feeds[1] == {
        "feed_id": 1,
        "name": "北岸科学",
        "description": "从海岸阅读科学。",
        "category": "Science",
        "keywords": ["海洋观测", "Deep Sea", "Marine_Notes"],
        "country": "CN",
        "language": "zh-CN",
        "icon_url": "https://example.test/icon.png",
        "feed_url": "https://example.test/feed/1",
        "is_subscribed": False,
    }
    assert feeds[2]["name"] == "Alpine Radio"
    assert feeds[2]["description"] == "Publisher description."
    assert feeds[5]["keywords"] == []
    assert feeds[2]["country"] is None
    assert feeds[2]["language"] is None
    assert feeds[2]["icon_url"] is None


@pytest.mark.parametrize(
    ("query", "expected"),
    [
        ("北岸", {1}),
        ("HARBOR SCIENCE", {1}),
        ("  海洋观测  ", {1, 2}),
        ("dEeP sEa", {1}),
        ("sCieNcE", {1, 5}),
        ("Private Harbor", set()),
        ("Legacy Harbor", set()),
        ("%", set()),
        ("_", {1}),
    ],
)
def test_catalog_searches_names_category_and_keywords(catalog_client, query, expected):
    assert {feed["feed_id"] for feed in catalog(catalog_client, q=query)} == expected


def test_category_filter_combines_with_search(catalog_client):
    assert {feed["feed_id"] for feed in catalog(catalog_client, category="  sCIENCE ")} == {1, 5}
    matches = catalog(catalog_client, q="海洋观测", category="Science")
    assert [feed["feed_id"] for feed in matches] == [1]
    assert catalog(catalog_client, q="海洋观测", category="Sci") == []


def test_catalog_pagination_is_stable_and_validated(catalog_client):
    all_feeds = catalog(catalog_client)
    assert [feed["feed_id"] for feed in all_feeds if feed["name"].lower() == "alpine radio"] == [
        2,
        5,
    ]
    for offset, feed in enumerate(all_feeds):
        assert catalog(catalog_client, limit=1, offset=offset) == [feed]
    assert catalog(catalog_client, limit=1, offset=len(all_feeds)) == []
    for invalid in ({"limit": 0}, {"limit": 101}, {"offset": -1}):
        response = catalog_client.get(CATALOG, params=invalid)
        assert response.status_code == 422
        assert response.json()["code"] == "invalid_request"


def test_catalog_reads_current_subscription_status(catalog_client):
    path = f"{API}/subscriptions/1"
    assert catalog(catalog_client, q="北岸")[0]["is_subscribed"] is False
    assert catalog_client.put(path).status_code == 200
    assert catalog(catalog_client, q="北岸")[0]["is_subscribed"] is True
    assert catalog_client.delete(path).status_code == 204
    assert catalog(catalog_client, q="北岸")[0]["is_subscribed"] is False


def test_refresh_does_not_overwrite_catalog_metadata(catalog_client):
    assert catalog_client.put(f"{API}/subscriptions/1").status_code == 200
    original = catalog(catalog_client, q="北岸")
    refreshed = catalog_client.post(f"{API}/feeds/1/refresh")
    assert refreshed.status_code == 200
    assert refreshed.json()["title"] == "Fixture Tech"
    assert catalog(catalog_client, q="Fixture Tech") == original
    assert catalog(catalog_client, q="北岸") == original


def test_catalog_migration_up_and_down_preserves_existing_data(empty_database, migrate):
    migrate("0003")
    engine = make_engine(empty_database)
    legacy = MetaData()
    legacy.reflect(bind=engine, only=["feeds", "subscriptions", "articles", "article_translations"])
    with engine.begin() as connection:
        connection.execute(
            legacy.tables["feeds"]
            .insert()
            .values(
                id=1,
                url="https://example.test/old",
                title="Old",
                description="Old feed",
                fetched_at=DATE,
            )
        )
        connection.execute(
            legacy.tables["subscriptions"].insert().values(feed_id=1, created_at=DATE)
        )
        connection.execute(
            legacy.tables["articles"]
            .insert()
            .values(
                id=7,
                feed_id=1,
                fingerprint="old-article",
                title="Saved article",
                summary="Saved summary",
                body="Original article",
                body_is_summary=False,
                sort_at=DATE,
                is_read=True,
                saved_at=DATE,
            )
        )
        connection.execute(
            legacy.tables["article_translations"]
            .insert()
            .values(
                article_id=7,
                source_hash="old-article",
                model="mock",
                translated_content="旧译文",
                translated_at=DATE,
            )
        )
        before = {
            table.name: connection.execute(table.select()).all() for table in legacy.tables.values()
        }

    migrate("0004")
    with Session(engine) as session:
        old = session.scalars(select(Feed)).one()
        assert old.is_catalog_visible is False
        assert old.catalog_name is None and old.keywords is None
        for table in legacy.tables.values():
            assert session.execute(table.select()).all() == before[table.name]
        old.is_catalog_visible = True
        old.catalog_name = "Temporary catalog entry"
        session.commit()

    command.downgrade(Config(Path(__file__).parents[1] / "alembic.ini"), "0003")
    assert [column["name"] for column in inspect(engine).get_columns("feeds")] == list(
        legacy.tables["feeds"].columns.keys()
    )
    with engine.connect() as connection:
        assert connection.scalar(text("SELECT version_num FROM alembic_version")) == "0003"
        for table in legacy.tables.values():
            assert connection.execute(table.select()).all() == before[table.name]
    engine.dispose()
