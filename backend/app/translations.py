from time import time
from uuid import uuid4

from sqlalchemy import and_, delete, or_, select, update
from sqlalchemy.dialects.postgresql import insert as pg_insert
from sqlalchemy.dialects.sqlite import insert as sqlite_insert
from sqlalchemy.orm import Session

from .database import Article, ArticleTranslation, timestamp
from .errors import APIProblem
from .schemas import Translation, TranslationResponse
from .translation_provider import MAX_SOURCE_LENGTH, MODEL, TOTAL_TIMEOUT, TranslationProvider


def cached_translation(db: Session, article_id: int, source_hash: str) -> Translation | None:
    result = db.execute(
        select(ArticleTranslation.translated_content, ArticleTranslation.translated_at).where(
            ArticleTranslation.article_id == article_id,
            ArticleTranslation.source_hash == source_hash,
            ArticleTranslation.translated_at.is_not(None),
        )
    ).one_or_none()
    if result is not None:
        return Translation(
            translated_content=result.translated_content, translated_at=result.translated_at
        )
    return None


def translate_article(
    db: Session, article_id: int, provider: TranslationProvider
) -> TranslationResponse:
    source = db.execute(
        select(Article.title, Article.body, Article.fingerprint).where(Article.id == article_id)
    ).one_or_none()
    if source is None:
        raise APIProblem("article_not_found", "找不到这篇文章。", 404)

    title, body, source_hash = source
    if cached := cached_translation(db, article_id, source_hash):
        return TranslationResponse(**cached.model_dump(), cached=True)
    if not body.strip():
        raise APIProblem("translation_empty", "这篇文章没有可翻译的文字。")
    text = f"{title.strip()}\n\n{body.strip()}"
    if len(text) > MAX_SOURCE_LENGTH:
        raise APIProblem(
            "translation_too_long",
            f"文章超过 {MAX_SOURCE_LENGTH:,} 字符，目前无法全文翻译。可打开原文阅读。",
        )

    # Release the read transaction before trying to claim the translation on SQLite.
    db.rollback()
    request_token = uuid4().hex
    now = int(time())
    values = {
        "source_hash": source_hash,
        "model": MODEL,
        "translated_content": None,
        "translated_at": None,
        "request_token": request_token,
        "lease_until": now + TOTAL_TIMEOUT + 70,
    }
    current_source = (
        select(Article.id)
        .where(Article.id == article_id, Article.fingerprint == source_hash)
        .exists()
    )
    insert = pg_insert if db.get_bind().dialect.name == "postgresql" else sqlite_insert
    claim = (
        insert(ArticleTranslation)
        .values(article_id=article_id, **values)
        .on_conflict_do_update(
            index_elements=[ArticleTranslation.article_id],
            set_=values,
            where=and_(
                current_source,
                or_(
                    ArticleTranslation.lease_until <= now,
                    and_(
                        ArticleTranslation.request_token.is_(None),
                        ArticleTranslation.source_hash != source_hash,
                    ),
                ),
            ),
        )
        .returning(ArticleTranslation.article_id)
    )
    claimed = db.execute(claim).scalar_one_or_none()
    db.commit()
    if claimed is None:
        if cached := cached_translation(db, article_id, source_hash):
            return TranslationResponse(**cached.model_dump(), cached=True)
        raise APIProblem("translation_in_progress", "这篇文章正在翻译，请稍后重试。", 409)

    owned = (
        ArticleTranslation.article_id == article_id,
        ArticleTranslation.request_token == request_token,
    )
    try:
        if not db.scalar(select(current_source)):
            raise APIProblem("translation_source_changed", "文章已更新，请重新打开后再翻译。", 409)
        # No transaction stays open while Qwen works, so RSS refresh and state writes can proceed.
        db.rollback()
        content = provider.translate(text).strip()
        if not content:
            raise APIProblem("translation_incomplete", "翻译服务返回的译文为空，请重试。", 502)

        translated_at = timestamp()
        published = db.execute(
            update(ArticleTranslation)
            .where(*owned, current_source)
            .values(
                translated_content=content,
                translated_at=translated_at,
                request_token=None,
                lease_until=None,
            )
        )
        if not published.rowcount:
            raise APIProblem("translation_source_changed", "文章已更新，请重新打开后再翻译。", 409)
        db.commit()
    except Exception:
        db.rollback()
        db.execute(delete(ArticleTranslation).where(*owned))
        db.commit()
        raise
    return TranslationResponse(
        translated_content=content, translated_at=translated_at, cached=False
    )
