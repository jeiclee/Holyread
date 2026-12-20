from collections.abc import Iterator
from contextlib import contextmanager
from threading import Lock

from sqlalchemy import Engine, func, inspect, select
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.dialects.sqlite import insert as sqlite_insert
from sqlalchemy.orm import Session

from .database import ArticleFullTextJob, FeedRefreshBatch, FeedRefreshSource, MarkAllReadOperation
from .errors import APIProblem

JOB_TABLES = tuple(
    model.__tablename__
    for model in (FeedRefreshBatch, FeedRefreshSource, ArticleFullTextJob, MarkAllReadOperation)
)


def work_schema_exists(db: Session) -> bool:
    schema = inspect(db.connection())
    return all(schema.has_table(table) for table in JOB_TABLES)


def require_work_schema(db: Session) -> None:
    if not work_schema_exists(db):
        raise APIProblem("m1_schema_required", "服务尚未启用新的任务功能，请稍后重试。", 503)


def insert_for(db: Session, model):
    insert = pg_insert if db.get_bind().dialect.name == "postgresql" else sqlite_insert
    return insert(model)


@contextmanager
def claim_worker(engine: Engine, lock_id: int, local_lock: Lock) -> Iterator[bool]:
    if engine.dialect.name == "postgresql":
        with engine.connect().execution_options(isolation_level="AUTOCOMMIT") as connection:
            # Closing the detached connection releases the session lock.
            connection.detach()
            yield bool(connection.scalar(select(func.pg_try_advisory_lock(lock_id))))
        return

    acquired = local_lock.acquire(blocking=False)
    try:
        yield acquired
    finally:
        if acquired:
            local_lock.release()
