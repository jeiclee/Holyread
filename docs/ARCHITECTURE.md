# Phase 1 architecture

SwiftUI views use observable view models and a single reader repository. The repository maps URLSession responses into domain models and stores a bounded, atomic disk snapshot for offline reading. It caches recently listed articles and previously opened details. Saves and read-state changes are confirmed by the API before they appear in the cache. Offline reading is available for cached content. Changes to reading state require a connection.

The subscription list can cancel a subscription with a swipe action. The cache removes membership after the delete response succeeds. The all and unread lists refresh membership on their first page and filter cached articles using the last confirmed subscriptions. The reader labels previously loaded articles on refresh and failure. Saved articles and their details remain available after cancellation.

FastAPI fetches public HTTP and HTTPS feed URLs with urllib3. Each redirect resolves and checks the destination again. Requests connect to the checked IP and keep the original hostname for TLS verification. XML validation rejects DTDs and external entities. Feed content is rendered as plain text with paragraph breaks. An article with a summary only is labeled in the reader and can provide a link to the original page.

SQLAlchemy persists one reader's library in PostgreSQL or development SQLite. Both use the same Alembic migration. Feed URLs are normalized and unique. Feed and article writes commit together. Articles are matched within a feed by normalized article URL, GUID or Atom ID, or a content fingerprint when the source provides neither. A refresh preserves saved and read state. The single-feed refresh endpoint uses conditional requests when the source supplies validators. The latest fetch time updates when the publisher returns HTTP 304.

Migration `0003` creates one subscription for each previously saved feed. `subscriptions.feed_id` is both the primary key and a foreign key to `feeds.id`. Adding a new feed commits its articles and subscription together. Cancellation removes the relationship and preserves the feed, articles, reading state, and cached translations. Feed-specific and saved article lists remain available after cancellation. Back up the library and apply `alembic upgrade head` before restarting the API with the new code.

The reader requests translation on demand. The API calls Qwen-MT with the feed's title and available body, then stores a completed Simplified Chinese translation against the article fingerprint. A short-lived database claim prevents duplicate requests for the same article while leaving the article available for RSS refresh, bookmarks, and read updates. Opening a translated article loads the cache with its detail. [Translation configuration and API behavior](AI_TRANSLATION.md)

The development API listens on loopback. Compose also publishes PostgreSQL only on loopback with development-only local access. No credentials are needed for simulator use.

## API

All reader routes use the /api/v1 prefix. Dates use UTC ISO 8601.

| Method and path | Behavior |
|---|---|
| GET /health | Check that the service can query the migrated database. |
| GET /feeds | List the saved subscriptions. |
| POST /feeds/preview | Preview a feed and its first five headlines. |
| POST /feeds | Subscribe by URL and import up to 250 entries for a new feed. An existing normalized URL reuses its feed record and ensures it is subscribed. |
| PUT /subscriptions/{feed_id} | Subscribe to an existing feed by ID. Returns the existing feed summary on repeated calls and 404 if the feed does not exist. |
| DELETE /subscriptions/{feed_id} | Remove the subscription only. Returns 204 even if the relationship was already absent. |
| POST /feeds/{id}/refresh | Fetch new feed entries and update existing ones. |
| GET /articles | List articles with stream, feed_id, cursor, and limit. The all and unread streams include subscribed feeds only. The saved stream includes saved articles from any feed. A feed stream requires feed_id. |
| GET /articles/{id} | Load article metadata, body, reading state, and a current cached translation when available. |
| PATCH /articles/{id}/state | Set is_read, is_saved, or both. Repeating a save keeps the original saved time. |
| POST /articles/{id}/translate | Return a current cached Simplified Chinese translation or request and save one. Also available at /api/articles/{id}/translate. |

Pass the returned next_cursor back unchanged to fetch the next page. The default page size is 30 and the maximum is 100. Article lists are sorted by date and saved lists by the time of saving.

Feed preview and add take a JSON object such as {"url":"https://feeds.bbci.co.uk/news/technology/rss.xml"}. State updates take an object such as {"is_saved":true}. Errors include code, message, request_id, and details. FastAPI exposes the exact schemas at /openapi.json.
