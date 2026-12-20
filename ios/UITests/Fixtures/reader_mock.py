"""用法：python3 -B ios/UITests/Fixtures/reader_mock.py"""
import argparse
import json
import re
import ssl
import threading
import time
from base64 import b64decode
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

DATE = "2026-11-23T01:00:00Z"
NEW_ARTICLE_DATE = "2026-11-24T01:00:00Z"
LONG_BODY = "\n\n".join(
    f"第 {number} 段。这里是供模拟器验证排版、系统字号和阅读进度的长文正文。"
    "页面滚动时，现有的阅读状态和收藏状态各自保留。"
    for number in range(1, 41)
)
SHORT_BODY = "更新后的全文。\n\n这是从详情返回的第二段正文。"
IMAGE_URL = "https://images.reader.test/photo.png"
IMAGE_KEY = sha256(IMAGE_URL.encode()).hexdigest()
FULL_TEXT_POLLS = 4
IMAGE_PNG = b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAEAAAAAoCAIAAADBrGu+AAAAWUlEQVR4nO3PUQkAIBTAwJfGdMYyqCH8OITBAtxm7fN1wwUNa"
    "EEDWtCAFjSgBQ1oQQNa0IAWNKAFDWhBA1rQgBY0oAUNaEEDWtCAFjSgBQ1oQQNa0IAWPHYBFUwctWPAv48AAAAASUVORK5CYII="
)
CATALOG = [
    ("Al Jazeera English", "World", []),
    ("Ars Technica", "Technology", []),
    ("BBC World", "World", []),
    ("MIT Technology Review", "Technology", ["人工智能"]),
    ("NASA", "Science", []),
    ("Nature", "Science", []),
    ("ScienceDaily", "Science", []),
    ("TechCrunch", "Technology", ["人工智能"]),
    ("The Guardian World", "World", []),
    ("The Verge", "Technology", ["人工智能"]),
]


def feed(feed_id):
    return {
        "id": feed_id,
        "title": f"测试订阅 {feed_id}",
        "url": f"https://feeds.reader.test/{feed_id}",
        "description": "本地界面测试订阅",
        "fetched_at": DATE,
    }


class ReaderState:
    def __init__(self, scenario):
        self.scenario = scenario
        self.feeds = {1, 2}
        self.saved = {41}
        self.read = {40}
        self.article_ids = {40, 41, 43}
        self.translations = {}
        self.detail_reads = {}
        self.refreshes = {}
        self.refresh_requests = 0
        self.held_refresh_id = None
        self.read_operations = {}
        self.full_text_jobs = {}
        self.full_text_requests = 0
        self.disconnected = False
        if scenario.startswith("long"):
            self.translations[41] = "长文章译文\n\n" + LONG_BODY
        elif scenario.startswith("summary"):
            self.translations[41] = "摘要译文标题\n\n这是一段简体中文摘要译文。"
        elif scenario.startswith(("m1", "offline")):
            self.translations[41] = "缓存译文标题\n\n这是预先缓存的简体中文译文。"

    def article(self, article_id):
        feed_id = {40: 2, 41: 1, 42: 3, 43: 105, 44: 1}[article_id]
        date = NEW_ARTICLE_DATE if article_id == 44 else DATE
        return {
            "id": article_id,
            "feed_id": feed_id,
            "feed_title": f"测试订阅 {feed_id}",
            "title": "长文阅读" if self.scenario.startswith("long") else f"阅读示例 {article_id}",
            "author": "示例作者",
            "url": f"https://article.reader.test/{article_id}",
            "summary": "这是 RSS 摘要。",
            "published_at": date,
            "sort_at": date,
            "is_read": article_id in self.read,
            "is_saved": article_id in self.saved,
            "saved_at": DATE if article_id in self.saved else None,
        }

    def detail(self, article_id):
        item = self.article(article_id)
        body, summary, images = "用于界面测试的正文。\n\n这是正文第二段。", False, []
        if article_id == 41:
            if self.scenario.startswith("upgrade"):
                if self.detail_reads.get(article_id, 0) <= 1:
                    body, summary = item["summary"], True
                else:
                    body = SHORT_BODY
                    images = [IMAGE_URL, "https://images.reader.test/missing.png"]
            elif self.scenario.startswith("explicit"):
                if (self.full_text_jobs.get(article_id, 0) >= FULL_TEXT_POLLS
                        and not self.scenario.startswith("explicit-failure")):
                    body, images = SHORT_BODY, [IMAGE_URL]
                else:
                    body, summary = item["summary"], True
            elif self.scenario.startswith(("summary", "failure")):
                body, summary = item["summary"], True
            elif self.scenario.startswith("long"):
                body = LONG_BODY
            elif self.scenario.startswith("empty"):
                body = " \n　\t"
            elif self.scenario.startswith("m1"):
                images = [IMAGE_URL]
        translation = self.translations.get(article_id)
        return dict(item, body=body, body_is_summary=summary, image_urls=images,
                    translation={"translated_content": translation, "translated_at": DATE} if translation else None)

    def catalog(self, query):
        category = query.get("category", [""])[0].casefold()
        search = query.get("q", [""])[0].strip().casefold()
        feeds = []
        for feed_id, (name, group, keywords) in enumerate(CATALOG, start=101):
            if category and category != group.casefold():
                continue
            if search and not any(search in value.casefold() for value in [name, group, *keywords]):
                continue
            feeds.append({
                "feed_id": feed_id, "name": name, "description": f"{name} 示例目录",
                "category": group, "keywords": keywords, "country": "GB", "language": "en",
                "icon_url": None, "feed_url": f"https://feeds.reader.test/{feed_id}",
                "is_subscribed": feed_id in self.feeds,
            })
        offset = int(query.get("offset", ["0"])[0])
        limit = int(query.get("limit", ["30"])[0])
        return feeds[offset:offset + limit]

    def refresh(self, operation_id, *, poll=False):
        if operation_id not in self.refreshes:
            if poll:
                return 404, {"message": "找不到这次刷新。"}
            self.refreshes[operation_id] = {"polls": 0, "added": int(44 not in self.article_ids)}
            if self.scenario.startswith("m1-pull") and self.refresh_requests == 3:
                self.held_refresh_id = operation_id
        state = self.refreshes[operation_id]
        if poll:
            state["polls"] += 1
        finished = state["polls"] >= 2 and operation_id != self.held_refresh_id
        added = state["added"] if finished else 0
        if finished:
            self.article_ids.add(44)
        sources = [
            {
                "feed_id": 1, "title": "测试订阅 1",
                "status": ("updated" if added else "no_new_articles") if finished else "running",
                "new_articles": added,
            },
            {
                "feed_id": 2, "title": "测试订阅 2", "status": "failed" if finished else "queued",
                "new_articles": 0, "message": "测试来源暂时不可用。" if finished else None,
            },
        ]
        return 200, {
            "id": operation_id, "status": "completed" if finished else "running",
            "total_sources": 2, "completed_sources": 2 if finished else 0,
            "new_articles": added, "successful_sources": int(finished), "sources": sources,
        }

    def route(self, method, path, query, payload):
        if method == "GET" and path == "test/activity":
            return 200, {
                "detail_requests": self.detail_reads.get(41, 0),
                "full_text_requests": self.full_text_requests,
                "refresh_requests": self.refresh_requests,
            }
        if method == "POST" and path in {"test/disconnect", "test/reconnect"}:
            self.disconnected = path == "test/disconnect"
            return 204, None
        if method == "POST" and path == "test/resume-refresh":
            self.held_refresh_id = None
            return 204, None
        if self.disconnected:
            return None, None

        if (
            method == "GET"
            and path == f"articles/41/images/{IMAGE_KEY}"
            and IMAGE_URL in self.detail(41)["image_urls"]
        ):
            return 200, IMAGE_PNG
        if method == "GET" and path == "feeds":
            return 200, [feed(feed_id) for feed_id in sorted(self.feeds)]
        if method == "GET" and path == "catalog/feeds":
            return 200, self.catalog(query)
        if method == "POST" and path == "feeds/preview":
            return 200, {"title": "测试订阅", "description": "Mock", "articles": [{"title": "阅读示例"}]}
        if method == "POST" and path == "feeds":
            self.feeds.add(3)
            return 200, feed(3)
        if method == "POST" and path == "feeds/3/refresh" and 3 in self.feeds:
            self.article_ids.add(42)
            return 200, feed(3)
        if method == "POST" and path == "feeds/refresh":
            self.refresh_requests += 1
            return self.refresh(payload["operation_id"])
        if method == "GET" and path.startswith("feeds/refresh/"):
            return self.refresh(path.rsplit("/", 1)[-1], poll=True)

        subscription = re.fullmatch(r"subscriptions/(\d+)", path)
        if subscription and method in {"PUT", "DELETE"}:
            feed_id = int(subscription[1])
            if method == "PUT":
                self.feeds.add(feed_id)
                return 200, feed(feed_id)
            self.feeds.discard(feed_id)
            return 204, None

        if method == "GET" and path == "articles":
            stream = query.get("stream", ["all"])[0]
            articles = [self.article(i) for i in sorted(self.article_ids, reverse=True)]
            if stream == "saved":
                articles = [row for row in articles if row["is_saved"]]
            elif stream == "feed":
                articles = [row for row in articles if row["feed_id"] == int(query["feed_id"][0])]
            else:
                articles = [row for row in articles if row["feed_id"] in self.feeds]
                if stream == "unread":
                    articles = [row for row in articles if not row["is_read"]]
            return 200, {"items": articles, "next_cursor": None}

        if method == "POST" and path == "articles/mark-all-read":
            operation_id = payload["operation_id"]
            if operation_id not in self.read_operations:
                self.read_operations[operation_id] = len(self.article_ids - self.read)
                self.read.update(self.article_ids)
            return 200, {"operation_id": operation_id, "updated_count": self.read_operations[operation_id]}
        if method == "GET" and path.startswith("articles/mark-all-read/"):
            operation_id = path.rsplit("/", 1)[-1]
            if operation_id not in self.read_operations:
                return 404, {"message": "找不到这次已阅操作。"}
            return 200, {"operation_id": operation_id, "updated_count": self.read_operations[operation_id]}

        match = re.fullmatch(r"articles/(40|41|42|43|44)(?:/(state|translate|full-text))?", path)
        if match:
            article_id, action = int(match[1]), match[2]
            if method == "GET" and not action:
                self.detail_reads[article_id] = self.detail_reads.get(article_id, 0) + 1
                if self.scenario.startswith("failure") and self.detail_reads[article_id] > 1:
                    return 503, {"message": "测试服务暂不可用。"}
                return 200, self.detail(article_id)
            if method == "PATCH" and action == "state":
                for key, collection in (("is_read", self.read), ("is_saved", self.saved)):
                    if key in payload:
                        (collection.add if payload[key] else collection.discard)(article_id)
                return 200, self.detail(article_id)
            if method == "POST" and action == "translate":
                self.translations[article_id] = "简体中文译文标题\n\n这是经 Mock 验证的译文。"
                return 200, dict(self.detail(article_id)["translation"], status="translated", cached=False)
            if method == "POST" and action == "full-text":
                self.full_text_requests += 1
                self.full_text_jobs.setdefault(article_id, 0)
                return 202, {"article_id": article_id, "status": "queued"}
            if method == "GET" and action == "full-text" and article_id in self.full_text_jobs:
                self.full_text_jobs[article_id] += 1
                if self.full_text_jobs[article_id] < FULL_TEXT_POLLS:
                    return 200, {"article_id": article_id, "status": "running"}
                if self.scenario.startswith("explicit-failure"):
                    return 200, {"article_id": article_id, "status": "failed"}
                self.translations.pop(article_id, None)
                return 200, {"article_id": article_id, "status": "completed"}
        return 404, {"message": "没有找到模拟接口。"}


class MockReaderHandler(BaseHTTPRequestHandler):
    sessions = {}
    lock = threading.Lock()

    def dispatch(self, method):
        url = urlsplit(self.path)
        headers = self.headers
        data = self.rfile.read(int(headers.get("Content-Length", 0)))
        payload = json.loads(data) if data else {}
        scope, _, path = url.path.partition("/api/v1/")
        if not path:
            self.respond(404, {"message": "没有找到模拟接口。"})
            return
        with self.lock:
            state = self.sessions.setdefault(scope, ReaderState(scope.strip("/")))
            status, body = state.route(method, path, parse_qs(url.query), payload)
        if status is None:
            self.log_request("-")
            self.close_connection = True
            return
        if method == "GET" and path == "articles/41" and scope.startswith("/upgrade"):
            time.sleep(0.18)
        self.respond(status, body)

    def respond(self, status, body):
        if isinstance(body, bytes):
            data, media_type = body, "image/png"
        else:
            data = json.dumps(body, ensure_ascii=False).encode() if body is not None else b""
            media_type = "application/json"
        self.send_response(status)
        self.send_header("Content-Type", media_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if data:
            self.wfile.write(data)

    def do_GET(self):
        self.dispatch("GET")

    def do_POST(self):
        self.dispatch("POST")

    def do_PATCH(self):
        self.dispatch("PATCH")

    def do_PUT(self):
        self.dispatch("PUT")

    def do_DELETE(self):
        self.dispatch("DELETE")


class MockModelHandler(MockReaderHandler):
    disconnected = False
    translation_requests = 0

    def do_GET(self):
        if self.path != "/v1/test/translation-requests":
            self.respond(404, {"message": "没有找到模拟接口。"})
            return
        with self.lock:
            count = type(self).translation_requests
        self.respond(200, count)

    def do_POST(self):
        if self.path in {"/v1/test/disconnect", "/v1/test/reconnect"}:
            with self.lock:
                type(self).disconnected = self.path == "/v1/test/disconnect"
            self.respond(204, None)
            return
        if self.path != "/v1/chat/completions":
            self.respond(404, {"message": "没有找到模拟接口。"})
            return
        with self.lock:
            type(self).translation_requests += 1
            disconnected = type(self).disconnected
        if disconnected:
            self.log_request("-")
            self.close_connection = True
            return
        if self.headers.get("Authorization") != "Bearer fixture-api-key":
            self.respond(401, {"message": "模拟模型拒绝了请求。"})
            return
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = payload.get("messages", [])
        if payload.get("model") != "fixture-chat" or not messages or messages[-1].get("role") != "user":
            self.respond(400, {"message": "模拟模型收到的请求格式有误。"})
            return
        self.respond(200, {"choices": [{
            "finish_reason": "stop",
            "message": {"content": "简体中文译文标题\n\n这是经 Mock 验证的译文。"},
        }]})


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--model-tls", nargs=2, metavar=("CERT", "KEY"))
    options = parser.parse_args()
    with ThreadingHTTPServer(("127.0.0.1", 0), MockModelHandler if options.model_tls else MockReaderHandler) as server:
        if options.model_tls:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(*options.model_tls)
            server.socket = context.wrap_socket(server.socket, server_side=True)
            print(f"https://127.0.0.1:{server.server_port}/v1", flush=True)
        else:
            print(f"http://127.0.0.1:{server.server_port}", flush=True)
        server.serve_forever()
