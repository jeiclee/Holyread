import ipaddress
import socket
import ssl
from hashlib import sha256
from io import BytesIO
from threading import BoundedSemaphore

import pytest
import urllib3
from fastapi.testclient import TestClient
from PIL import Image
from sqlalchemy import update
from sqlalchemy.orm import Session

from app import article_image, fetch
from app.database import Article
from app.fetch import FetchedFeed
from app.main import create_app

SOURCE = "https://images.example.org/photo.png"
CDN = "https://cdn.example.org/another.png"
PUBLIC_IP = "93.184.215.14"
CDN_IP = "93.184.215.15"


@pytest.fixture
def article(database, sample):
    with TestClient(create_app(database, lambda url, *_: FetchedFeed(url, sample("rss")))) as client:
        feed = client.post("/api/v1/feeds", json={"url": "https://example.org/feed"})
        feed.raise_for_status()
        client.post(f"/api/v1/feeds/{feed.json()['id']}/refresh").raise_for_status()
        article_id = client.get("/api/v1/articles").json()["items"][0]["id"]
        detail = f"/api/v1/articles/{article_id}"

        def store(*sources):
            with Session(client.app.state.engine) as db:
                db.execute(
                    update(Article).where(Article.id == article_id).values(body_image_urls=list(sources))
                )
                db.commit()

        yield client, detail, store


@pytest.fixture
def png():
    stream = BytesIO()
    Image.new("RGB", (16, 8)).save(stream, "PNG")
    return stream.getvalue()


def path(detail, source):
    digest = sha256(source.encode("utf-8")).hexdigest()
    return f"{detail}/images/{digest}"


def mock_network(monkeypatch, replies, aliases=None):
    connects = []
    resolved = []
    addresses = {"images.example.org": [PUBLIC_IP], "cdn.example.org": [CDN_IP], **(aliases or {})}

    def getaddrinfo(host, port, **_options):
        resolved.append(host)
        try:
            ips = [str(ipaddress.ip_address(host))]
        except ValueError:
            ips = addresses[host]
        return [(None, None, None, "", (ip, port)) for ip in ips]

    class Pool:
        def __init__(self, address, port, *, server_hostname, ssl_context, timeout):
            assert address in (PUBLIC_IP, CDN_IP)
            assert port == 443
            assert ssl_context.verify_mode == ssl.CERT_REQUIRED
            assert ssl_context.check_hostname
            assert 0 < timeout.connect_timeout <= 3
            assert 0 < timeout.read_timeout <= 5
            self.address = address
            self.hostname = server_hostname

        def urlopen(self, method, target, *, headers, **options):
            assert method == "GET"
            assert headers["Host"] == self.hostname
            assert headers["Accept-Encoding"] == "identity"
            assert {"authorization", "cookie", "proxy-authorization"}.isdisjoint(
                key.lower() for key in headers
            )
            assert options == {"redirect": False, "retries": False, "preload_content": False}
            connects.append((self.hostname, self.address, target))
            reply = replies[self.hostname, target]
            if isinstance(reply, Exception):
                raise reply
            status, headers, data = reply
            return urllib3.HTTPResponse(
                status=status, headers=headers, body=BytesIO(data), preload_content=False
            )

        def close(self):
            pass

    def unexpected_http(*_args, **_options):
        pytest.fail("The image proxy must not connect over HTTP")

    monkeypatch.setattr(fetch.socket, "getaddrinfo", getaddrinfo)
    monkeypatch.setattr(urllib3, "HTTPSConnectionPool", Pool)
    monkeypatch.setattr(urllib3, "HTTPConnectionPool", unexpected_http)
    return resolved, connects


def test_reads_only_saved_reference_and_returns_raster_binary(article, monkeypatch, png):
    client, detail, store = article
    store(SOURCE, CDN)
    before = client.get(detail).json()
    resolved, connects = mock_network(
        monkeypatch,
        {
            ("images.example.org", "/photo.png"): (302, {"Location": CDN}, b""),
            ("cdn.example.org", "/another.png"): (
                200,
                {"Content-Type": "image/png", "Set-Cookie": "ignored=test"},
                png,
            ),
        },
    )
    result = client.get(
        path(detail, SOURCE),
        params={"url": "https://unused.example.org/another.png"},
        headers={"Authorization": "Bearer fixture", "Cookie": "fixture=test"},
    )
    assert result.status_code == 200
    assert result.headers["Content-Type"] == "image/png"
    assert result.headers["X-Content-Type-Options"] == "nosniff"
    assert "Set-Cookie" not in result.headers
    assert result.content == png
    assert resolved == ["images.example.org", "cdn.example.org"]
    assert connects == [
        ("images.example.org", PUBLIC_IP, "/photo.png"),
        ("cdn.example.org", CDN_IP, "/another.png"),
    ]
    assert before["image_urls"] == [SOURCE, CDN]
    assert client.get(detail).json() == before


def test_nonmembers_and_malformed_keys_do_not_reach_network(article, monkeypatch):
    client, detail, store = article
    store(SOURCE)
    resolved, connects = mock_network(monkeypatch, {})
    assert client.get(path(detail, CDN)).json()["code"] == "image_not_found"
    assert client.get(path("/api/v1/articles/2147483647", SOURCE)).status_code == 404
    assert client.get(f"{detail}/images/not-a-digest").status_code == 422
    assert resolved == connects == []


def test_numeric_address_is_used_by_real_transport_without_connecting(article, monkeypatch):
    client, detail, store = article
    store(SOURCE)
    lookups = []
    connections = []

    def getaddrinfo(host, port, *_args, **_options):
        lookups.append(host)
        assert host in {"images.example.org", PUBLIC_IP}
        return [(socket.AF_INET, socket.SOCK_STREAM, socket.IPPROTO_TCP, "", (PUBLIC_IP, port))]

    def connect(_sock, address):
        connections.append(address)
        raise socket.timeout("Local fixture blocks external sockets")

    monkeypatch.setattr(socket, "getaddrinfo", getaddrinfo)
    monkeypatch.setattr(socket.socket, "connect", connect)
    response = client.get(path(detail, SOURCE))
    assert response.status_code == 504
    assert response.json()["code"] == "image_timeout"
    assert lookups == ["images.example.org", PUBLIC_IP]
    assert connections == [(PUBLIC_IP, 443)]


@pytest.mark.parametrize(
    "source",
    [
        "file:///image.png",
        "http://images.example.org/photo.png",
        "https://fixture:fixture@images.example.org/photo.png",
        "https://localhost/image.png",
        "https://host.internal/image.png",
        "https://127.0.0.1/image.png",
        "https://10.0.0.1/image.png",
        "https://169.254.169.254/image.png",
        "https://168.63.129.16/image.png",
        "https://100.100.100.200/image.png",
        "https://224.0.0.1/image.png",
        "https://[::1]/image.png",
        "https://[::ffff:127.0.0.1]/image.png",
        "https://[fd00::1]/image.png",
        "https://[64:ff9b::1]/image.png",
        "https://[3fff::1]/image.png",
    ],
)
def test_blocks_unsafe_saved_image_sources(article, monkeypatch, source):
    client, detail, store = article
    store(source)
    _, connects = mock_network(monkeypatch, {})
    result = client.get(path(detail, source))
    assert result.status_code == 502
    assert result.json()["code"] == "image_source_blocked"
    assert connects == []


def test_blocks_host_resolving_to_a_mix_of_public_and_private_ips(article, monkeypatch):
    client, detail, store = article
    store(SOURCE)
    _, connects = mock_network(
        monkeypatch, {}, {"images.example.org": [PUBLIC_IP, "192.168.1.30"]}
    )
    assert client.get(path(detail, SOURCE)).json()["code"] == "image_source_blocked"
    assert connects == []


@pytest.mark.parametrize(
    ("target", "code", "requests"),
    [
        ("https://127.0.0.1/private.png", "image_source_blocked", 1),
        ("http://cdn.example.org/another.png", "image_source_blocked", 1),
        (SOURCE, "image_unavailable", fetch.MAX_REDIRECTS + 1),
    ],
)
def test_revalidates_and_limits_upstream_redirects(article, monkeypatch, target, code, requests):
    client, detail, store = article
    store(SOURCE)
    _, connects = mock_network(
        monkeypatch, {("images.example.org", "/photo.png"): (302, {"Location": target}, b"")}
    )
    assert client.get(path(detail, SOURCE)).json()["code"] == code
    assert len(connects) == requests
    assert all(host == "images.example.org" for host, _, _ in connects)


@pytest.mark.parametrize(
    ("headers", "body", "code"),
    [
        ({"Content-Type": "text/html"}, b"<html>", "image_invalid"),
        ({"Content-Type": "image/png"}, b"<html>", "image_invalid"),
        ({"Content-Type": "image/svg+xml"}, b"<svg/>", "image_invalid"),
        ({"Content-Type": "image/png", "Content-Length": "1025"}, b"", "image_too_large"),
        ({"Content-Type": "image/png"}, b"x" * 1025, "image_too_large"),
    ],
)
def test_rejects_bad_image_responses(article, monkeypatch, headers, body, code):
    client, detail, store = article
    store(SOURCE)
    monkeypatch.setattr(article_image, "MAX_IMAGE_BYTES", 1024)
    mock_network(monkeypatch, {("images.example.org", "/photo.png"): (200, headers, body)})
    response = client.get(path(detail, SOURCE))
    assert response.status_code == 502
    assert response.json()["code"] == code


def test_mime_must_match_encoded_image(article, monkeypatch, png):
    client, detail, store = article
    store(SOURCE)
    mock_network(monkeypatch, {
        ("images.example.org", "/photo.png"): (200, {"Content-Type": "image/jpeg"}, png)
    })
    assert client.get(path(detail, SOURCE)).json()["code"] == "image_invalid"


@pytest.mark.parametrize(("attribute", "limit"), [("MAX_IMAGE_PIXELS", 127), ("MAX_IMAGE_SIDE", 15)])
def test_rejects_dimensions_before_decoding(article, monkeypatch, png, attribute, limit):
    client, detail, store = article
    store(SOURCE)
    monkeypatch.setattr(article_image, attribute, limit)
    mock_network(monkeypatch, {
        ("images.example.org", "/photo.png"): (200, {"Content-Type": "image/png"}, png)
    })
    assert client.get(path(detail, SOURCE)).json()["code"] == "image_too_large"


def test_image_timeout_leaves_article_detail_available(article, monkeypatch):
    client, detail, store = article
    store(SOURCE)
    before = client.get(detail).json()
    mock_network(monkeypatch, {
        ("images.example.org", "/photo.png"): urllib3.exceptions.ReadTimeoutError(
            None, "/photo.png", "Timed out"
        )
    })
    response = client.get(path(detail, SOURCE))
    assert response.status_code == 504
    assert response.json()["code"] == "image_timeout"
    assert client.get(detail).json() == before


def test_busy_image_proxy_fails_without_making_request(article, monkeypatch):
    client, detail, store = article
    store(SOURCE)
    resolved, connects = mock_network(monkeypatch, {})
    slots = BoundedSemaphore(1)
    monkeypatch.setattr(article_image, "download_slots", slots)
    with slots:
        result = client.get(path(detail, SOURCE))
    assert result.status_code == 503
    assert result.json()["code"] == "image_busy"
    assert resolved == connects == []


def test_missing_raster_decoder_returns_image_error(article, monkeypatch, png):
    client, detail, store = article
    store(SOURCE)

    def unavailable_codec(*_args, **_options):
        raise KeyError("PNG")

    monkeypatch.setattr(Image, "open", unavailable_codec)
    mock_network(monkeypatch, {
        ("images.example.org", "/photo.png"): (200, {"Content-Type": "image/png"}, png)
    })
    result = client.get(path(detail, SOURCE))
    assert result.status_code == 502
    assert result.json()["code"] == "image_invalid"
