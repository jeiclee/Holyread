# Holyread 知流

A native SwiftUI reader for public RSS and Atom feeds. The simulator app uses a local FastAPI service. Feed content remains in the publisher's original language.

## Run on the iPhone simulator

Use Xcode with an installed iPhone simulator runtime, Docker Desktop, uv, and Python 3.12 or newer. From the project root, start PostgreSQL.

```sh
docker compose up -d --wait postgres
```

Start the API in a terminal and leave it running.

```sh
cd backend
uv sync --locked --python 3.12
export DATABASE_URL=postgresql+psycopg://holyread@127.0.0.1:55432/holyread
uv run alembic upgrade head
uv run uvicorn app.main:app --host 127.0.0.1 --port 8000
```

Open `ios/Holyread.xcodeproj` in Xcode, select the Holyread scheme and an iPhone simulator, then press **⌘R**. If you change `ios/project.yml`, regenerate the Xcode project with `xcodegen generate --spec ios/project.yml` from the root.

If Docker is unavailable, leave `DATABASE_URL` unset and run the same migration and API commands. SQLite stores data in `backend/data/reader.sqlite3`. PostgreSQL and SQLite maintain separate local libraries.

In **知流**, use **＋ → 预览订阅 → 确认添加**. These public feeds work as examples.

- RSS 2.0 [BBC Technology](https://feeds.bbci.co.uk/news/technology/rss.xml)
- Atom [Stack Overflow Swift questions](https://stackoverflow.com/feeds/tag?tagnames=swift)

Open an article and tap the bookmark to save it. Tap the checkmark to switch the read status. Saved articles appear under **收藏**. Pull down inside a subscription's article list to fetch newer entries.

## Enable Simplified Chinese translation

From `backend/`, use `cp -n .env.example .env` to create the backend environment file if needed. Set `DASHSCOPE_API_KEY` and `DASHSCOPE_BASE_URL` in `.env` using credentials and the OpenAI-compatible Base URL from the same Model Studio region. Keep `DATABASE_URL` pointed at the database you already use. If you are using the project's PostgreSQL container, uncomment that line in the template. [Model Studio API Key](https://www.alibabacloud.com/help/en/model-studio/get-api-key) · [Region Base URLs](https://www.alibabacloud.com/help/en/model-studio/base-url)

Stop the previous API process from its terminal with **Ctrl+C**, then run the commands below from `backend/`. If the previous API was started in the background by Codex and `data/server.pid` is present, use the first block to stop that instance.

```sh
if [ -f data/server.pid ]; then
  pid=$(cat data/server.pid)
  if ps -p "$pid" -o command= | rg -q 'uvicorn app\.main:app --host 127\.0\.0\.1 --port 8000'; then
    kill -TERM "$pid"
  fi
fi
```

```sh
uv sync --locked --python 3.12
uv run --env-file .env alembic upgrade head
uv run --env-file .env uvicorn app.main:app --host 127.0.0.1 --port 8000
```

Open an English article with text and tap **翻译全文**. Use **查看原文** and **查看译文** to switch. Reopening the article shows the cached translation. The reader can translate the text supplied by the feed, including a summary when that is all the feed provides. [Translation details and troubleshooting](docs/AI_TRANSLATION.md)

## Verify

From `backend/`, run the automated tests and style checks.

```sh
uv run pytest
uv run ruff check
uv run ruff format --check
```

The translation tests intercept Qwen-MT requests with an HTTP mock and use a temporary SQLite database.

From the root, run the live UI test with the local API running and a simulator booted. The test adds the public BBC feed and verifies that reading and saved state survive an app relaunch. Use an empty development library for an isolated run.

```sh
xcodebuild -project ios/Holyread.xcodeproj -scheme Holyread \
  -destination 'platform=iOS Simulator,id=YOUR_SIMULATOR_UDID' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
```

Use `xcrun simctl list devices booted` to find the simulator UDID. API documentation and health status are available on the Mac. [OpenAPI UI](http://localhost:8000/docs) · [Health check](http://localhost:8000/health)

## Troubleshooting

- If the app cannot connect, open the health check on the Mac and confirm the server is running on port 8000.
- If PostgreSQL is unavailable, open Docker Desktop and run `docker compose up -d --wait postgres` again.
- If preview fails, check that the address points to a public feed. Retry after checking the address or replacing it with one of the examples above.

[Architecture and API](docs/ARCHITECTURE.md)
