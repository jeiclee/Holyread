import logging
import os
from time import monotonic
from typing import Protocol
from urllib.parse import urlsplit

import httpx

from .errors import APIProblem

MODEL = "qwen-mt-flash"
MAX_SOURCE_LENGTH = 16_000
CHUNK_LENGTH = 2_200
TOTAL_TIMEOUT = 110
logger = logging.getLogger(__name__)


class TranslationProvider(Protocol):
    def translate(self, source: str) -> str: ...


def split_for_translation(source: str) -> list[str]:
    chunks = []
    while len(source) > CHUNK_LENGTH:
        end = source.rfind("\n\n", 0, CHUNK_LENGTH + 1)
        if end < CHUNK_LENGTH // 2:
            end = max(
                source.rfind("\n", 0, CHUNK_LENGTH + 1),
                source.rfind(" ", 0, CHUNK_LENGTH + 1),
            )
        if end < CHUNK_LENGTH // 2:
            end = CHUNK_LENGTH
        if chunk := source[:end].strip():
            chunks.append(chunk)
        source = source[end:].lstrip()
    if source:
        chunks.append(source)
    return chunks


def endpoint_from_environment() -> str:
    value = os.environ.get("DASHSCOPE_BASE_URL", "").strip().rstrip("/")
    try:
        url = urlsplit(value)
        if (
            url.scheme == "https"
            and url.hostname
            and url.port in (None, 443)
            and url.username is None
            and url.password is None
            and url.path == "/compatible-mode/v1"
            and not url.query
            and not url.fragment
        ):
            return f"{value}/chat/completions"
    except ValueError:
        pass
    raise APIProblem(
        "translation_base_url",
        "请在后端设置与阿里云 API Key 同地域的 DASHSCOPE_BASE_URL 后重试。",
        503,
    )


class QwenMT:
    def __init__(self, transport: httpx.BaseTransport | None = None) -> None:
        self.transport = transport

    def translate(self, source: str) -> str:
        key = os.environ.get("DASHSCOPE_API_KEY", "").strip()
        if not key:
            raise APIProblem(
                "translation_key_missing",
                "翻译服务尚未配置，请在后端设置 DASHSCOPE_API_KEY 后重试。",
                503,
            )
        if not key.isascii() or not key.isprintable() or any(char.isspace() for char in key):
            raise APIProblem("translation_auth", "请检查后端设置的阿里云 API Key 格式。", 503)
        endpoint = endpoint_from_environment()
        deadline = monotonic() + TOTAL_TIMEOUT
        with httpx.Client(
            headers={"Authorization": f"Bearer {key}"},
            follow_redirects=False,
            trust_env=False,
            transport=self.transport,
        ) as client:
            translated = [
                self.translate_chunk(client, endpoint, chunk, deadline)
                for chunk in split_for_translation(source)
            ]
        return "\n\n".join(translated)

    def translate_chunk(
        self, client: httpx.Client, endpoint: str, chunk: str, deadline: float
    ) -> str:
        remaining = deadline - monotonic()
        if remaining <= 0:
            raise APIProblem("translation_timeout", "翻译超时，请稍后重试。", 504)
        try:
            response = client.post(
                endpoint,
                timeout=httpx.Timeout(min(22, remaining), connect=min(5, remaining)),
                json={
                    "model": MODEL,
                    "messages": [{"role": "user", "content": chunk}],
                    "translation_options": {"source_lang": "auto", "target_lang": "Chinese"},
                },
            )
        except httpx.TimeoutException:
            raise APIProblem("translation_timeout", "翻译超时，请稍后重试。", 504) from None
        except (httpx.RequestError, UnicodeError, ValueError) as error:
            logger.info("Qwen-MT request failed error=%s", type(error).__name__)
            raise APIProblem(
                "translation_unavailable", "暂时无法连接翻译服务，请稍后重试。", 502
            ) from None

        logger.info("Qwen-MT response status=%d", response.status_code)
        if response.status_code in (401, 403):
            raise APIProblem("translation_auth", "阿里云验证失败，请检查 API Key 和地域配置。", 502)
        if response.status_code == 429:
            raise APIProblem("translation_rate_limit", "翻译请求暂时受限，请稍后重试。", 503)
        if not response.is_success:
            raise APIProblem("translation_failed", "阿里云翻译请求失败，请稍后重试。", 502)

        try:
            choice = response.json()["choices"][0]
            content = choice["message"]["content"]
            if choice["finish_reason"] == "stop" and isinstance(content, str) and content.strip():
                return content.strip()
        except (IndexError, KeyError, TypeError, ValueError):
            pass
        raise APIProblem("translation_incomplete", "翻译服务返回的译文不完整，请重试。", 502)
