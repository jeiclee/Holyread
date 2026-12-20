import logging
from collections.abc import Callable
from queue import Queue
from threading import Event, Lock
from uuid import UUID, uuid4

from sqlalchemy import Engine, false, select, update
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session

from .article_content import enqueue_new_articles
from .database import Feed, FeedRefreshBatch, FeedRefreshSource, Subscription, timestamp
from .errors import APIProblem
from .fetch import FeedError, FetchedFeed
from .parser import parse_feed
from .schemas import RefreshBatchResult, RefreshSourceResult
from .store import save_refresh
from .work_queue import claim_worker, insert_for, work_schema_exists

Fetch = Callable[[str, str | None, str | None], FetchedFeed]
FEED_SPACING_SECONDS = 1
REFRESH_LOCK_ID = 0x484F4C59525353
refresh_lock = Lock()
PENDING = ("queued", "running")
SUCCESSFUL = ("updated", "no_new_articles", "not_modified")
UNSUBSCRIBED = "该信息源已经退订。"
INTERRUPTED = "刷新已中断，请重新刷新订阅。"
logger = logging.getLogger("uvicorn.error").getChild(__name__)


def refresh_result(db: Session, operation_id: UUID | str) -> RefreshBatchResult:
    batch = db.get(FeedRefreshBatch, str(operation_id))
    if batch is None:
        raise APIProblem("refresh_not_found", "找不到这次刷新。", 404)
    if batch.canonical_id is not None:
        batch = db.get(FeedRefreshBatch, batch.canonical_id)
        assert batch is not None
    sources = list(
        db.scalars(
            select(FeedRefreshSource)
            .where(FeedRefreshSource.batch_id == batch.id)
            .order_by(FeedRefreshSource.feed_id)
        )
    )
    return RefreshBatchResult(
        id=UUID(batch.id),
        status=batch.status,
        total_sources=len(sources),
        completed_sources=sum(source.status not in PENDING for source in sources),
        new_articles=sum(source.new_articles for source in sources),
        successful_sources=sum(source.status in SUCCESSFUL for source in sources),
        sources=[RefreshSourceResult.model_validate(source) for source in sources],
    )


def start_refresh(
    db: Session, operation_id: UUID, *, feed_id: int | None = None
) -> tuple[RefreshBatchResult, bool]:
    key = str(operation_id)
    for _ in range(3):
        created = db.scalar(
            insert_for(db, FeedRefreshBatch)
            .values(id=key, status="queued", active_slot=1)
            .on_conflict_do_nothing()
            .returning(FeedRefreshBatch.id)
        )
        if created is not None:
            query = (
                select(Feed.id, Feed.title)
                .join(Subscription)
                .order_by(Feed.id)
                .with_for_update(of=Subscription)
            )
            if feed_id is not None:
                query = query.where(Feed.id == feed_id)
            sources = db.execute(query).all()
            if not sources:
                if feed_id is not None:
                    raise FeedError("feed_not_found", "找不到这条订阅。", 404)
                batch = db.get(FeedRefreshBatch, key)
                batch.status = "completed"
                batch.active_slot = None
            else:
                db.add_all(
                    FeedRefreshSource(batch_id=key, feed_id=id_, title=title, status="queued")
                    for id_, title in sources
                )
            db.commit()
            return refresh_result(db, key), bool(sources)

        known = db.get(FeedRefreshBatch, key)
        if known is not None:
            return refresh_result(db, key), False
        if feed_id is not None:
            raise APIProblem("refresh_in_progress", "已有刷新正在进行，请稍后再试。", 409)
        active = db.scalar(select(FeedRefreshBatch.id).where(FeedRefreshBatch.active_slot == 1))
        if active is not None:
            db.execute(
                insert_for(db, FeedRefreshBatch)
                .values(id=key, canonical_id=active, status="queued")
                .on_conflict_do_nothing()
            )
            db.commit()
            return refresh_result(db, key), False
        # The winning batch completed between the conflict and the read.
    raise APIProblem("refresh_in_progress", "刷新状态已变更，请稍后再试。", 409)


def skip_feed_sources(db: Session, feed_id: int) -> None:
    db.execute(
        update(FeedRefreshSource)
        .where(FeedRefreshSource.feed_id == feed_id, FeedRefreshSource.status.in_(PENDING))
        .values(status="skipped", message=UNSUBSCRIBED)
    )


def recover_interrupted_refreshes(engine: Engine, batch_id: str | None = None) -> None:
    # Startup reconciles results only. Every network refresh needs a fresh POST.
    try:
        with claim_worker(engine, REFRESH_LOCK_ID, refresh_lock) as acquired, Session(engine) as db:
            if not acquired or not work_schema_exists(db):
                return
            query = select(FeedRefreshBatch).where(FeedRefreshBatch.active_slot == 1)
            if batch_id is not None:
                query = query.where(FeedRefreshBatch.id == batch_id)
            active = db.scalar(query.with_for_update())
            if active is None:
                return
            db.execute(
                update(FeedRefreshSource)
                .where(
                    FeedRefreshSource.batch_id == active.id,
                    FeedRefreshSource.status.in_(PENDING),
                )
                .values(status="failed", message=INTERRUPTED)
            )
            active.status = "failed"
            active.active_slot = None
            db.commit()
    except SQLAlchemyError as error:
        logger.warning("RSS refresh recovery deferred error=%s", type(error).__name__)


def source_result(db: Session, batch_id: str, feed_id: int) -> FeedRefreshSource | None:
    return db.get(FeedRefreshSource, (batch_id, feed_id), with_for_update=True)


def run_source(
    engine: Engine, fetch: Fetch, batch_id: str, feed_id: int, stop: Event
) -> APIProblem | None:
    with Session(engine) as db:
        source = source_result(db, batch_id, feed_id)
        if source is None or source.status not in PENDING:
            return None
        feed = db.execute(
            select(Feed.url, Feed.etag, Feed.last_modified)
            .join(Subscription)
            .where(Feed.id == feed_id)
        ).one_or_none()
        if feed is None:
            source.status, source.message = "skipped", UNSUBSCRIBED
            db.commit()
            return None
        source.status = "running"
        db.commit()

    if stop.is_set():
        return None
    try:
        fetched = fetch(feed.url, feed.etag, feed.last_modified)
        fetched_at = timestamp()
        parsed = parse_feed(fetched.data, fetched.url) if fetched.data is not None else None
        if stop.is_set():
            return None
        with Session(engine) as db:
            # Unsubscribe takes the feed lock first too, so a cancelled source cannot be revived
            # by an unsubscribe/resubscribe while the network response was in flight.
            if engine.dialect.name == "sqlite":
                db.execute(update(Feed).where(false()).values(id=Feed.id))
            db.scalar(select(Feed.id).where(Feed.id == feed_id).with_for_update())
            source = source_result(db, batch_id, feed_id)
            if source is None or source.status != "running":
                return None
            ids = save_refresh(db, feed_id, parsed, fetched, fetched_at)
            if ids is None:
                db.rollback()
                with db.begin():
                    source = source_result(db, batch_id, feed_id)
                    if source is not None and source.status == "running":
                        source.status, source.message = "skipped", UNSUBSCRIBED
                return None
            enqueue_new_articles(db, ids, batch_id)
            source.new_articles = len(ids)
            if parsed is None:
                source.status = "not_modified"
            else:
                source.status = "updated" if ids else "no_new_articles"
            db.commit()
    except Exception as error:
        problem = (
            error
            if isinstance(error, APIProblem)
            else APIProblem("feed_refresh_failed", "暂时无法刷新此订阅源，请稍后重试。", 502)
        )
        logger.warning("RSS refresh source failed feed_id=%d error=%s", feed_id, problem.code)
        with Session(engine) as db:
            source = source_result(db, batch_id, feed_id)
            if source is not None and source.status == "running":
                source.status, source.message = "failed", str(problem)
                db.commit()
        return problem
    return None


def run_refresh_batch(
    engine: Engine, fetch: Fetch, batch_id: UUID, stop: Event
) -> APIProblem | None:
    key = str(batch_id)
    with Session(engine) as db:
        batch = db.get(FeedRefreshBatch, key)
        if batch is None or batch.active_slot is None:
            return None
        batch.status = "running"
        sources = list(
            db.scalars(
                select(FeedRefreshSource.feed_id)
                .where(FeedRefreshSource.batch_id == key, FeedRefreshSource.status.in_(PENDING))
                .order_by(FeedRefreshSource.feed_id)
            )
        )
        db.commit()

    error = None
    for index, feed_id in enumerate(sources):
        if stop.wait(FEED_SPACING_SECONDS if index else 0):
            return None
        problem = run_source(engine, fetch, key, feed_id, stop)
        if problem is not None:
            error = problem
    if stop.is_set():
        return None

    with Session(engine) as db:
        result = refresh_result(db, key)
        batch = db.get(FeedRefreshBatch, key)
        failed = any(source.status == "failed" for source in result.sources)
        batch.status = "failed" if failed and not result.successful_sources else "completed"
        batch.active_slot = None
        db.commit()
        logger.info(
            "RSS refresh finished sources=%d successful=%d new_articles=%d",
            result.total_sources,
            result.successful_sources,
            result.new_articles,
        )
    return error


def run_requested_refresh(engine: Engine, fetch: Fetch, batch_id: UUID, stop: Event) -> None:
    try:
        while not stop.is_set():
            with claim_worker(engine, REFRESH_LOCK_ID, refresh_lock) as acquired:
                if acquired:
                    run_refresh_batch(engine, fetch, batch_id, stop)
                    return
            stop.wait(0.25)
    except SQLAlchemyError as error:
        logger.error("RSS refresh interrupted error=%s", type(error).__name__)
        recover_interrupted_refreshes(engine, str(batch_id))


def dispatch_refreshes(
    engine: Engine, fetch: Fetch, requests: Queue[UUID | None], stop: Event
) -> None:
    # Only an accepted POST puts an ID in this queue. Startup never submits recovered batches.
    while not stop.is_set():
        batch_id = requests.get()
        if batch_id is None:
            return
        run_requested_refresh(engine, fetch, batch_id, stop)


def refresh_single(db: Session, engine: Engine, fetch: Fetch, feed_id: int) -> Feed:
    with claim_worker(engine, REFRESH_LOCK_ID, refresh_lock) as acquired:
        if not acquired:
            raise APIProblem("refresh_in_progress", "已有刷新正在进行，请稍后再试。", 409)
        batch, created = start_refresh(db, uuid4(), feed_id=feed_id)
        assert created
        db.rollback()
        error = run_refresh_batch(engine, fetch, batch.id, Event())
        if error is not None:
            raise error
        result = refresh_result(db, batch.id)
        if result.sources[0].status == "skipped":
            raise FeedError("feed_not_found", "找不到这条订阅。", 404)
        feed = db.get(Feed, feed_id)
        assert feed is not None
        return feed
