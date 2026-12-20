import logging
from hashlib import sha256
from io import BytesIO
from struct import error as StructError
from threading import BoundedSemaphore

from PIL import Image

from .errors import APIProblem
from .fetch import FeedError, fetch_resource

IMAGE_FORMATS = {
    "image/avif": "AVIF",
    "image/gif": "GIF",
    "image/jpeg": "JPEG",
    "image/png": "PNG",
    "image/webp": "WEBP",
}
MAX_IMAGE_BYTES = 8 * 1024 * 1024
MAX_IMAGE_PIXELS = 20_000_000
MAX_IMAGE_SIDE = 16_384
download_slots = BoundedSemaphore(3)
logger = logging.getLogger(__name__)


def image_key(source: str) -> str:
    return sha256(source.encode("utf-8")).hexdigest()


def fetch_article_image(source: str) -> tuple[bytes, str]:
    if not download_slots.acquire(blocking=False):
        raise APIProblem("image_busy", "图片服务繁忙，请稍后重试。", 503)
    try:
        response = fetch_resource(
            source,
            headers={"Accept": ", ".join(IMAGE_FORMATS)},
            content_types=tuple(IMAGE_FORMATS),
            max_bytes=MAX_IMAGE_BYTES,
            https_only=True,
        )
        media_type = response.headers["Content-Type"].split(";", 1)[0].strip().lower()
        if not response.data:
            raise APIProblem("image_invalid", "图片内容无法读取。", 502)
        validate_image(response.data, media_type)
        return response.data, media_type
    except FeedError as error:
        logger.info("Article image fetch failed code=%s", error.code)
        if error.code in {"invalid_url", "private_address", "insecure_url"}:
            raise APIProblem("image_source_blocked", "图片地址不符合安全要求。", 502) from error
        if error.code == "feed_too_large":
            raise APIProblem("image_too_large", "图片文件过大。", 502) from error
        if error.code == "feed_timeout":
            raise APIProblem("image_timeout", "图片加载超时。", 504) from error
        if error.code == "unsupported_content_type":
            raise APIProblem("image_invalid", "图片格式不受支持。", 502) from error
        raise APIProblem("image_unavailable", "暂时无法读取图片。", 502) from error
    finally:
        download_slots.release()


def validate_image(data: bytes, media_type: str) -> None:
    try:
        with Image.open(BytesIO(data), formats=[IMAGE_FORMATS[media_type]]) as image:
            width, height = image.size
            if not (
                0 < width <= MAX_IMAGE_SIDE
                and 0 < height <= MAX_IMAGE_SIDE
                and width * height <= MAX_IMAGE_PIXELS
            ):
                raise APIProblem("image_too_large", "图片尺寸过大。", 502)
            image.load()
    except Image.DecompressionBombError as error:
        raise APIProblem("image_too_large", "图片尺寸过大。", 502) from error
    except (OSError, ValueError, SyntaxError, EOFError, OverflowError, KeyError, StructError) as error:
        logger.info("Article image decoding failed type=%s", type(error).__name__)
        raise APIProblem("image_invalid", "图片内容无法读取。", 502) from error
