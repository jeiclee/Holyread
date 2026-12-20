import json
from concurrent.futures import ThreadPoolExecutor
from threading import Event

import httpx
import pytest
from fastapi.testclient import TestClient

from app.fetch import FetchedFeed
from app.main import create_app
from app.translation_provider import CHUNK_LENGTH, MAX_SOURCE_LENGTH, QwenMT

API = "/api/v1"
BASE = "https://translation-fixture.example.org/compatible-mode/v1"
ORIGINAL = "First paragraph.\n\nSecond paragraph."
TRANSLATED = "文章与笔记\n\n第一段。\n\n第二段。"


@pytest.fixture
def qwen_env(monkeypatch):
    monkeypatch.setenv("DASHSCOPE_API_KEY", "fixture-key")
    monkeypatch.setenv("DASHSCOPE_BASE_URL", BASE)


def mock_app(database, sample, handler):
    def fetcher(url, *_validators):
        return FetchedFeed(url, sample("rss"))

    return create_app(
        database, fetcher, translation_provider=QwenMT(transport=httpx.MockTransport(handler))
    )


def article_path(client):
    feed = client.post(f"{API}/feeds", json={"url": "https://example.org/feed.xml"})
    feed.raise_for_status()
    client.post(f"{API}/feeds/{feed.json()['id']}/refresh").raise_for_status()
    article = client.get(f"{API}/articles").raise_for_status().json()["items"][0]
    return f"{API}/articles/{article['id']}"


def success(text=TRANSLATED):
    return httpx.Response(
        200, json={"choices": [{"finish_reason": "stop", "message": {"content": text}}]}
    )


def no_remote_call(_request):
    pytest.fail("A provider HTTP call was not expected.")


def test_translation_cached_on_post_and_detail(database, sample, qwen_env, monkeypatch):
    requests = []

    def vendor(request):
        assert str(request.url) == f"{BASE}/chat/completions"
        assert request.headers["authorization"] == "Bearer fixture-key"
        payload = json.loads(request.content)
        assert payload == {
            "model": "qwen-mt-flash",
            "messages": [{"role": "user", "content": f"Article & notes\n\n{ORIGINAL}"}],
            "translation_options": {"source_lang": "auto", "target_lang": "Chinese"},
        }
        requests.append(payload)
        return success()

    with TestClient(mock_app(database, sample, vendor)) as client:
        path = article_path(client)
        first = client.post(f"{path}/translate").raise_for_status().json()
        assert first["status"] == "translated"
        assert first["translated_content"] == TRANSLATED
        assert not first["cached"]
        alternate = path.replace("/api/v1/", "/api/") + "/translate"
        second = client.post(alternate).raise_for_status().json()
        assert second == {**first, "cached": True}
        assert len(requests) == 1

    monkeypatch.delenv("DASHSCOPE_API_KEY")
    with TestClient(mock_app(database, sample, no_remote_call)) as restarted:
        detail = restarted.get(path).raise_for_status().json()
        assert detail["body"] == ORIGINAL
        assert detail["title"] == "Article & notes"
        assert detail["translation"] == {
            "translated_content": TRANSLATED,
            "translated_at": first["translated_at"],
        }
        assert restarted.post(f"{path}/translate").raise_for_status().json()["cached"]
        status = restarted.patch(f"{path}/state", json={"is_saved": True, "is_read": True})
        assert status.raise_for_status().json()["translation"] == detail["translation"]
        assert status.json()["is_saved"] and status.json()["is_read"]


@pytest.mark.parametrize(
    ("variable", "code"),
    [
        ("DASHSCOPE_API_KEY", "translation_key_missing"),
        ("DASHSCOPE_BASE_URL", "translation_base_url"),
    ],
)
def test_missing_provider_configuration(database, sample, qwen_env, monkeypatch, variable, code):
    monkeypatch.delenv(variable)
    with TestClient(mock_app(database, sample, no_remote_call)) as client:
        path = article_path(client)
        response = client.post(f"{path}/translate")
        assert response.status_code == 503
        assert response.json()["code"] == code
        assert variable in response.json()["message"]
        detail = client.get(path).raise_for_status().json()
        assert detail["body"] == ORIGINAL and detail["translation"] is None


@pytest.mark.parametrize(
    ("vendor_response", "status", "code"),
    [
        (httpx.Response(401, text="RAW_PROVIDER_BODY"), 502, "translation_auth"),
        (httpx.Response(429), 503, "translation_rate_limit"),
        (httpx.Response(500, text="RAW_PROVIDER_BODY"), 502, "translation_failed"),
        (
            httpx.Response(
                200,
                json={"choices": [{"finish_reason": "length", "message": {"content": "部分译文"}}]},
            ),
            502,
            "translation_incomplete",
        ),
    ],
)
def test_failed_translation_keeps_original_and_allows_retry(
    database, sample, qwen_env, vendor_response, status, code, caplog
):
    responses = iter([vendor_response, success()])
    with TestClient(mock_app(database, sample, lambda _: next(responses))) as client:
        path = article_path(client)
        failure = client.post(f"{path}/translate")
        assert failure.status_code == status
        assert failure.json()["code"] == code
        assert "RAW_PROVIDER_BODY" not in failure.text + caplog.text
        assert "fixture-key" not in failure.text + caplog.text
        original = client.get(path).raise_for_status().json()
        assert original["body"] == ORIGINAL and original["translation"] is None
        assert (
            client.post(f"{path}/translate").raise_for_status().json()["translated_content"]
            == TRANSLATED
        )


def test_provider_timeout(database, sample, qwen_env):
    def vendor(request):
        raise httpx.ReadTimeout("Unexpected fixture timeout", request=request)

    with TestClient(mock_app(database, sample, vendor)) as client:
        path = article_path(client)
        response = client.post(f"{path}/translate")
        assert response.status_code == 504
        assert response.json()["code"] == "translation_timeout"


def test_refresh_invalidates_translation(database, sample, qwen_env):
    updated = False
    calls = []

    def fetcher(url, *_validators):
        data = sample("rss")
        if updated:
            data = data.replace(b"Second paragraph.", b"Revised final paragraph.")
        return FetchedFeed(url, data)

    def vendor(request):
        calls.append(json.loads(request.content)["messages"][0]["content"])
        return success("修改后的中文译文" if updated else TRANSLATED)

    app = create_app(
        database, fetcher, translation_provider=QwenMT(transport=httpx.MockTransport(vendor))
    )
    with TestClient(app) as client:
        path = article_path(client)
        client.post(f"{path}/translate").raise_for_status()
        updated = True
        feed_id = client.get(f"{API}/feeds").raise_for_status().json()[0]["id"]
        client.post(f"{API}/feeds/{feed_id}/refresh").raise_for_status()
        assert client.get(path).raise_for_status().json()["translation"] is None
        revised = client.post(f"{path}/translate").raise_for_status().json()
        assert not revised["cached"]
        assert revised["translated_content"] == "修改后的中文译文"
        assert len(calls) == 2 and calls[-1].endswith("Revised final paragraph.")


def test_concurrent_translation_preserves_article_state_writes(database, sample, qwen_env):
    reached_vendor = Event()
    release_vendor = Event()
    calls = []

    def vendor(request):
        calls.append(request)
        reached_vendor.set()
        assert release_vendor.wait(timeout=5)
        return success()

    with TestClient(mock_app(database, sample, vendor)) as client:
        path = article_path(client)
        with ThreadPoolExecutor(max_workers=1) as executor:
            first = executor.submit(client.post, f"{path}/translate")
            try:
                assert reached_vendor.wait(timeout=5)
                duplicate = client.post(f"{path}/translate")
                assert duplicate.status_code == 409
                assert duplicate.json()["code"] == "translation_in_progress"
                client.patch(f"{path}/state", json={"is_saved": True}).raise_for_status()
            finally:
                release_vendor.set()
            assert (
                first.result(timeout=5).raise_for_status().json()["translated_content"]
                == TRANSLATED
            )
        assert len(calls) == 1
        assert client.get(path).raise_for_status().json()["is_saved"]


@pytest.mark.parametrize("source_size", [CHUNK_LENGTH * 2 + 17, MAX_SOURCE_LENGTH + 1])
def test_long_articles_split_or_reject_without_truncation(database, sample, qwen_env, source_size):
    body = "a" * source_size + "END"

    def long_rss(_kind):
        return sample("rss").replace(b"First paragraph.", body.encode())

    inputs = []

    def vendor(request):
        text = json.loads(request.content)["messages"][0]["content"]
        assert len(text) <= CHUNK_LENGTH
        inputs.append(text)
        return success(f"第 {len(inputs)} 段")

    with TestClient(mock_app(database, long_rss, vendor)) as client:
        path = article_path(client)
        result = client.post(f"{path}/translate")
        if source_size > MAX_SOURCE_LENGTH:
            assert result.status_code == 422
            assert result.json()["code"] == "translation_too_long"
            assert not inputs
        else:
            assert result.raise_for_status().json()["translated_content"] == "\n\n".join(
                f"第 {index} 段" for index in range(1, len(inputs) + 1)
            )
            assert len(inputs) > 1
            assert "".join(inputs).count("a") == (
                f"Article & notes\n\n{body}\n\nSecond paragraph."
            ).count("a")
            assert "END" in "".join(inputs)
