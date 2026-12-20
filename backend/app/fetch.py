import ipaddress
import logging
import socket
import ssl
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from time import monotonic
from urllib.parse import urljoin, urlsplit, urlunsplit

import certifi
import urllib3
from urllib3.exceptions import HTTPError, TimeoutError

from .errors import APIProblem

MAX_BYTES = 5 * 1024 * 1024
MAX_REDIRECTS = 4
PUBLIC_IPV6 = ipaddress.ip_network("2000::/3")
DOCUMENTATION_IPV6 = ipaddress.ip_network("3fff::/20")
AZURE_PLATFORM_ADDRESS = ipaddress.ip_address("168.63.129.16")
TLS = ssl.create_default_context(cafile=certifi.where())
USER_AGENT = "Holyread/0.1 (RSS reader)"
logger = logging.getLogger(__name__)


class FeedError(APIProblem):
    pass


@dataclass(frozen=True)
class FetchedFeed:
    url: str
    data: bytes | None
    etag: str | None = None
    last_modified: str | None = None


@dataclass(frozen=True)
class FetchedResource:
    url: str
    data: bytes | None
    headers: Mapping[str, str]


def normalize_url(value: str) -> str:
    value = value.strip()
    try:
        if len(value) > 2048 or "\\" in value or any(ord(char) < 33 for char in value):
            raise ValueError
        parts = urlsplit(value)
        if parts.scheme not in ("http", "https") or not parts.hostname:
            raise ValueError
        if parts.username is not None or parts.password is not None:
            raise ValueError
        host = parts.hostname.rstrip(".").encode("idna").decode("ascii")
        if not host or "%" in host:
            raise ValueError
        authority = f"[{host}]" if ":" in host else host
        default_port = 443 if parts.scheme == "https" else 80
        if parts.port == 0:
            raise ValueError
        if parts.port is not None and parts.port != default_port:
            authority += f":{parts.port}"
        return urlunsplit((parts.scheme, authority, parts.path or "/", parts.query, ""))
    except (ValueError, UnicodeError) as error:
        raise FeedError("invalid_url", "请输入有效的 HTTP 或 HTTPS 订阅地址。") from error


def public_address(host: str, port: int) -> str:
    if host == "localhost" or host.endswith(
        (".localhost", ".local", ".localdomain", ".lan", ".internal", ".home.arpa")
    ):
        raise FeedError("private_address", "订阅地址必须指向公开网站。")
    try:
        addresses = [
            ipaddress.ip_address(result[4][0])
            for result in socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
        ]
    except (OSError, ValueError) as error:
        raise FeedError("dns_failed", "无法找到订阅网站，请检查地址后重试。", 502) from error
    if not addresses or any(
        not ip.is_global
        or ip.is_multicast
        or ip.is_reserved
        or ip == AZURE_PLATFORM_ADDRESS
        or (
            isinstance(ip, ipaddress.IPv6Address)
            and (
                ip not in PUBLIC_IPV6
                or ip in DOCUMENTATION_IPV6
                or ip.sixtofour is not None
                or ip.teredo is not None
            )
        )
        for ip in addresses
    ):
        raise FeedError("private_address", "订阅地址必须指向公开网站。")

    # Prefer IPv4 on developer machines without a working IPv6 route.
    return str(min(addresses, key=lambda ip: ip.version))


def fetch_feed(
    value: str, etag: str | None = None, last_modified: str | None = None
) -> FetchedFeed:
    headers = {
        "Accept": "application/atom+xml, application/rss+xml, application/xml, text/xml, */*",
    }
    if etag:
        headers["If-None-Match"] = etag
    if last_modified:
        headers["If-Modified-Since"] = last_modified

    fetched = fetch_resource(value, headers=headers, max_bytes=MAX_BYTES, empty_statuses=(304,))
    if fetched.data is None:
        return FetchedFeed(fetched.url, None, etag, last_modified)
    return FetchedFeed(
        fetched.url, fetched.data, fetched.headers.get("ETag"), fetched.headers.get("Last-Modified")
    )


def fetch_resource(
    value: str,
    *,
    headers: Mapping[str, str],
    max_bytes: int,
    empty_statuses: tuple[int, ...] = (),
    content_types: tuple[str, ...] = (),
    before_request: Callable[[str], None] | None = None,
    https_only: bool = False,
) -> FetchedResource:
    url = normalize_url(value)
    request_headers = {**headers, "Accept-Encoding": "identity", "User-Agent": USER_AGENT}
    deadline = monotonic() + 10
    for hop in range(MAX_REDIRECTS + 1):
        parts = urlsplit(url)
        if https_only and parts.scheme != "https":
            raise FeedError("insecure_url", "图片地址必须使用 HTTPS。")
        host = parts.hostname
        assert host is not None
        port = parts.port or (443 if parts.scheme == "https" else 80)
        address = public_address(host, port)
        if before_request is not None:
            before_request(url)
        remaining = deadline - monotonic()
        if remaining <= 0:
            raise FeedError("feed_timeout", "订阅源响应超时，请稍后重试。", 504)
        # Connect to the vetted address while verifying TLS against the original hostname.
        timeout = urllib3.Timeout(connect=min(3, remaining), read=min(5, remaining))
        if parts.scheme == "https":
            pool = urllib3.HTTPSConnectionPool(
                address, port, server_hostname=host, ssl_context=TLS, timeout=timeout
            )
        else:
            pool = urllib3.HTTPConnectionPool(address, port, timeout=timeout)
        path = urlunsplit(("", "", parts.path, parts.query, ""))
        response = None
        try:
            response = pool.urlopen(
                "GET",
                path,
                headers={**request_headers, "Host": parts.netloc},
                redirect=False,
                retries=False,
                preload_content=False,
            )
            logger.info("Resource fetch status=%d", response.status)
            if response.status in (301, 302, 303, 307, 308):
                location = response.headers.get("Location")
                if not location or hop == MAX_REDIRECTS:
                    raise FeedError("feed_redirect", "订阅地址重定向失败。", 502)
                url = normalize_url(urljoin(url, location))
                request_headers.pop("If-None-Match", None)
                request_headers.pop("If-Modified-Since", None)
                continue
            if response.status in empty_statuses:
                return FetchedResource(url, None, response.headers)
            if response.status == 429:
                raise FeedError("feed_rate_limited", "订阅源限制了访问频率，请稍后重试。", 503)
            if response.status != 200:
                raise FeedError("feed_unavailable", "订阅网站暂时无法访问，请稍后重试。", 502)
            if response.headers.get("Content-Encoding", "identity").lower() != "identity":
                raise FeedError("feed_encoding", "订阅源返回了不受支持的压缩格式。", 502)
            content_type = response.headers.get("Content-Type", "").split(";", 1)[0].strip().lower()
            if content_types and content_type not in content_types:
                raise FeedError("unsupported_content_type", "网页返回的内容格式不受支持。", 502)
            size = response.headers.get("Content-Length", "").strip().lstrip("0")
            if (
                size.isascii()
                and size.isdecimal()
                and (len(size) > len(str(max_bytes)) or int(size) > max_bytes)
            ):
                raise FeedError("feed_too_large", "订阅内容过大，无法读取。")

            data = bytearray()
            while chunk := response.read1(64 * 1024):
                data.extend(chunk)
                if len(data) > max_bytes:
                    raise FeedError("feed_too_large", "订阅内容过大，无法读取。")
                if monotonic() >= deadline:
                    raise FeedError("feed_timeout", "订阅源响应超时，请稍后重试。", 504)
            return FetchedResource(url, bytes(data), response.headers)
        except TimeoutError as error:
            raise FeedError("feed_timeout", "订阅源响应超时，请稍后重试。", 504) from error
        except (HTTPError, OSError) as error:
            logger.info("Resource fetch failed error=%s", type(error).__name__)
            raise FeedError("feed_unavailable", "无法连接订阅网站，请稍后重试。", 502) from error
        finally:
            if response is not None:
                response.close()
            pool.close()
    raise FeedError("feed_redirect", "订阅地址重定向失败。", 502)
