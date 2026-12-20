import os
from pathlib import Path
from uuid import uuid4

import pytest
from alembic import command
from alembic.config import Config
from sqlalchemy.engine import make_url
from sqlalchemy.schema import CreateSchema, DropSchema

from app.database import Base, make_engine


@pytest.fixture(autouse=True)
def disable_background_fetches(monkeypatch):
    monkeypatch.setattr("app.main.run_article_loop", lambda *_args: None)


@pytest.fixture
def sample():
    fixtures = Path(__file__).with_name("fixtures")
    return lambda name: (fixtures / f"{name}.xml").read_bytes()


@pytest.fixture
def article_html():
    return (Path(__file__).with_name("fixtures") / "article.html").read_bytes()


@pytest.fixture
def empty_database(monkeypatch, tmp_path):
    if postgres_url := os.environ.get("HOLYREAD_TEST_POSTGRES_URL"):
        schema = f"test_{uuid4().hex}"
        engine = make_engine(postgres_url)
        isolated_url = make_url(postgres_url).update_query_dict(
            {"options": f"-csearch_path={schema}"}
        )
        with engine.begin() as connection:
            connection.execute(CreateSchema(schema))
        monkeypatch.setenv("DATABASE_URL", isolated_url.render_as_string(hide_password=False))
        try:
            yield isolated_url
        finally:
            with engine.begin() as connection:
                connection.execute(DropSchema(schema, cascade=True))
            engine.dispose()
        return

    url = f"sqlite:///{tmp_path / 'reader.sqlite3'}"
    monkeypatch.setenv("DATABASE_URL", url)
    yield url


@pytest.fixture
def migrate(empty_database):
    if os.environ.get("HOLYREAD_TEST_CREATE_ALL") == "1":
        return lambda _revision: pytest.skip("This run uses model DDL only.")
    config = Config(Path(__file__).parents[1] / "alembic.ini")
    return lambda revision: command.upgrade(config, revision)


@pytest.fixture
def database(empty_database, migrate):
    if os.environ.get("HOLYREAD_TEST_CREATE_ALL") == "1":
        assert make_url(empty_database).get_backend_name() == "sqlite"
        engine = make_engine(empty_database)
        try:
            Base.metadata.create_all(engine)
        finally:
            engine.dispose()
    else:
        migrate("head")
    return empty_database
