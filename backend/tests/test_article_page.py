import ipaddress
from io import BytesIO
from threading import Event

import pytest
import urllib3

from app import article_page, fetch
from app.article_page import ArticlePageFetcher, extract_article
from app.fetch import FeedError, FetchedResource

PAGE_URL = "https://news.example.org/story"


def mock_network(monkeypatch, responses):
    calls = []

    def getaddrinfo(host, port, **_options):
        try:
            address = str(ipaddress.ip_address(host))
        except ValueError:
            address = "93.184.215.14"
        return [(None, None, None, "", (address, port))]

    class MockPool:
        def __init__(self, address, _port, **_options):
            assert address == "93.184.215.14"

        def urlopen(self, method, path, *, headers, **options):
            address = (headers["Host"], path)
            calls.append(address)
            assert method == "GET" and options["redirect"] is False
            response = responses[address]
            if isinstance(response, Exception):
                raise response
            status, headers, body = response
            return urllib3.HTTPResponse(
                status=status, headers=headers, body=BytesIO(body), preload_content=False
            )

        def close(self):
            pass

    monkeypatch.setattr(fetch.socket, "getaddrinfo", getaddrinfo)
    monkeypatch.setattr(urllib3, "HTTPConnectionPool", MockPool)
    monkeypatch.setattr(urllib3, "HTTPSConnectionPool", MockPool)
    monkeypatch.setattr(ArticlePageFetcher, "pace", lambda *_: None)
    return calls


def test_extracts_article_paragraphs_and_safe_image_addresses(article_html):
    result = extract_article(FetchedResource(PAGE_URL, article_html, {"Content-Type": "text/html"}))

    assert "Researchers in the field" in result.body
    assert "\n\nThe report includes" in result.body
    for excluded in (
        "Latest stories",
        "Related stories",
        "Recommended article",
        "Website footer",
        "unsafeScriptMarker",
        "<p>",
    ):
        assert excluded not in result.body
    assert result.image_urls == [
        "https://news.example.org/images/lake.jpg?size=full",
        "https://images.example.org/samples.png",
    ]


def test_downloads_public_html_and_reuses_robots_rules(monkeypatch, article_html):
    calls = mock_network(
        monkeypatch,
        {
            ("news.example.org", "/robots.txt"): (
                200,
                {"Content-Type": "text/plain"},
                b"User-agent: Holyread\nDisallow: /private/\n",
            ),
            ("news.example.org", "/story"): (200, {"Content-Type": "text/html"}, article_html),
            ("news.example.org", "/second"): (
                200,
                {"Content-Type": "text/html; charset=utf-8"},
                article_html,
            ),
        },
    )
    page = ArticlePageFetcher(Event())
    assert "Researchers in the field" in page(PAGE_URL).body
    assert "The report includes" in page("https://news.example.org/second").body
    assert calls == [
        ("news.example.org", "/robots.txt"),
        ("news.example.org", "/story"),
        ("news.example.org", "/second"),
    ]


def test_oversized_text_is_not_saved_as_full_body(monkeypatch, article_html):
    monkeypatch.setattr(article_page, "MAX_BODY_CHARS", article_page.MIN_BODY_CHARS)
    with pytest.raises(FeedError) as error:
        extract_article(FetchedResource(PAGE_URL, article_html, {}))
    assert error.value.code == "article_incomplete"


@pytest.mark.parametrize(
    ("url", "code"),
    [
        ("file:///article.html", "invalid_url"),
        ("https://name:password@news.example.org/story", "invalid_url"),
        ("http://localhost/article", "private_address"),
        ("http://169.254.169.254/article", "private_address"),
    ],
)
def test_unsafe_article_urls_never_connect(monkeypatch, url, code):
    calls = mock_network(monkeypatch, {})
    with pytest.raises(FeedError) as error:
        ArticlePageFetcher(Event())(url)
    assert error.value.code == code
    assert calls == []


def test_article_redirect_to_private_host_is_blocked(monkeypatch):
    calls = mock_network(
        monkeypatch,
        {
            ("news.example.org", "/robots.txt"): (404, {}, b""),
            ("news.example.org", "/story"): (302, {"Location": "http://127.0.0.1/"}, b""),
        },
    )
    with pytest.raises(FeedError) as error:
        ArticlePageFetcher(Event())(PAGE_URL)
    assert error.value.code == "private_address"
    assert calls == [("news.example.org", "/robots.txt"), ("news.example.org", "/story")]


def test_checks_robots_for_redirect_destination(monkeypatch):
    calls = mock_network(
        monkeypatch,
        {
            ("news.example.org", "/robots.txt"): (404, {}, b""),
            ("news.example.org", "/story"): (
                302,
                {"Location": "https://other.example.org/private/story"},
                b"",
            ),
            ("other.example.org", "/robots.txt"): (
                200,
                {"Content-Type": "text/plain"},
                b"User-agent: Holyread\nDisallow: /private/*\n",
            ),
        },
    )
    with pytest.raises(FeedError) as error:
        ArticlePageFetcher(Event())(PAGE_URL)
    assert error.value.code == "article_robots_denied"
    assert ("other.example.org", "/private/story") not in calls


@pytest.mark.parametrize(
    ("response", "code"),
    [
        (urllib3.exceptions.ReadTimeoutError(None, "/story", "Timed out"), "feed_timeout"),
        ((200, {"Content-Type": "text/html", "Content-Length": "4096"}, b""), "feed_too_large"),
        ((200, {"Content-Type": "text/html"}, b"x" * 4096), "feed_too_large"),
        ((200, {"Content-Type": "application/pdf"}, b"pdf"), "unsupported_content_type"),
        ((403, {"Content-Type": "text/html"}, b"Restricted"), "feed_unavailable"),
    ],
)
def test_web_fetch_enforces_timeout_size_type_and_access(monkeypatch, response, code):
    monkeypatch.setattr(article_page, "MAX_PAGE_BYTES", 256)
    mock_network(
        monkeypatch,
        {
            ("news.example.org", "/robots.txt"): (404, {}, b""),
            ("news.example.org", "/story"): response,
        },
    )
    with pytest.raises(FeedError) as error:
        ArticlePageFetcher(Event())(PAGE_URL)
    assert error.value.code == code


@pytest.mark.parametrize(
    ("metadata", "headers"),
    [
        (b'<script type="application/ld+json">{"isAccessibleForFree":false}</script>', {}),
        (b'<meta name="robots" content="nosnippet">', {}),
        (b'<form><input type="password" /></form>', {}),
        (b"", {"X-Robots-Tag": "nosnippet"}),
    ],
)
def test_respects_page_access_indicators(article_html, metadata, headers):
    data = article_html.replace(b"</head>", metadata + b"</head>")
    with pytest.raises(FeedError) as error:
        extract_article(FetchedResource(PAGE_URL, data, headers))
    assert error.value.code == "article_access_restricted"
