import argparse
import os
import sys
from pathlib import Path
from typing import Annotated, Literal

from pydantic import BaseModel, ConfigDict, Field, StringConstraints, TypeAdapter, field_validator
from sqlalchemy import insert, select, update
from sqlalchemy.engine import Connection, Engine, make_url
from sqlalchemy.exc import SQLAlchemyError

from app.database import Feed, Subscription, make_engine
from app.fetch import FeedError, normalize_url

DEFAULT_SEED = Path(__file__).with_name("catalog_seed.json")
NOT_FETCHED_AT = "1970-01-01T00:00:00Z"
SingleLine = Annotated[
    str, StringConstraints(strip_whitespace=True, min_length=1, pattern=r"^[^\r\n]+$")
]


class CatalogEntry(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)

    feed_url: str
    catalog_name: Annotated[SingleLine, Field(max_length=300)]
    catalog_description: str
    category: Literal["World", "Technology", "Science"]
    keywords: list[SingleLine]
    country: Annotated[str, Field(pattern=r"^[A-Z]{2}$")]
    language: Annotated[str, Field(max_length=40, pattern=r"^[a-zA-Z]{2,8}(-[a-zA-Z0-9]{1,8})*$")]
    icon_url: str | None
    is_catalog_visible: bool

    @field_validator("feed_url", "icon_url")
    @classmethod
    def validate_url(cls, value: str | None) -> str | None:
        if value is None:
            return None
        try:
            normalized = normalize_url(value)
        except FeedError:
            raise ValueError("目录地址必须是有效的 HTTP 或 HTTPS URL。") from None
        if len(normalized) > 2048:
            raise ValueError("规范化后的目录地址过长。")
        return normalized

    def feed_fields(self) -> dict:
        values = self.model_dump(exclude={"feed_url"})
        values["keywords"] = "\n".join(self.keywords)
        return values


def load_catalog(path: Path = DEFAULT_SEED) -> list[CatalogEntry]:
    return TypeAdapter(list[CatalogEntry]).validate_json(path.read_bytes())


def compare_and_import(
    db: Connection, entries: list[CatalogEntry], *, apply: bool
) -> list[tuple[str, CatalogEntry]]:
    rows = db.execute(
        select(Feed.__table__, Subscription.feed_id.label("subscribed_feed_id")).outerjoin(
            Subscription
        )
    ).mappings()
    existing = {}
    for row in rows:
        try:
            url = normalize_url(row["url"])
        except FeedError:
            continue
        existing.setdefault(url, []).append(row)

    actions = []
    for entry in entries:
        matches = existing.get(entry.feed_url, [])
        fields = entry.feed_fields()
        if any(row["subscribed_feed_id"] is not None for row in matches):
            action = "CONFLICT_EXISTING_SUBSCRIPTION"
        elif len(matches) > 1:
            action = "CONFLICT_DUPLICATE_FEED_URL"
        elif not matches:
            action = "CREATE"
            if apply:
                # The current schema requires publisher fields and a timestamp before the first refresh.
                db.execute(
                    insert(Feed).values(
                        url=entry.feed_url,
                        title=entry.catalog_name,
                        description="",
                        fetched_at=NOT_FETCHED_AT,
                        **fields,
                    )
                )
        else:
            feed = matches[0]
            action = "UNCHANGED"
            if any(feed[key] != value for key, value in fields.items()):
                action = "UPDATE"
                if apply:
                    db.execute(update(Feed).where(Feed.id == feed["id"]).values(**fields))
        actions.append((action, entry))
    return actions


def import_catalog(
    engine: Engine, entries: list[CatalogEntry], *, apply: bool = False
) -> list[tuple[str, CatalogEntry]]:
    if len({entry.feed_url for entry in entries}) != len(entries):
        raise ValueError("目录中存在规范化后重复的订阅地址。")

    with engine.begin() as db:
        if db.dialect.name == "postgresql":
            # Keep the subscription check and catalog writes in the same locked transaction.
            db.exec_driver_sql(
                "LOCK TABLE feeds, subscriptions IN SHARE ROW EXCLUSIVE MODE NOWAIT"
                if apply
                else "SET TRANSACTION READ ONLY"
            )
            return compare_and_import(db, entries, apply=apply)
        if db.dialect.name != "sqlite":
            raise ValueError("目录导入仅支持 PostgreSQL 和 SQLite。")
        if apply:
            db.exec_driver_sql("BEGIN IMMEDIATE")
            return compare_and_import(db, entries, apply=True)
        db.exec_driver_sql("PRAGMA query_only = ON")
        try:
            return compare_and_import(db, entries, apply=False)
        finally:
            db.exec_driver_sql("PRAGMA query_only = OFF")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="预演或导入官方信息源目录。", allow_abbrev=False)
    parser.add_argument("--apply", action="store_true", help="写入目录资料，跳过有冲突的源。")
    args = parser.parse_args(argv)
    if not (configured := os.environ.get("DATABASE_URL")):
        parser.error("请设置 DATABASE_URL，明确指定目录导入目标。")

    try:
        entries = load_catalog()
        url = make_url(configured)
        if url.get_backend_name() == "sqlite" and (
            not url.database or not Path(url.database).is_file()
        ):
            print("指定的 SQLite 文件不存在。", file=sys.stderr)
            return 1
        engine = make_engine(url)
        try:
            actions = import_catalog(engine, entries, apply=args.apply)
        finally:
            engine.dispose()
    except (OSError, ValueError, SQLAlchemyError) as error:
        print(f"目录操作失败（{type(error).__name__}）。", file=sys.stderr)
        return 1

    print("已应用目录变更" if args.apply else "预演（只读）")
    for action, entry in actions:
        print(f"{action}\t{entry.catalog_name}\t{entry.feed_url}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
