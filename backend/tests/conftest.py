from pathlib import Path

import pytest
from alembic import command
from alembic.config import Config


@pytest.fixture
def sample():
    fixtures = Path(__file__).with_name("fixtures")
    return lambda name: (fixtures / f"{name}.xml").read_bytes()


@pytest.fixture
def database(monkeypatch, tmp_path):
    url = f"sqlite:///{tmp_path / 'reader.sqlite3'}"
    monkeypatch.setenv("DATABASE_URL", url)
    command.upgrade(Config(Path(__file__).parents[1] / "alembic.ini"), "head")
    return url
