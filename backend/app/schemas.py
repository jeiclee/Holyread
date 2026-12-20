from typing import Annotated, Literal, Self

from pydantic import AwareDatetime, BaseModel, ConfigDict, StringConstraints, model_validator


class FeedURL(BaseModel):
    url: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=2048)]


class FeedSummary(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: int
    url: str
    title: str
    site_url: str | None
    description: str
    fetched_at: AwareDatetime


class PreviewArticle(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    title: str
    published_at: AwareDatetime | None


class FeedPreview(BaseModel):
    title: str
    site_url: str | None
    description: str
    articles: list[PreviewArticle]


class ArticleSummary(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: int
    feed_id: int
    feed_title: str
    title: str
    author: str | None
    url: str | None
    summary: str
    published_at: AwareDatetime | None
    sort_at: AwareDatetime
    is_read: bool
    is_saved: bool
    saved_at: AwareDatetime | None


class Translation(BaseModel):
    translated_content: str
    translated_at: AwareDatetime


class TranslationResponse(Translation):
    status: Literal["translated"] = "translated"
    cached: bool


class ArticleDetail(ArticleSummary):
    body: str
    body_is_summary: bool
    translation: Translation | None = None


class ArticlePage(BaseModel):
    items: list[ArticleSummary]
    next_cursor: str | None


class ArticleState(BaseModel):
    model_config = ConfigDict(extra="forbid")

    is_read: bool | None = None
    is_saved: bool | None = None

    @model_validator(mode="after")
    def require_a_change(self) -> Self:
        if self.is_read is None and self.is_saved is None:
            raise ValueError("Supply is_read or is_saved.")
        return self


class Health(BaseModel):
    status: str


class APIError(BaseModel):
    code: str
    message: str
    request_id: str
    details: list[str]
