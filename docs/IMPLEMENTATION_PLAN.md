# Phase 1 implementation plan

Deliver a Simplified Chinese SwiftUI RSS reader on the booted iPhone simulator. A reader can preview and add a public feed, open real articles, and persist saved and read status.

1. **Environment and scaffold.** macOS 27.0.1, Xcode 27.1, Swift 6.4, Python 3.12 via uv, XcodeGen, and Git are installed. The project started with two specification files and no Git metadata. The iPhone 18 Pro simulator is booted. Docker Desktop is installed and was initially stopped.
2. **Backend.** Create `backend/app/` for FastAPI, bounded public feed fetching, parsing, and persistence. Add migrations and tests in `backend/migrations/` and `backend/tests/`. Use PostgreSQL through Docker Compose and file-backed SQLite as the local development fallback. Verify with `uv run --group dev pytest` and `uv run alembic upgrade head` from `backend/`.
3. **iOS.** Put the Xcode project and SwiftUI source in `ios/`. Build feed preview and subscription, article lists and details, offline reading cache, and saved/read actions. The simulator connects to the local API on port 8000.
4. **Acceptance.** Run a simulator build and UI test against the local API using a public feed. Verify the RSS and Atom paths against real publishers, state persistence, and the absence of committed secrets. Document startup and troubleshooting in `README.md` and API behavior in `docs/ARCHITECTURE.md`.

Docker startup and public feed availability are environmental dependencies. The client can use the same API and migrations with SQLite if Docker is unavailable. Phase 1 includes single-reader storage and user-triggered refresh.

## Phase 2 translation

1. Verify the Qwen-MT API and region settings against Alibaba Cloud documentation. Keep the provider settings in the backend process environment.
2. Add a migration for the per-article translation cache. Expose a translation POST and return an available translation with article details. Keep the feed and article-state routes compatible.
3. Add manual translation and original/translation switching to the existing SwiftUI reader. Restore cached translations when a reader opens a previously translated article.
4. Test the provider with an in-process HTTP mock. Verify cache reuse, concurrent requests, source changes, missing configuration and upstream failures. Run the full backend tests, verify migration on both local databases, and build the iPhone simulator target.

## Phase 4 step 1 — Separate feeds from subscriptions

1. Add Alembic revision `0003` and tests for an upgrade from `0002` with two feeds, 34 articles, reading state, and a cached translation. Verify with `pytest` on SQLite and with `HOLYREAD_TEST_POSTGRES_URL` pointing to a disposable PostgreSQL database.
2. Update `backend/app/database.py`, `store.py`, and `main.py`. Backfill one subscription per existing feed. Commit a new feed, its articles, and its subscription together. Remove only the subscription on cancellation. Keep the existing feed response and filter the all and unread article streams by subscription. Document the API in `docs/ARCHITECTURE.md`.
3. Run the full backend suite on both databases and compare all existing feed, article, and translation rows before and after upgrading an isolated PostgreSQL copy. The new API code requires revision `0003`. Back up the local library before any in-place upgrade and apply it with the API stopped.

## Phase 4 step 2 — Reconcile subscription changes with the iOS cache

1. Connect the existing subscription list to the delete endpoint in `SubscriptionsView.swift`, `ViewModels.swift`, and `ReaderAPI.swift`. Apply a removal after the service confirms it. Keep the current list if the result is unknown, and allow retry.
2. Filter cached all and unread lists by confirmed subscriptions in `ReaderRepository.swift` and `Models.swift`. Keep saved articles and their details accessible. Show when `ArticleListView.swift` is displaying previously loaded content. A response started before a confirmed subscription change must not restore it.
3. Add a mocked iOS test target for the subscription cache, including persistence, failed requests, saved articles, and an older response in flight. Generate the project with `xcodegen generate --spec ios/project.yml`, run `xcodebuild test -only-testing:HolyreadTests`, and run an iOS simulator Debug build.
4. Order concurrent subscription reads in `ReaderRepository.swift` by request start. An older response cannot overwrite a newer accepted result or a confirmed local change. Extend `SubscriptionCacheTests.swift` to cover out-of-order responses and a later request failing, then rerun the cache suite and Debug build.
