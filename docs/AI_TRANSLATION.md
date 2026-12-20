# Qwen-MT translation

Official API documentation checked on 2026-11-21. The server calls qwen-mt-flash using the OpenAI-compatible Chat Completions API. It sends one user message per request with translation_options at the top level of the HTTP JSON. Source detection uses auto and the target is Chinese, the API's name for Simplified Chinese. The server accepts a complete, non-empty response with a stop finish reason. [Machine translation guide](https://www.alibabacloud.com/help/en/model-studio/machine-translation) · [Qwen-MT API reference](https://www.alibabacloud.com/help/en/model-studio/qwen-mt-api)

## Backend configuration

Use a Model Studio API Key and the OpenAI-compatible Base URL from the same region and workspace. Copy the API Host for your workspace and include the /compatible-mode/v1 suffix. The application appends /chat/completions. [Obtain an API Key](https://www.alibabacloud.com/help/en/model-studio/get-api-key) · [Find your Workspace ID](https://www.alibabacloud.com/help/en/model-studio/obtain-the-app-id-and-workspace-id) · [Base URLs by region](https://www.alibabacloud.com/help/en/model-studio/base-url)

| Setting | Value |
|---|---|
| DASHSCOPE_API_KEY | The Model Studio key in the backend process environment. |
| DASHSCOPE_BASE_URL | The full HTTPS Base URL ending in /compatible-mode/v1. |

Workspace-specific URL examples

- Beijing uses https://WORKSPACE_ID.cn-beijing.maas.aliyuncs.com/compatible-mode/v1
- Singapore uses https://WORKSPACE_ID.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1

Replace WORKSPACE_ID with the actual value from Model Studio, or copy the full Base URL directly from the regional console. The Base URL determines the region. See the model page for regional availability and inference charges. [qwen-mt-flash model details](https://www.alibabacloud.com/help/en/model-studio/qwen-mt-flash)

Keep the API Key in the backend environment. For local development uv can load it from the ignored backend/.env file. Set DATABASE_URL to your existing database and run uv run --env-file .env alembic upgrade head before restarting the API. Migration 0002 adds article_translations. It uses the existing articles as parents and keeps translation status and text outside the article table.

## API and cache

POST /api/articles/{article_id}/translate and POST /api/v1/articles/{article_id}/translate accept an article ID and return translated_content, translated_at, status, and cached. GET /api/v1/articles/{article_id} includes a nullable translation object so reopening the article uses its current cached translation. The translation includes both the title and the available feed text. Updates to either make the previous translation ineligible for reuse.

This release allows 16,000 Unicode characters per article and groups requests into chunks of at most 2,200 characters, preferring paragraph boundaries. Articles above the app limit receive a clear error. Output is stored after every chunk has completed successfully. An in-flight request for the same article returns a retryable 409. API responses provide clear errors for missing configuration, authentication, limits, timeouts, and incomplete results. The original remains available in the reader.

Tests use an HTTP mock and a temporary database. After local configuration, tap the translation button once to run a live check with your account. That manual call can incur Alibaba Cloud inference charges.
