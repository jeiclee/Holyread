import re
from dataclasses import dataclass
from email.message import Message
from ipaddress import ip_address
from threading import Event
from time import monotonic
from urllib.parse import urlsplit

from lxml import html
from protego import Protego
from readability import Document

from .fetch import USER_AGENT, FeedError, FetchedResource, fetch_resource
from .parser import MAX_BODY_CHARS, clean_text, safe_link

MAX_PAGE_BYTES = 2 * 1024 * 1024
MAX_ROBOTS_BYTES = 512 * 1024
REQUEST_SPACING_SECONDS = 2
MIN_BODY_CHARS = 100
MAX_IMAGES = 12
ROBOTS_CACHE_SECONDS = 3600
PAGE_NOISE = re.compile(
    r"(?:^|[\s_-])(?:related|recommend\w*|newsletter|ads?|advert\w*|sidebar|sponsored)(?:$|[\s_-])",
    re.IGNORECASE,
)


@dataclass(frozen=True)
class ExtractedArticle:
    body: str
    image_urls: list[str]


def check_access(document: html.HtmlElement, robots_header: str) -> None:
    metadata = document.xpath(
        '//meta[translate(@name, "ABCDEFGHIJKLMNOPQRSTUVWXYZ", "abcdefghijklmnopqrstuvwxyz")'
        ' = "robots" or @name="Holyread" or @name="holyread"]/@content'
    )
    flags = set(re.split(r"[,\s:]+", " ".join([robots_header, *metadata]).lower()))
    paid = document.xpath(
        '//meta[@itemprop="isAccessibleForFree" and (@content="false" or @content="0")]'
        '|//*[contains(@class, "paywall") or contains(@id, "paywall")]'
        '|//input[translate(@type, "PASSWORD", "password")="password"]'
    )
    structured_data = document.xpath('//script[@type="application/ld+json"]/text()')
    if (
        flags.intersection({"noarchive", "nosnippet"})
        or paid
        or any(
            re.search(r'"isAccessibleForFree"\s*:\s*(false\b|"false")', data, re.IGNORECASE)
            for data in structured_data
        )
    ):
        raise FeedError("article_access_restricted", "原文网站限制了全文获取。", 403)


def image_urls(content: html.HtmlElement, base_url: str) -> list[str]:
    urls = []
    for image in content.iter("img"):
        for candidate in (image.get("data-src"), image.get("data-lazy-src"), image.get("src")):
            url = safe_link(candidate, base_url)
            if url is None:
                continue
            host = urlsplit(url).hostname
            if not host or host == "localhost" or host.endswith((".localhost", ".local")):
                continue
            try:
                if not ip_address(host).is_global:
                    continue
            except ValueError:
                pass
            if url not in urls:
                urls.append(url)
            break
        if len(urls) == MAX_IMAGES:
            break
    return urls


def extract_article(page: FetchedResource) -> ExtractedArticle:
    if not page.data:
        raise FeedError("article_empty", "网页没有返回正文。")
    content_type = Message()
    content_type["Content-Type"] = page.headers.get("Content-Type", "")
    charset = content_type.get_content_charset()
    if charset is None:
        try:
            page.data.decode("utf-8")
            charset = "utf-8"
        except UnicodeDecodeError:
            pass
    document = html.document_fromstring(
        page.data, parser=html.HTMLParser(no_network=True, remove_comments=True, encoding=charset)
    )
    check_access(document, page.headers.get("X-Robots-Tag", ""))
    for element in document.xpath(
        "//nav|//aside|//header|//footer|//base|//form|//script|//noscript|//iframe"
        '|//*[@role="navigation" or @role="banner" or @role="complementary" or @role="contentinfo"]'
        '|//img[@width="0" or @width="1" or @width="2" or @height="0" or @height="1" or @height="2"]'
    ):
        element.drop_tree()
    for element in document.xpath(
        "//div[@id or @class]|//section[@id or @class]|//ul[@id or @class]"
    ):
        if PAGE_NOISE.search(f"{element.get('id', '')} {element.get('class', '')}"):
            element.drop_tree()
    for image in document.iter("img"):
        lazy_src = image.get("data-src") or image.get("data-lazy-src")
        if url := safe_link(lazy_src, page.url):
            image.set("src", url)

    extracted = Document(
        document, url=page.url, negative_keywords=["related", "recommend", "newsletter", "advert"]
    ).summary(html_partial=True, keep_all_images=True)
    content = html.fragment_fromstring(
        extracted, create_parent=True, parser=html.HTMLParser(no_network=True)
    )
    body = clean_text(extracted)
    if (
        not content.xpath(".//p[normalize-space()]")
        or not MIN_BODY_CHARS <= len(body) <= MAX_BODY_CHARS
    ):
        raise FeedError("article_incomplete", "网页没有提供可用的完整正文。")
    return ExtractedArticle(body=body, image_urls=image_urls(content, page.url))


class ArticlePageFetcher:
    def __init__(self, stop: Event):
        self.stop = stop
        self.last_request = float("-inf")
        self.robots: dict[str, tuple[float, Protego]] = {}

    def __call__(self, url: str) -> ExtractedArticle:
        page = fetch_resource(
            url,
            headers={"Accept": "text/html, application/xhtml+xml"},
            content_types=("text/html", "application/xhtml+xml"),
            max_bytes=MAX_PAGE_BYTES,
            before_request=self.check_robots,
        )
        return extract_article(page)

    def pace(self, _url: str, spacing: float = REQUEST_SPACING_SECONDS) -> None:
        if self.stop.wait(max(0, self.last_request + spacing - monotonic())):
            raise FeedError("article_fetch_stopped", "正文抓取已停止。")
        self.last_request = monotonic()

    def check_robots(self, url: str) -> None:
        robots_url = urlsplit(url)._replace(path="/robots.txt", query="", fragment="").geturl()
        cached = self.robots.get(robots_url)
        if cached is None or monotonic() - cached[0] >= ROBOTS_CACHE_SECONDS:
            response = fetch_resource(
                robots_url,
                headers={"Accept": "text/plain"},
                content_types=("text/plain",),
                max_bytes=MAX_ROBOTS_BYTES,
                empty_statuses=(404, 410),
                before_request=self.pace,
            )
            rules = Protego.parse((response.data or b"").decode("utf-8-sig", errors="replace"))
            if len(self.robots) >= 64 and robots_url not in self.robots:
                self.robots.pop(next(iter(self.robots)))
            self.robots[robots_url] = (monotonic(), rules)
        else:
            rules = cached[1]

        if not rules.can_fetch(url, USER_AGENT):
            raise FeedError("article_robots_denied", "原文网站禁止自动获取此页面。", 403)
        delay = max(REQUEST_SPACING_SECONDS, rules.crawl_delay(USER_AGENT) or 0)
        if rate := rules.request_rate(USER_AGENT):
            delay = max(delay, rate.seconds / rate.requests if rate.requests else float("inf"))
        if delay > 10:
            raise FeedError("article_crawl_rate", "原文网站要求更长的请求间隔。", 429)
        self.pace(url, delay)
