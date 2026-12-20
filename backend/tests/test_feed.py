import socket
from io import BytesIO

import pytest
import urllib3

from app import fetch
from app.fetch import FeedError, normalize_url, public_address
from app.parser import parse_feed


def test_rss(sample):
    feed = parse_feed(sample("rss"), "https://example.org/feed.xml")
    first, earlier = feed.articles
    assert feed.title == "Fixture Tech"
    assert first.title == "Article & notes"
    assert first.url == "https://example.org/new"
    assert first.published_at == "2026-11-20T09:00:00Z"
    assert first.body == "First paragraph.\n\nSecond paragraph."
    assert not first.body_is_summary
    assert earlier.body == "Summary only."
    assert earlier.body_is_summary


def test_atom(sample):
    feed = parse_feed(sample("atom"), "https://example.org/atom.xml")
    (article,) = feed.articles
    assert feed.title == "Fixture Journal"
    assert article.url == "https://example.org/articles/one"
    assert article.author == "RSS Author"
    assert article.body == "A < B"
    assert article.published_at == "2026-11-20T09:30:00Z"


@pytest.mark.parametrize(
    "body",
    [
        b"<rss><channel>",
        b"<html></html>",
        b'<!DOCTYPE rss [<!ENTITY example SYSTEM "file:///fixture">]><rss>&example;</rss>',
    ],
)
def test_invalid_or_unsafe_xml(body):
    with pytest.raises(FeedError, match="RSS"):
        parse_feed(body, "https://example.org/feed.xml")


@pytest.mark.parametrize(
    "value",
    [
        "file:///tmp/rss.xml",
        "https://user@example.org/feed",
        "https://example.org:0",
    ],
)
def test_invalid_feed_url(value):
    with pytest.raises(FeedError, match="HTTP"):
        normalize_url(value)


@pytest.mark.parametrize("host", ["127.0.0.1", "::1", "10.0.0.1", "169.254.169.254", "fec0::1"])
def test_public_dns_rejects_private_results(monkeypatch, host):
    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda *_args, **_kw: [
            (None, None, None, None, (host, 443)),
        ],
    )
    with pytest.raises(FeedError, match="公开"):
        public_address("fixture.example.org", 443)


def test_redirect_checks_new_destination(monkeypatch):
    connections = []
    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda host, *_args, **_kw: [
            (
                None,
                None,
                None,
                None,
                ("93.184.215.14" if host == "example.org" else "127.0.0.1", 443),
            ),
        ],
    )

    class FakePool:
        def __init__(self, address, port, **options):
            connections.append((address, port, options["server_hostname"]))

        def urlopen(self, method, path, **_options):
            assert (method, path) == ("GET", "/feed")
            return urllib3.HTTPResponse(
                status=302,
                headers={"Location": "https://internal.example.org/feed"},
                preload_content=False,
            )

        def close(self):
            pass

    monkeypatch.setattr(urllib3, "HTTPSConnectionPool", FakePool)
    with pytest.raises(FeedError, match="公开"):
        fetch.fetch_feed("https://example.org/feed")
    assert connections == [("93.184.215.14", 443, "example.org")]


def test_response_size_is_bounded(monkeypatch):
    class FakePool:
        def __init__(self, *_args, **_options):
            pass

        def urlopen(self, *_args, **_options):
            return urllib3.HTTPResponse(status=200, body=BytesIO(b"x" * 500), preload_content=False)

        def close(self):
            pass

    monkeypatch.setattr(fetch, "public_address", lambda *_: "93.184.215.14")
    monkeypatch.setattr(urllib3, "HTTPSConnectionPool", FakePool)
    monkeypatch.setattr(fetch, "MAX_BYTES", 400)
    with pytest.raises(FeedError, match="过大"):
        fetch.fetch_feed("https://example.org/feed")


@pytest.mark.parametrize(("upstream_status", "expected_status"), [(429, 503), (None, 504)])
def test_upstream_rate_limit_and_timeout(monkeypatch, upstream_status, expected_status):
    class FakePool:
        def __init__(self, *_args, **_options):
            pass

        def urlopen(self, *_args, **_options):
            if upstream_status is None:
                raise urllib3.exceptions.ReadTimeoutError(None, "/feed", "Timed out")
            return urllib3.HTTPResponse(status=upstream_status, preload_content=False)

        def close(self):
            pass

    monkeypatch.setattr(fetch, "public_address", lambda *_: "93.184.215.14")
    monkeypatch.setattr(urllib3, "HTTPSConnectionPool", FakePool)
    with pytest.raises(FeedError) as result:
        fetch.fetch_feed("https://example.org/feed")
    assert result.value.status == expected_status
