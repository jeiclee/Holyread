# Phase 1 architecture

SwiftUI views use observable view models and a single reader repository. The repository maps URLSession responses into domain models and stores a bounded, atomic disk snapshot for offline reading. It caches recently listed articles and previously opened details. Saves and read-state changes are confirmed by the API before they appear in the cache. Offline reading is available for cached content. Changes to reading state require a connection.

FastAPI fetches public HTTP and HTTPS feed URLs with urllib3. Each redirect resolves and checks the destination again. Requests connect to the checked IP and keep the original hostname for TLS verification. XML validation rejects DTDs and external entities. Feed content is rendered as plain text with paragraph breaks. An article with a summary only is labeled in the reader and can provide a link to the original page.

SQLAlchemy persists one reader's library in PostgreSQL or development SQLite. Both use the same Alembic migration. Feed URLs are normalized and unique. Feed and article writes commit together. Articles are matched within a feed by normalized article URL, GUID or Atom ID, or a content fingerprint when the source provides neither. A refresh preserves saved and read state. The single-feed refresh endpoint uses conditional requests when the source supplies validators. The latest fetch time updates when the publisher returns HTTP 304.

The reader requests translation on demand. The API calls Qwen-MT with the feed's title and available body, then stores a completed Simplified Chinese translation against the article fingerprint. A short-lived database claim prevents duplicate requests for the same article while leaving the article available for RSS refresh, bookmarks, and read updates. Opening a translated article loads the cache with its detail. [Translation configuration and API behavior](AI_TRANSLATION.md)

The development API listens on loopback. Compose also publishes PostgreSQL only on loopback with development-only local access. No credentials are needed for simulator use.

## API

All reader routes use the /api/v1 prefix. Dates use UTC ISO 8601.

| Method and path | Behavior |
|---|---|
| GET /health | Check that the service can query the migrated database. |
| GET /feeds | List the saved subscriptions. |
| POST /feeds/preview | Preview a feed and its first five headlines. |
| POST /feeds | Add a feed and import up to 250 entries from the returned document. Repeating a normalized URL returns the existing subscription. |
| POST /feeds/{id}/refresh | Fetch new feed entries and update existing ones. |
| GET /articles | List articles with stream, feed_id, cursor, and limit. Streams are all, unread, saved, and feed. A feed stream requires feed_id. |
| GET /articles/{id} | Load article metadata, body, reading state, and a current cached translation when available. |
| PATCH /articles/{id}/state | Set is_read, is_saved, or both. Repeating a save keeps the original saved time. |
| POST /articles/{id}/translate | Return a current cached Simplified Chinese translation or request and save one. Also available at /api/articles/{id}/translate. |

Pass the returned next_cursor back unchanged to fetch the next page. The default page size is 30 and the maximum is 100. Article lists are sorted by date and saved lists by the time of saving.

Feed preview and add take a JSON object such as {"url":"https://feeds.bbci.co.uk/news/technology/rss.xml"}. State updates take an object such as {"is_saved":true}. Errors include code, message, request_id, and details. FastAPI exposes the exact schemas at /openapi.json.
