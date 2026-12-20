import asyncio
import logging
from collections.abc import AsyncIterator, Iterator
from contextlib import asynccontextmanager
from datetime import datetime
from queue import Queue
from threading import Event
from typing import Annotated, Literal
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, FastAPI, Path, Query, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, Response
from sqlalchemy import and_, delete, func, or_, select, update
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session, undefer_group

from .article_content import (
    Extract,
    cancel_automatic_jobs,
    full_text_result,
    request_full_text,
    run_article_loop,
)
from .article_image import IMAGE_FORMATS, fetch_article_image, image_key
from .database import (
    Article,
    ArticleTranslation,
    Feed,
    Subscription,
    database_url,
    make_engine,
    timestamp,
)
from .errors import APIProblem
from .feed_refresh import (
    Fetch,
    dispatch_refreshes,
    recover_interrupted_refreshes,
    refresh_result,
    refresh_single,
    skip_feed_sources,
    start_refresh,
)
from .fetch import FeedError, fetch_feed, normalize_url
from .parser import parse_feed
from .reading_state import mark_all_read, read_receipt
from .schemas import (
    APIError,
    ArticleDetail,
    ArticlePage,
    ArticleState,
    ArticleSummary,
    CatalogFeedSummary,
    FeedPreview,
    FeedSummary,
    FeedURL,
    FullTextResult,
    Health,
    MarkAllReadResult,
    OperationRequest,
    PreviewArticle,
    RefreshBatchResult,
    TranslationResponse,
)
from .store import save_feed, save_subscription
from .translation_provider import QwenMT, TranslationProvider
from .translations import cached_translation, translate_article
from .work_queue import require_work_schema, work_schema_exists

logger = logging.getLogger(__name__)
router = APIRouter(prefix="/api/v1")


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    stop = Event()
    wake = Event()
    app.state.stop = stop
    app.state.article_wake = wake
    app.state.refresh_requests = Queue()
    await asyncio.to_thread(recover_interrupted_refreshes, app.state.engine)
    refresh_dispatch = asyncio.create_task(
        asyncio.to_thread(
            dispatch_refreshes, app.state.engine, app.state.fetch, app.state.refresh_requests, stop
        )
    )
    if app.state.run_workers:
        worker = asyncio.create_task(
            asyncio.to_thread(run_article_loop, app.state.engine, stop, wake, app.state.extract)
        )
    else:
        worker = None
    try:
        yield
    finally:
        stop.set()
        wake.set()
        app.state.refresh_requests.put(None)
        await refresh_dispatch
        if worker is not None:
            await worker


def session(request: Request) -> Iterator[Session]:
    with Session(request.app.state.engine, expire_on_commit=False) as db:
        yield db


DB = Annotated[Session, Depends(session)]


def create_app(
    url: str | None = None,
    fetch: Fetch = fetch_feed,
    *,
    translation_provider: TranslationProvider | None = None,
    extract: Extract | None = None,
    run_workers: bool = True,
) -> FastAPI:
    app = FastAPI(title="Holyread API", version="0.1.0", lifespan=lifespan)
    app.state.engine = make_engine(url or database_url())
    app.state.fetch = fetch
    app.state.translation_provider = translation_provider or QwenMT()
    app.state.extract = extract
    app.state.run_workers = run_workers
    app.state.stop = Event()
    app.state.article_wake = Event()
    app.state.refresh_requests = Queue()

    def api_error(request: Request, code: str, message: str, status: int) -> JSONResponse:
        error = APIError(code=code, message=message, request_id=request.state.id, details=[])
        return JSONResponse(status_code=status, content=error.model_dump())

    @app.middleware("http")
    async def add_request_id(request: Request, call_next):
        request.state.id = uuid4().hex
        response = await call_next(request)
        response.headers["X-Request-ID"] = request.state.id
        return response

    @app.exception_handler(APIProblem)
    async def handle_api_problem(request: Request, error: APIProblem):
        return api_error(request, error.code, str(error), error.status)

    @app.exception_handler(RequestValidationError)
    async def handle_validation_error(request: Request, _error: RequestValidationError):
        return api_error(request, "invalid_request", "请求内容有误，请检查后重试。", 422)

    @app.exception_handler(SQLAlchemyError)
    async def handle_database_error(request: Request, error: SQLAlchemyError):
        logger.error("Database error request_id=%s type=%s", request.state.id, type(error).__name__)
        return api_error(
            request, "database_unavailable", "暂时无法读取或保存数据，请稍后重试。", 503
        )

    @app.get("/health", responses={503: {"model": APIError}})
    def health(db: DB) -> Health:
        db.execute(
            select(
                Feed.is_catalog_visible,
                Subscription.feed_id,
                Article.body_image_urls,
                Article.web_fetch_attempts,
                Article.web_fetch_after,
                ArticleTranslation.source_hash,
            )
            .select_from(Feed)
            .outerjoin(Subscription, Subscription.feed_id == Feed.id)
            .outerjoin(Article, Article.feed_id == Feed.id)
            .outerjoin(ArticleTranslation, ArticleTranslation.article_id == Article.id)
            .limit(0)
        )
        return Health(status="ok")

    app.include_router(router)
    app.add_api_route("/api/articles/{article_id}/translate", request_translation, methods=["POST"])
    return app


@router.get("/feeds")
def list_feeds(db: DB) -> list[FeedSummary]:
    feeds = db.scalars(select(Feed).join(Subscription).order_by(Feed.title, Feed.id))
    return [FeedSummary.model_validate(feed) for feed in feeds]


@router.get("/catalog/feeds")
def list_catalog_feeds(
    db: DB,
    q: Annotated[str | None, Query(max_length=100)] = None,
    category: Annotated[str | None, Query(max_length=100)] = None,
    limit: Annotated[int, Query(ge=1, le=100)] = 30,
    offset: Annotated[int, Query(ge=0, le=2_147_483_647)] = 0,
) -> list[CatalogFeedSummary]:
    query = (
        select(Feed, Subscription.feed_id.is_not(None))
        .outerjoin(Subscription, Subscription.feed_id == Feed.id)
        .where(Feed.is_catalog_visible.is_(True))
    )
    search = (q or "").strip()
    if search:
        query = query.where(
            or_(
                Feed.catalog_name.icontains(search, autoescape=True),
                Feed.title.icontains(search, autoescape=True),
                Feed.category.icontains(search, autoescape=True),
                Feed.keywords.icontains(search, autoescape=True),
            )
        )
    selected_category = (category or "").strip()
    if selected_category:
        query = query.where(func.lower(Feed.category) == selected_category.lower())

    display_name = func.coalesce(func.nullif(Feed.catalog_name, ""), Feed.title)
    rows = db.execute(query.order_by(func.lower(display_name), Feed.id).limit(limit).offset(offset))
    return [
        CatalogFeedSummary(
            feed_id=feed.id,
            name=feed.catalog_name or feed.title,
            description=(
                feed.catalog_description
                if feed.catalog_description is not None
                else feed.description
            ),
            category=feed.category,
            keywords=[
                word for line in (feed.keywords or "").splitlines() if (word := line.strip())
            ],
            country=feed.country,
            language=feed.language,
            icon_url=feed.icon_url,
            feed_url=feed.url,
            is_subscribed=is_subscribed,
        )
        for feed, is_subscribed in rows
    ]


@router.post("/feeds/preview")
def preview_feed(payload: FeedURL, request: Request) -> FeedPreview:
    fetched = request.app.state.fetch(normalize_url(payload.url), None, None)
    if fetched.data is None:
        raise FeedError("empty_response", "订阅源没有返回内容，请重试。", 502)
    parsed = parse_feed(fetched.data, fetched.url, article_limit=5)
    return FeedPreview(
        title=parsed.title,
        site_url=parsed.site_url,
        description=parsed.description,
        articles=[PreviewArticle.model_validate(article) for article in parsed.articles],
    )


@router.post("/feeds")
def add_feed(payload: FeedURL, db: DB, request: Request) -> FeedSummary:
    url = normalize_url(payload.url)
    feed_id = db.scalar(select(Feed.id).where(Feed.url == url))
    if feed_id is None:
        db.rollback()
        fetched = request.app.state.fetch(url, None, None)
        if fetched.data is None:
            raise FeedError("empty_response", "订阅源没有返回内容，请重试。", 502)
        parsed = parse_feed(fetched.data, fetched.url, article_limit=0)
        feed_id = save_feed(db, url, parsed, fetched, timestamp())
    save_subscription(db, feed_id)
    db.commit()
    return FeedSummary.model_validate(db.get(Feed, feed_id))


@router.put("/subscriptions/{feed_id}", responses={404: {"model": APIError}})
def subscribe_to_feed(feed_id: int, db: DB) -> FeedSummary:
    feed = db.get(Feed, feed_id)
    if feed is None:
        raise FeedError("feed_not_found", "找不到这条订阅源。", 404)
    save_subscription(db, feed_id)
    db.commit()
    return FeedSummary.model_validate(feed)


@router.delete("/subscriptions/{feed_id}", status_code=204)
def unsubscribe_from_feed(feed_id: int, db: DB) -> None:
    db.scalar(select(Feed.id).where(Feed.id == feed_id).with_for_update())
    removed = db.execute(delete(Subscription).where(Subscription.feed_id == feed_id)).rowcount
    if removed and work_schema_exists(db):
        skip_feed_sources(db, feed_id)
        cancel_automatic_jobs(db, feed_id)
    db.commit()


@router.post("/feeds/refresh")
def refresh_subscribed_feeds(payload: OperationRequest, db: DB, request: Request) -> RefreshBatchResult:
    require_work_schema(db)
    result, created = start_refresh(db, payload.operation_id)
    db.rollback()
    if created:
        request.app.state.refresh_requests.put(result.id)
    return result


@router.get("/feeds/refresh/{operation_id}")
def get_refresh(operation_id: UUID, db: DB) -> RefreshBatchResult:
    require_work_schema(db)
    return refresh_result(db, operation_id)


@router.post("/feeds/{feed_id}/refresh")
def refresh_feed(feed_id: int, db: DB, request: Request) -> FeedSummary:
    require_work_schema(db)
    feed = refresh_single(db, request.app.state.engine, request.app.state.fetch, feed_id)
    request.app.state.article_wake.set()
    return FeedSummary.model_validate(feed)


def article_data(article: Article, feed_title: str) -> dict:
    return {
        **{
            key: getattr(article, key) for key in ArticleSummary.model_fields if key != "feed_title"
        },
        "feed_title": feed_title,
    }


def article_detail(db: Session, article_id: int) -> ArticleDetail:
    result = db.execute(
        select(Article, Feed.title)
        .options(undefer_group("article_body"))
        .join(Feed, Feed.id == Article.feed_id)
        .where(Article.id == article_id)
    ).one_or_none()
    if result is None:
        raise FeedError("article_not_found", "找不到这篇文章。", 404)
    article, source = result
    return ArticleDetail(
        **article_data(article, source),
        body=article.body,
        body_is_summary=article.body_is_summary,
        image_urls=article.body_image_urls or [],
        translation=cached_translation(db, article.id, article.fingerprint),
    )


@router.get("/articles")
def list_articles(
    db: DB,
    stream: Literal["all", "unread", "saved", "feed"] = "all",
    feed_id: Annotated[int | None, Query(gt=0)] = None,
    cursor: Annotated[str | None, Query(max_length=45)] = None,
    limit: Annotated[int, Query(ge=1, le=100)] = 30,
) -> ArticlePage:
    query = select(Article, Feed.title).join(Feed, Feed.id == Article.feed_id)
    if stream in ("all", "unread"):
        query = query.join(Subscription, Subscription.feed_id == Article.feed_id)
    order = Article.sort_at
    if stream == "unread":
        query = query.where(Article.is_read.is_(False))
    elif stream == "saved":
        query = query.where(Article.saved_at.is_not(None))
        order = Article.saved_at
    elif stream == "feed":
        if feed_id is None:
            raise FeedError("missing_feed_id", "请选择一个订阅源。")
        query = query.where(Article.feed_id == feed_id)
    if cursor:
        try:
            date, article_id = cursor.split("/")
            datetime.strptime(date, "%Y-%m-%dT%H:%M:%SZ")
            position = int(article_id)
            if not 0 < position <= 2_147_483_647:
                raise ValueError
        except ValueError as error:
            raise FeedError("invalid_cursor", "无法继续加载，请刷新列表。") from error
        query = query.where(or_(order < date, and_(order == date, Article.id < position)))

    rows = db.execute(query.order_by(order.desc(), Article.id.desc()).limit(limit + 1)).all()
    next_cursor = None
    if len(rows) > limit:
        article = rows[limit - 1][0]
        ordered_at = article.saved_at if stream == "saved" else article.sort_at
        next_cursor = f"{ordered_at}/{article.id}"
    return ArticlePage(
        items=[ArticleSummary(**article_data(article, source)) for article, source in rows[:limit]],
        next_cursor=next_cursor,
    )


@router.post("/articles/mark-all-read")
def mark_library_read(payload: OperationRequest, db: DB) -> MarkAllReadResult:
    require_work_schema(db)
    return mark_all_read(db, payload.operation_id)


@router.get("/articles/mark-all-read/{operation_id}")
def get_mark_all_read(operation_id: UUID, db: DB) -> MarkAllReadResult:
    require_work_schema(db)
    return read_receipt(db, operation_id)


@router.get("/articles/{article_id}")
def get_article(article_id: int, db: DB) -> ArticleDetail:
    return article_detail(db, article_id)


@router.post("/articles/{article_id}/full-text")
def start_article_full_text(article_id: int, db: DB, request: Request) -> FullTextResult:
    require_work_schema(db)
    result = request_full_text(db, article_id)
    request.app.state.article_wake.set()
    return result


@router.get("/articles/{article_id}/full-text")
def get_article_full_text(article_id: int, db: DB) -> FullTextResult:
    require_work_schema(db)
    return full_text_result(db, article_id)


@router.get(
    "/articles/{article_id}/images/{key}",
    response_class=Response,
    summary="获取正文图片",
    responses={
        200: {
            "content": {
                mime: {"schema": {"type": "string", "format": "binary"}}
                for mime in IMAGE_FORMATS
            }
        },
        **{status: {"model": APIError} for status in (404, 422, 502, 503, 504)},
    },
)
def get_article_image(
    article_id: Annotated[int, Path(ge=1, le=2_147_483_647)],
    key: Annotated[str, Path(pattern=r"^[0-9a-f]{64}$")],
    db: DB,
) -> Response:
    """使用详情中原始图片地址的 UTF-8 SHA-256 值读取已保存的图片引用。"""
    sources = db.scalar(select(Article.body_image_urls).where(Article.id == article_id))
    db.rollback()
    if not isinstance(sources, list):
        sources = []
    source = next(
        (url for url in sources if isinstance(url, str) and image_key(url) == key), None
    )
    if source is None:
        raise APIProblem("image_not_found", "找不到这篇文章的图片。", 404)
    data, media_type = fetch_article_image(source)
    return Response(data, media_type=media_type, headers={"X-Content-Type-Options": "nosniff"})


@router.post("/articles/{article_id}/translate")
def request_translation(article_id: int, db: DB, request: Request) -> TranslationResponse:
    return translate_article(db, article_id, request.app.state.translation_provider)


@router.patch("/articles/{article_id}/state")
def change_article_state(article_id: int, payload: ArticleState, db: DB) -> ArticleDetail:
    fields = {}
    if payload.is_read is not None:
        fields["is_read"] = payload.is_read
    if payload.is_saved is not None:
        fields["saved_at"] = (
            func.coalesce(Article.saved_at, timestamp()) if payload.is_saved else None
        )
    changed = db.execute(update(Article).where(Article.id == article_id).values(**fields))
    if not changed.rowcount:
        raise FeedError("article_not_found", "找不到这篇文章。", 404)
    detail = article_detail(db, article_id)
    db.commit()
    return detail


app = create_app()
