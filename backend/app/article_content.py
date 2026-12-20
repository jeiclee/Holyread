import logging
from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from threading import Event, Lock

from sqlalchemy import Engine, false, func, or_, select, update
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session

from .article_page import REQUEST_SPACING_SECONDS, ArticlePageFetcher, ExtractedArticle
from .database import Article, ArticleFullTextJob, Subscription, timestamp
from .errors import APIProblem
from .fetch import FeedError
from .parser import article_fingerprint
from .schemas import FullTextResult
from .work_queue import claim_worker, work_schema_exists

BATCH_SIZE = 5
MAX_PENDING_JOBS = 500
POLL_SECONDS = 2
RETRY_DELAYS = (15 * 60, 60 * 60)
MAX_ATTEMPTS = len(RETRY_DELAYS) + 1
ARTICLE_LOCK_ID = 0x484F4C59415254
ARTICLE_QUEUE_LOCK_ID = 0x484F4C59515545
article_lock = Lock()
PENDING = ("queued", "running", "retrying")
NO_URL = "没有可用于获取全文的原文地址。"
UNSUBSCRIBED = "该信息源已退订，可在文章详情中手动获取全文。"
INTERRUPTED = "上次全文获取中断。"
logger = logging.getLogger("uvicorn.error").getChild(__name__)

Extract = Callable[[str], ExtractedArticle]


@dataclass(frozen=True)
class ArticleWork:
    id: int
    url: str
    body: str
    fingerprint: str
    attempt: int


def has_full_text(article: Article) -> bool:
    return not article.body_is_summary and bool(article.body.strip())


def subscribed(db: Session, article: Article) -> bool:
    return (
        db.scalar(select(Subscription.feed_id).where(Subscription.feed_id == article.feed_id))
        is not None
    )


def lock_sqlite_jobs(db: Session) -> None:
    if db.get_bind().dialect.name == "sqlite":
        # SQLite ignores SELECT FOR UPDATE. Reserve the writer before decisions about job state.
        db.execute(update(ArticleFullTextJob).where(false()).values(status="queued"))


def reserve_queue_capacity(db: Session, count: int) -> None:
    if db.get_bind().dialect.name == "postgresql":
        db.execute(select(func.pg_advisory_xact_lock(ARTICLE_QUEUE_LOCK_ID)))
    else:
        lock_sqlite_jobs(db)
    pending = db.scalar(
        select(func.count())
        .select_from(ArticleFullTextJob)
        .where(ArticleFullTextJob.status.in_(PENDING))
    )
    if pending + count > MAX_PENDING_JOBS:
        raise APIProblem("full_text_queue_full", "全文任务太多，请稍后重试。", 503)


def enqueue_new_articles(db: Session, article_ids: list[int], refresh_id: str) -> None:
    if not article_ids:
        return
    # The caller verified the subscription under the feed lock before inserting these articles.
    articles = db.execute(
        select(Article.id, Article.url, Article.body_is_summary, Article.body).where(
            Article.id.in_(article_ids)
        )
    )
    jobs = []
    pending = 0
    for article_id, url, body_is_summary, body in articles:
        message = None
        if not body_is_summary and body.strip():
            status = "completed"
        elif url:
            status = "queued"
            pending += 1
        else:
            status, message = "failed", NO_URL
        jobs.append(
            ArticleFullTextJob(
                article_id=article_id, refresh_id=refresh_id, status=status, message=message
            )
        )
    if pending:
        reserve_queue_capacity(db, pending)
    db.add_all(jobs)


def request_full_text(db: Session, article_id: int) -> FullTextResult:
    lock_sqlite_jobs(db)
    article = db.get(Article, article_id, with_for_update=True)
    if article is None:
        raise APIProblem("article_not_found", "找不到这篇文章。", 404)
    job = db.get(ArticleFullTextJob, article_id, with_for_update=True)
    if has_full_text(article):
        if job is None:
            job = ArticleFullTextJob(article_id=article_id, explicit=True, status="completed")
            db.add(job)
        job.status, job.message = "completed", None
    elif job is not None and job.status in PENDING:
        job.explicit = True
    elif job is None or not job.explicit or job.status == "completed":
        if article.url is not None:
            reserve_queue_capacity(db, 1)
        if job is None:
            job = ArticleFullTextJob(article_id=article_id)
            db.add(job)
        job.explicit = True
        job.status, job.message = ("queued", None) if article.url else ("failed", NO_URL)
        # Legacy attempts and finished automatic jobs don't consume the new manual request.
        article.web_fetch_attempts = 0
        article.web_fetch_after = None
    db.commit()
    return FullTextResult.model_validate(job)


def full_text_result(db: Session, article_id: int) -> FullTextResult:
    job = db.get(ArticleFullTextJob, article_id)
    if job is None:
        raise APIProblem("full_text_not_found", "这篇文章还没有全文获取任务。", 404)
    if job.status != "completed":
        article = db.get(Article, article_id)
        if article is not None and has_full_text(article):
            return FullTextResult(article_id=article_id, status="completed")
    return FullTextResult.model_validate(job)


def cancel_automatic_jobs(db: Session, feed_id: int) -> None:
    db.execute(
        update(ArticleFullTextJob)
        .where(
            ArticleFullTextJob.article_id.in_(select(Article.id).where(Article.feed_id == feed_id)),
            ArticleFullTextJob.explicit.is_(False),
            ArticleFullTextJob.status.in_(PENDING),
        )
        .values(status="failed", message=UNSUBSCRIBED)
    )


def begin_article(db: Session, article_id: int) -> ArticleWork | None:
    lock_sqlite_jobs(db)
    article = db.get(Article, article_id, with_for_update=True)
    job = db.get(ArticleFullTextJob, article_id, with_for_update=True)
    if article is None or job is None or job.status not in ("queued", "retrying"):
        return None
    if has_full_text(article):
        job.status, job.message = "completed", None
        return None
    if not job.explicit and not subscribed(db, article):
        job.status, job.message = "failed", UNSUBSCRIBED
        return None
    if not article.url:
        job.status, job.message = "failed", NO_URL
        return None
    if article.web_fetch_attempts >= MAX_ATTEMPTS:
        job.status, job.message = "failed", "已达到全文获取次数上限。"
        return None
    now = datetime.now(UTC)
    if article.web_fetch_after is not None and article.web_fetch_after > timestamp(now):
        return None
    attempt = article.web_fetch_attempts + 1
    article.web_fetch_attempts = attempt
    article.web_fetch_after = (
        timestamp(now + timedelta(seconds=RETRY_DELAYS[attempt - 1]))
        if attempt <= len(RETRY_DELAYS)
        else None
    )
    job.status, job.message = "running", None
    return ArticleWork(article_id, article.url, article.body, article.fingerprint, attempt)


def finish_article(
    db: Session, source: ArticleWork, content: ExtractedArticle | None, error: str | None
) -> None:
    lock_sqlite_jobs(db)
    article = db.get(Article, source.id, with_for_update=True)
    job = db.get(ArticleFullTextJob, source.id, with_for_update=True)
    if (
        article is None
        or job is None
        or job.status != "running"
        or article.web_fetch_attempts != source.attempt
    ):
        return
    if has_full_text(article):
        job.status, job.message = "completed", None
        return
    if not job.explicit and not subscribed(db, article):
        job.status, job.message = "failed", UNSUBSCRIBED
        return
    if article.url != source.url or article.fingerprint != source.fingerprint:
        error = "原文已更新，不能保存这次获取结果。"
    if error is not None:
        job.status = "retrying" if source.attempt < MAX_ATTEMPTS else "failed"
        job.message = error
        return

    assert content is not None
    article.body = content.body
    article.body_is_summary = False
    article.body_image_urls = content.image_urls
    article.fingerprint = article_fingerprint(article.title, content.body)
    article.web_fetch_after = None
    job.status, job.message = "completed", None


def restore_cancelled_attempt(db: Session, source: ArticleWork) -> None:
    lock_sqlite_jobs(db)
    article = db.get(Article, source.id, with_for_update=True)
    job = db.get(ArticleFullTextJob, source.id, with_for_update=True)
    if (
        article is not None
        and job is not None
        and job.status == "running"
        and article.web_fetch_attempts == source.attempt
    ):
        if has_full_text(article):
            job.status, job.message = "completed", None
            return
        article.web_fetch_attempts -= 1
        article.web_fetch_after = None
        job.status, job.message = "queued", None


def fill_article(engine: Engine, article_id: int, extract: Extract, stop: Event) -> None:
    if stop.is_set():
        return
    with Session(engine) as db, db.begin():
        source = begin_article(db, article_id)
    if source is None:
        return

    content = None
    error = None
    if not stop.is_set():
        try:
            content = extract(source.url)
            if len(" ".join(content.body.split())) <= len(" ".join(source.body.split())):
                raise FeedError("article_not_longer", "网页内容不足，继续使用 RSS 摘要。")
        except Exception as exception:
            code = exception.code if isinstance(exception, APIProblem) else type(exception).__name__
            logger.info("Article extraction failed article_id=%d error=%s", article_id, code)
            error = (
                str(exception) if isinstance(exception, APIProblem) else "暂时无法获取网页全文。"
            )

    with Session(engine) as db:
        if not stop.is_set():
            finish_article(db, source, content, error)
            db.flush()
            if not stop.is_set():
                db.commit()
                return
            db.rollback()
        restore_cancelled_attempt(db, source)
        db.commit()


def recover_interrupted_articles(db: Session) -> None:
    # A crashed request may already have reached the origin. Continue within its retry budget.
    db.execute(
        update(ArticleFullTextJob)
        .where(
            ArticleFullTextJob.status == "running",
            ArticleFullTextJob.article_id.in_(
                select(Article.id).where(Article.web_fetch_attempts < MAX_ATTEMPTS)
            ),
        )
        .values(status="retrying", message=INTERRUPTED)
    )
    db.execute(
        update(ArticleFullTextJob)
        .where(ArticleFullTextJob.status == "running")
        .values(status="failed", message=INTERRUPTED)
    )


def run_article_cycle(engine: Engine, extract: Extract, stop: Event) -> None:
    try:
        with claim_worker(engine, ARTICLE_LOCK_ID, article_lock) as acquired:
            if not acquired or stop.is_set():
                return
            with Session(engine) as db:
                if not work_schema_exists(db):
                    return
                running = db.scalar(
                    select(ArticleFullTextJob.article_id)
                    .where(ArticleFullTextJob.status == "running")
                    .limit(1)
                )
                if running is not None:
                    recover_interrupted_articles(db)
                ids = db.scalars(
                    select(ArticleFullTextJob.article_id)
                    .join(Article, Article.id == ArticleFullTextJob.article_id)
                    .where(
                        ArticleFullTextJob.status.in_(("queued", "retrying")),
                        or_(
                            Article.web_fetch_after.is_(None),
                            Article.web_fetch_after <= timestamp(),
                        ),
                    )
                    .order_by(
                        ArticleFullTextJob.explicit.desc(),
                        Article.sort_at.desc(),
                        Article.id.desc(),
                    )
                    .limit(BATCH_SIZE)
                ).all()
                db.commit()
            for index, article_id in enumerate(ids):
                if stop.wait(REQUEST_SPACING_SECONDS if index else 0):
                    break
                fill_article(engine, article_id, extract, stop)
    except SQLAlchemyError as error:
        logger.error("Article extraction batch failed error=%s", type(error).__name__)


def run_article_loop(
    engine: Engine, stop: Event, wake: Event, extract: Extract | None = None
) -> None:
    extract = extract or ArticlePageFetcher(stop)
    while not stop.is_set():
        wake.clear()
        run_article_cycle(engine, extract, stop)
        wake.wait(POLL_SECONDS)
