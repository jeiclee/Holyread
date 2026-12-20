import socket
from pathlib import Path

import pytest
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.database import Article, ArticleTranslation, Base, Feed, Subscription, make_engine
from import_catalog import NOT_FETCHED_AT, CatalogEntry, import_catalog, main

DATE = "2026-11-20T09:00:00Z"


@pytest.fixture
def engine(tmp_path):
    database = make_engine(f"sqlite:///{tmp_path / 'catalog.sqlite3'}")
    Base.metadata.create_all(database)
    yield database
    database.dispose()


def seed_entry(url="https://example.test/feed"):
    return CatalogEntry(
        feed_url=url,
        catalog_name="Harbor Science",
        catalog_description="海洋研究动态。",
        category="Science",
        keywords=["海洋科学", "Marine science"],
        country="GB",
        language="en",
        icon_url=None,
        is_catalog_visible=True,
    )


def existing_feed(feed_id, url, **catalog):
    return Feed(
        id=feed_id,
        url=url,
        title="原始标题",
        description="原始简介",
        site_url="https://example.test/",
        fetched_at=DATE,
        etag="before",
        last_modified=DATE,
        **catalog,
    )


def table_data(db, model, order_by):
    return db.execute(select(model.__table__).order_by(order_by)).mappings().all()


def test_create_is_idempotent_and_does_not_subscribe_or_fetch(engine, monkeypatch):
    def unexpected_dns(*_args, **_kwargs):
        pytest.fail("目录导入不应解析 DNS 或抓取文章")

    monkeypatch.setattr(socket, "getaddrinfo", unexpected_dns)
    entry = seed_entry("HTTPS://EXAMPLE.TEST:443/feed#ignored")
    assert import_catalog(engine, [entry], apply=True) == [("CREATE", entry)]
    assert import_catalog(engine, [entry], apply=True) == [("UNCHANGED", entry)]
    with Session(engine) as db:
        assert (feed := db.scalars(select(Feed)).one()).url == "https://example.test/feed"
        assert feed.title == entry.catalog_name
        assert feed.fetched_at == NOT_FETCHED_AT
        assert feed.etag is None and feed.last_modified is None
        assert feed.keywords == "海洋科学\nMarine science"
        assert feed.is_catalog_visible is True
        assert db.scalars(select(Subscription)).all() == []
        assert db.scalars(select(Article)).all() == []


def test_update_matches_normalized_url_and_preserves_existing_fields(engine):
    entry = seed_entry()
    with Session(engine) as db, db.begin():
        db.add_all(
            [
                existing_feed(7, "https://EXAMPLE.test:443/feed#old"),
                existing_feed(8, "https://example.test/other"),
            ]
        )
        db.flush()
        db.add(Subscription(feed_id=8, created_at=DATE))
        db.add(
            Article(
                id=19,
                feed_id=7,
                title="原始文章",
                summary="原始摘要",
                body="原始正文",
                body_is_summary=False,
                fingerprint="fingerprint",
                sort_at=DATE,
                is_read=True,
                saved_at=DATE,
            )
        )
        db.flush()
        db.add(
            ArticleTranslation(
                article_id=19,
                source_hash="fingerprint",
                model="mock",
                translated_content="已有译文",
                translated_at=DATE,
            )
        )

    with Session(engine) as db:
        before_feeds = table_data(db, Feed, Feed.id)
        before_subscriptions = table_data(db, Subscription, Subscription.feed_id)
        before_articles = table_data(db, Article, Article.id)
        before_translations = table_data(db, ArticleTranslation, ArticleTranslation.article_id)

    assert import_catalog(engine, [entry], apply=True) == [("UPDATE", entry)]
    with Session(engine) as db:
        assert table_data(db, Feed, Feed.id) == [
            {**before_feeds[0], **entry.feed_fields()},
            before_feeds[1],
        ]
        assert table_data(db, Subscription, Subscription.feed_id) == before_subscriptions
        assert table_data(db, Article, Article.id) == before_articles
        assert (
            table_data(db, ArticleTranslation, ArticleTranslation.article_id) == before_translations
        )


def test_default_plan_has_no_side_effects(engine):
    existing = seed_entry()
    new = seed_entry("https://example.test/new")
    with Session(engine) as db, db.begin():
        db.add(existing_feed(7, existing.feed_url))
    database = Path(engine.url.database)
    snapshot = database.read_bytes()

    assert import_catalog(engine, [existing, new]) == [("UPDATE", existing), ("CREATE", new)]
    assert database.read_bytes() == snapshot


def test_cli_defaults_to_read_only(engine, monkeypatch, capsys):
    monkeypatch.setenv("DATABASE_URL", str(engine.url))
    assert main([]) == 0
    lines = capsys.readouterr().out.splitlines()
    assert lines[0] == "预演（只读）"
    assert len(lines) == 11 and all(line.startswith("CREATE\t") for line in lines[1:])
    with Session(engine) as db:
        assert db.scalars(select(Feed)).all() == []


def test_cli_dry_run_does_not_create_missing_sqlite_file(tmp_path, monkeypatch, capsys):
    missing = tmp_path / "missing.sqlite3"
    monkeypatch.setenv("DATABASE_URL", f"sqlite:///{missing}")
    assert main([]) == 1
    assert "不存在" in capsys.readouterr().err
    assert not missing.exists()


def test_subscribed_source_stays_private_even_when_other_sources_are_created(engine):
    private = seed_entry()
    new = seed_entry("https://example.test/new")
    with Session(engine) as db, db.begin():
        db.add(existing_feed(7, private.feed_url, catalog_name="私有名称"))
        db.flush()
        db.add(Subscription(feed_id=7, created_at=DATE))
    with Session(engine) as db:
        (original,) = table_data(db, Feed, Feed.id)

    expected = [("CONFLICT_EXISTING_SUBSCRIPTION", private), ("CREATE", new)]
    assert import_catalog(engine, [private, new]) == expected
    assert import_catalog(engine, [private, new], apply=True) == expected
    with Session(engine) as db:
        assert table_data(db, Feed, Feed.id)[0] == original
        assert table_data(db, Subscription, Subscription.feed_id) == [
            {"feed_id": 7, "created_at": DATE}
        ]


def test_multiple_stored_matches_are_not_modified(engine):
    entry = seed_entry()
    with Session(engine) as db, db.begin():
        db.add_all([existing_feed(1, entry.feed_url), existing_feed(2, entry.feed_url + "#legacy")])
    assert import_catalog(engine, [entry], apply=True) == [("CONFLICT_DUPLICATE_FEED_URL", entry)]
    with Session(engine) as db:
        assert [feed.is_catalog_visible for feed in db.scalars(select(Feed))] == [False, False]


def test_duplicate_seed_addresses_are_rejected_before_any_write(engine):
    canonical = seed_entry()
    alternate = seed_entry("https://EXAMPLE.TEST:443/feed#section")
    with pytest.raises(ValueError, match="重复"):
        import_catalog(engine, [canonical, alternate], apply=True)
    with Session(engine) as db:
        assert db.scalars(select(Feed)).all() == []


def test_database_failure_rolls_back_the_entire_batch(engine):
    before_error = seed_entry()
    failing = seed_entry("https://example.test/fail")
    with engine.begin() as db:
        db.exec_driver_sql("""
            CREATE TRIGGER fail_catalog_insert
            BEFORE INSERT ON feeds
            WHEN NEW.url = 'https://example.test/fail'
            BEGIN SELECT RAISE(ABORT, 'test failure'); END
        """)
    with pytest.raises(IntegrityError, match="test failure"):
        import_catalog(engine, [before_error, failing], apply=True)
    with Session(engine) as db:
        assert db.scalars(select(Feed)).all() == []
