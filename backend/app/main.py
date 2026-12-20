import logging
from collections.abc import Callable, Iterator
from datetime import datetime
from typing import Annotated, Literal
from uuid import uuid4

from fastapi import APIRouter, Depends, FastAPI, Query, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from sqlalchemy import and_, delete, func, or_, select, update
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session

from .database import Article, Feed, Subscription, database_url, make_engine, timestamp
from .errors import APIProblem
from .fetch import FeedError, FetchedFeed, fetch_feed, normalize_url
from .parser import parse_feed
from .schemas import (
    APIError,
    ArticleDetail,
    ArticlePage,
    ArticleState,
    ArticleSummary,
    FeedPreview,
    FeedSummary,
    FeedURL,
    Health,
    PreviewArticle,
    TranslationResponse,
)
from .store import save_feed, save_subscription
from .translation_provider import QwenMT, TranslationProvider
from .translations import cached_translation, translate_article

logger = logging.getLogger(__name__)
router = APIRouter(prefix="/api/v1")
Fetch = Callable[[str, str | None, str | None], FetchedFeed]


def session(request: Request) -> Iterator[Session]:
    with Session(request.app.state.engine, expire_on_commit=False) as db:
        yield db


DB = Annotated[Session, Depends(session)]


def create_app(
    url: str | None = None,
    fetch: Fetch = fetch_feed,
    *,
    translation_provider: TranslationProvider | None = None,
) -> FastAPI:
    app = FastAPI(title="Holyread API", version="0.1.0")
    app.state.engine = make_engine(url or database_url())
    app.state.fetch = fetch
    app.state.translation_provider = translation_provider or QwenMT()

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

    @app.get("/health")
    def health(db: DB) -> Health:
        db.execute(select(Feed.id).limit(1))
        return Health(status="ok")

    app.include_router(router)
    app.add_api_route("/api/articles/{article_id}/translate", request_translation, methods=["POST"])
    return app


@router.get("/feeds")
def list_feeds(db: DB) -> list[FeedSummary]:
    feeds = db.scalars(select(Feed).join(Subscription).order_by(Feed.title, Feed.id))
    return [FeedSummary.model_validate(feed) for feed in feeds]


@router.post("/feeds/preview")
def preview_feed(payload: FeedURL, request: Request) -> FeedPreview:
    fetched = request.app.state.fetch(normalize_url(payload.url), None, None)
    if fetched.data is None:
        raise FeedError("empty_response", "订阅源没有返回内容，请重试。", 502)
    parsed = parse_feed(fetched.data, fetched.url)
    return FeedPreview(
        title=parsed.title,
        site_url=parsed.site_url,
        description=parsed.description,
        articles=[PreviewArticle.model_validate(article) for article in parsed.articles[:5]],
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
        parsed = parse_feed(fetched.data, fetched.url)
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
    db.execute(delete(Subscription).where(Subscription.feed_id == feed_id))
    db.commit()


@router.post("/feeds/{feed_id}/refresh")
def refresh_feed(feed_id: int, db: DB, request: Request) -> FeedSummary:
    feed = db.get(Feed, feed_id)
    if feed is None:
        raise FeedError("feed_not_found", "找不到这条订阅。", 404)
    url, etag, last_modified = feed.url, feed.etag, feed.last_modified
    db.rollback()

    fetched = request.app.state.fetch(url, etag, last_modified)
    fetched_at = timestamp()
    if fetched.data is None:
        db.execute(update(Feed).where(Feed.id == feed_id).values(fetched_at=fetched_at))
    else:
        save_feed(db, url, parse_feed(fetched.data, fetched.url), fetched, fetched_at)
    db.commit()
    return FeedSummary.model_validate(db.get(Feed, feed_id))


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


@router.get("/articles/{article_id}")
def get_article(article_id: int, db: DB) -> ArticleDetail:
    return article_detail(db, article_id)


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
