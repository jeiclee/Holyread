import re
from calendar import timegm
from dataclasses import dataclass
from datetime import UTC, datetime
from hashlib import sha256
from html.parser import HTMLParser
from urllib.parse import urljoin, urlsplit
from xml.etree.ElementTree import ParseError

import feedparser
from defusedxml.common import DefusedXmlException
from defusedxml.ElementTree import fromstring

from .database import timestamp
from .fetch import FeedError, normalize_url

ATOM = "{http://www.w3.org/2005/Atom}feed"
RDF = "{http://www.w3.org/1999/02/22-rdf-syntax-ns#}RDF"
BLOCKS = {"p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "blockquote", "pre"}
HIDDEN = {"script", "style", "iframe", "object", "template"}
MAX_BODY_CHARS = 100_000


class FeedText(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.parts: list[str] = []
        self.hidden: list[str] = []

    def handle_starttag(self, tag: str, _attrs: list[tuple[str, str | None]]) -> None:
        if tag in HIDDEN:
            self.hidden.append(tag)
        if self.hidden:
            return
        if tag in BLOCKS:
            self.parts.append("\n\n")
        elif tag == "li":
            self.parts.append("\n• ")
        elif tag == "br":
            self.parts.append("\n")

    def handle_endtag(self, tag: str) -> None:
        if self.hidden:
            if tag == self.hidden[-1]:
                self.hidden.pop()
            return
        if tag in BLOCKS:
            self.parts.append("\n\n")
        elif tag == "li":
            self.parts.append("\n")

    def handle_data(self, data: str) -> None:
        if not self.hidden:
            self.parts.append(re.sub(r"\s+", " ", data))


def clean_text(text: str, kind: str = "text/html") -> str:
    if kind == "text/plain":
        return text.replace("\x00", "").strip()
    parser = FeedText()
    parser.feed(text)
    parser.close()
    lines = [line.strip() for line in "".join(parser.parts).replace("\x00", "").splitlines()]
    return re.sub(r"\n{3,}", "\n\n", "\n".join(lines)).strip()


def safe_link(url: str | None, base: str) -> str | None:
    if not url or not url.strip():
        return None
    try:
        return normalize_url(urljoin(base, url))
    except FeedError:
        return None


def article_fingerprint(title: str, body: str) -> str:
    return sha256(f"{title}\n{body}".encode()).hexdigest()


@dataclass(frozen=True)
class ParsedArticle:
    guid: str | None
    url: str | None
    fingerprint: str
    title: str
    author: str | None
    summary: str
    body: str
    body_is_summary: bool
    published_at: str | None


@dataclass(frozen=True)
class ParsedFeed:
    title: str
    site_url: str | None
    description: str
    articles: list[ParsedArticle]


def parse_article(entry: feedparser.FeedParserDict, base: str) -> ParsedArticle:
    title = (
        clean_text(entry.get("title", ""), entry.get("title_detail", {}).get("type", "text/html"))[
            :500
        ]
        or "无标题"
    )
    source_summary = entry.get("summary_detail", {})
    summary = clean_text(entry.get("summary", ""), source_summary.get("type", "text/html"))
    body = next(
        (
            text
            for content in entry.get("content", [])
            if (text := clean_text(content.get("value", ""), content.get("type", "text/html")))
        ),
        "",
    )
    date = entry.get("published_parsed") or entry.get("updated_parsed")
    published_at = timestamp(datetime.fromtimestamp(timegm(date), UTC)) if date else None
    guid = entry.get("id", "").strip()[:2048] or None
    plain_body = (body or summary)[:MAX_BODY_CHARS]
    return ParsedArticle(
        guid=guid,
        url=safe_link(entry.get("link"), base),
        fingerprint=article_fingerprint(title, plain_body),
        title=title,
        author=clean_text(entry.get("author", ""), "text/plain")[:300] or None,
        summary=" ".join((summary or body).split())[:700],
        body=plain_body,
        body_is_summary=not body and bool(summary),
        published_at=published_at,
    )


def parse_feed(data: bytes, url: str, *, article_limit: int = 250) -> ParsedFeed:
    try:
        root = fromstring(data, forbid_dtd=True)
    except (DefusedXmlException, ParseError, ValueError, LookupError) as error:
        raise FeedError(
            "invalid_feed", "无法解析订阅内容，请确认这是有效的 RSS 或 Atom 地址。"
        ) from error
    if root.tag not in ("rss", ATOM, RDF):
        raise FeedError("invalid_feed", "这个地址返回的内容不是 RSS 或 Atom 订阅。")

    result = feedparser.parse(data, response_headers={"content-location": url})
    return ParsedFeed(
        title=clean_text(
            result.feed.get("title", ""),
            result.feed.get("title_detail", {}).get("type", "text/html"),
        )[:300]
        or (urlsplit(url).hostname or "未命名订阅"),
        site_url=safe_link(result.feed.get("link"), url),
        description=clean_text(
            result.feed.get("subtitle", ""),
            result.feed.get("subtitle_detail", {}).get("type", "text/html"),
        )[:2000],
        articles=[parse_article(entry, url) for entry in result.entries[:article_limit]],
    )
