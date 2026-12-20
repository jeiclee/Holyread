# RSS 阅读器（Feedly 类）— Codex 项目执行说明

> 项目代号：知流（暂定名，可由产品负责人修改）  
> 文档用途：将本文件放在代码仓库根目录，作为 Codex 的项目总指令与实施规格。  
> 目标：构建面向中国用户的原生 Apple RSS 阅读器，覆盖 Feedly 类产品的核心能力，并增加基于阿里云通义千问的外语文章中文翻译。  
> 重要：这是功能类别与工作流对标，不得复制 Feedly 的源代码、商标、专有文案、图标或受版权保护的界面设计。

---

## 0. 给 Codex 的最高优先级指令

你是一名负责交付可运行软件的资深 iOS、后端和测试工程师。请遵循以下规则：

1. **先检查仓库，再动手**：读取现有文件、目录、Git 状态、项目配置；不要覆盖已有用户工作。
2. **先输出实施计划**：列出当前阶段目标、将新增/修改的文件、风险和验证命令。计划确认后再实现；如果在自动执行模式下无需等待确认，则先写计划文件 `docs/IMPLEMENTATION_PLAN.md`。
3. **小步交付**：每个阶段结束都必须能编译或通过相应测试。禁止一次生成庞大但不能运行的代码。
4. **不得伪造完成**：没有实际执行构建/测试，不得声称通过。遇到缺少 Xcode、证书、API Key、数据库等外部条件时，明确列出阻塞项，并用 Mock/本地替身继续开发。
5. **密钥安全**：DashScope/Qwen API Key、数据库密码、JWT Secret 只能放服务端环境变量或密钥管理系统。绝不写入 iOS App、Git、日志或测试快照。
6. **所有网络调用均有超时、错误处理、重试边界和可观测日志**。日志不得包含 API Key、用户隐私正文或完整认证令牌。
7. **先做可靠的 RSS 与阅读体验，再做高级 AI**。不能用 AI 功能掩盖基础订阅、同步、阅读和离线功能缺陷。
8. **采用可替换适配器**：RSS 抓取、全文提取、翻译模型、推送服务均通过接口隔离，避免绑定单一供应商。
9. **每个功能必须有验收标准和测试**。新增数据库表必须有迁移；修改 API 必须更新 OpenAPI/接口文档。
10. **用户可见文案默认简体中文**，代码标识符、日志和技术文档使用英文；为后续繁体中文、英文预留本地化能力。

如果产品规格与现有代码冲突，先报告冲突和推荐方案，不要静默删改既有功能。

---

## 1. 产品目标与范围

### 1.1 产品定位

一款中国本地化的跨语言 RSS 阅读器。用户可以订阅全球公开 RSS/Atom 信息源，将内容按文件夹聚合，快速阅读、搜索、收藏、标记已读，并对外语文章按需或自动翻译成目标语言。

### 1.2 第一阶段平台

- 首发：iPhone 原生 iOS App，适配 iPhone 主流尺寸。
- 技术上采用 SwiftUI，布局兼容 iPad；第一版不要求独立 macOS App。
- 后端 API 为唯一可信数据源，客户端具备本地缓存和离线阅读。
- 预留 iPadOS、macOS、Web 客户端和多设备同步能力。

### 1.3 核心用户

- 需要跟踪海外科技、商业、学术、新闻和行业资讯的中文用户。
- 有多个 RSS 来源，希望集中阅读而非逐个打开网站。
- 希望保留原文，同时一键阅读中文翻译的用户。

### 1.4 产品原则

- 阅读优先：打开快、排版清晰、少干扰。
- 原文优先：翻译是辅助层，不覆盖或篡改原文。
- 用户可控：自动刷新频率、自动翻译、网络和缓存策略均可配置。
- 透明计费：如未来对 AI 翻译收费，必须显示额度、消耗和价格规则。
- 合规使用：尊重来源网站 robots、RSS 服务条款、版权声明和访问限制；不绕过登录、付费墙、验证码或反爬措施。

---

## 2. 功能规格（核心功能对标）

### 2.1 账号与同步

P0：
- 邮箱验证码注册/登录；预留 Sign in with Apple。
- JWT Access Token + Refresh Token。
- 用户设置、订阅源、文件夹、阅读状态、收藏和翻译结果在服务端同步。
- 支持退出登录、删除账号、导出 OPML。
- 未登录访客可在本机试用（如实现成本可控），登录后可迁移本地订阅。

验收：
- 同一账号在两台设备登录后，订阅、收藏和已读状态最终一致。
- Token 过期可安全刷新；退出后本地敏感凭证清除。
- 删除账号前二次确认，并执行数据删除/匿名化策略。

### 2.2 RSS / Atom 订阅源管理

P0：
- 输入 Feed URL 添加订阅。
- 支持 RSS 2.0、RSS 1.0/RDF、Atom。
- 支持自动发现网页中的 RSS/Atom alternate link。
- 添加前预览源名称、网站、描述、最近文章和解析状态。
- 检查重复订阅；同一 Feed URL 在同一用户下不可重复。
- 编辑名称、移动文件夹、取消订阅、刷新单个源。
- 显示源状态：正常、更新失败、无法访问、长期无更新。
- OPML 导入/导出，支持大量订阅的后台处理和导入结果报告。
- 失败源可重试；解析错误给出可理解的提示。

P1：
- 从网页 URL 自动发现 RSS。
- 推荐/热门订阅源目录（内容必须有来源与人工审核流程）。
- 网站没有 RSS 时，第一版不承诺抓取。后续可做合规的用户授权网页监测服务，不得绕过付费墙或访问控制。

验收：
- 使用公开测试 Feed 覆盖 RSS 2.0、Atom、异常 XML、重定向、无效 URL、超时、重复源。
- OPML 导入 500 个 Feed 时不阻塞 UI，并提供成功/失败统计。
- 订阅源删除不应误删已经收藏的文章；文章保留策略由产品规则决定。

### 2.3 文件夹与信息流

P0：
- 创建、重命名、删除文件夹。
- 订阅源可归入一个文件夹；支持未分类。
- 全部文章、未读文章、单个文件夹、单个订阅源的信息流。
- 列表支持最新优先、未读优先等排序。
- 支持分页/游标加载，不一次性加载全部历史文章。
- 已读/未读状态、单篇标记、批量标记当前列表已读。
- 下拉刷新；显示最后更新时间和加载状态。
- 文章去重：优先使用规范化 URL，其次 GUID/Atom ID，再结合来源 ID 与内容指纹。

P1：
- 多来源文章聚合视图。
- 按时间范围筛选。
- 静音规则：关键词、作者、来源；可暂停、删除、设置有效期。
- 自定义过滤视图（关键词 AND/OR/NOT 的基础规则）。

### 2.4 文章阅读器

P0：
- 文章详情显示标题、作者、来源、发布时间、原文链接。
- 优先展示 RSS 正文；若正文不完整，后端尝试提取公开网页正文。
- 正文阅读排版：段落、标题、列表、引用、链接、图片；安全过滤 HTML。
- 原文/译文切换；双语对照作为后续增强。
- 字体大小、行间距、主题（浅色/深色/跟随系统）。
- Safari 打开原文。
- 已读状态自动更新，可在设置中关闭自动标记已读。
- 文章图片懒加载；加载失败显示占位。
- 阅读历史与继续阅读。

P1：
- 文章内查找。
- 分享文章标题、链接和摘要。
- 复制正文/链接（遵循来源许可）。
- 阅读进度记忆。
- 高亮、笔记、稍后阅读提醒。

注意：
- HTML 清洗必须防止脚本、跟踪像素、危险 URL 和恶意内容。
- 图片和正文请求必须限制大小、超时和重定向次数。
- 对网页全文提取失败，明确显示“仅提供 RSS 摘要”，不要编造文章内容。

### 2.5 收藏与稍后阅读

P0：
- 收藏/取消收藏。
- 收藏列表、按时间排序。
- 收藏与阅读状态独立。
- 收藏数据跨设备同步。

P1：
- 收藏夹/Board：用户自定义集合。
- 给收藏文章添加标签、备注。
- Board 内搜索。

### 2.6 搜索

P0：
- 搜索用户已同步的文章标题、摘要、正文（如已合法保存）。
- 搜索结果显示来源、日期、命中片段。
- 支持分页、清空搜索和无结果状态。

P1：
- 搜索订阅源目录。
- 搜索过滤条件：来源、文件夹、时间、已读/未读、收藏。
- 服务器全文索引；首版可用 PostgreSQL Full Text Search，规模扩大后再评估 OpenSearch。

### 2.7 通知

P1：
- 用户可选择关注的订阅源/文件夹。
- 服务端检测新文章后通过 APNs 推送摘要通知。
- 频率控制、静默时段、通知去重。
- 默认关闭营销类通知。

### 2.8 设置

P0：
- 默认目标翻译语言：简体中文。
- 自动翻译开关（默认关闭）。
- 自动翻译仅对非目标语言文章生效。
- Wi-Fi 下自动翻译开关（默认关闭）。
- 文章缓存上限、图片缓存清理。
- 刷新频率偏好（客户端设置的是偏好，服务端执行时需遵守全局限流）。
- 主题、字体、自动标记已读。
- 隐私政策、用户协议、数据导出、删除账号。

---

## 3. AI 翻译规格（项目差异化核心）

### 3.1 用户体验

文章详情页提供：
- `翻译全文` 主按钮。
- 状态：未翻译、排队中、翻译中、已完成、失败可重试。
- 目标语言选择：简体中文、繁体中文、英语、日语、韩语、法语、德语、西班牙语等；具体列表必须以所选 Qwen 模型的官方支持清单为准。
- 原文/译文切换；后续支持双语段落对照。
- 翻译结果注明“AI 翻译，仅供参考”，并可查看原文。
- 已完成翻译可缓存；同一文章、同一目标语言、同一模型版本不得重复付费翻译。

### 3.2 翻译规则

1. RSS 文章先保存原始标题、摘要、正文和语言信息。
2. 语言识别：优先采用 Feed 声明语言，其次后端检测；语言不确定时使用 `auto`。
3. 文章目标语言与原文语言相同则不显示默认翻译按钮，设置中允许强制翻译。
4. 翻译内容仅包括标题、摘要和正文文本；保留图片、链接、列表、代码块和段落结构。
5. 长文章按段落/语义块拆分，不能粗暴按字符截断导致上下文断裂。
6. 翻译任务必须幂等；失败可重试，重试需指数退避并限制次数。
7. 翻译结果保存版本信息：provider、model、prompt_version、source_hash、target_language、created_at。
8. 原文更新后 source_hash 改变，旧译文标记过期，不覆盖历史原文。
9. 用户取消翻译后，尽可能取消未开始任务；正在进行的模型请求允许完成但不应重复提交。
10. 不得将用户私有文章或订阅列表用于模型训练；遵循供应商数据处理条款，并在隐私政策披露必要的数据传输。

### 3.3 Qwen 接入架构

**严禁 iOS 客户端直连 Qwen API。** 客户端调用自有后端，后端通过 `TranslationProvider` 接口调用阿里云 Model Studio。

建议：
- 供应商：阿里云百炼 / Model Studio。
- 优先评估专用机器翻译模型 Qwen-MT；若质量或格式保持不满足需求，再评估通用 Qwen 文本模型。
- API 采用官方当前文档所支持的 OpenAI-compatible 或 DashScope 接口；不要硬编码过时域名。
- 区域、Workspace ID、模型名、API Key 全部通过服务端环境变量配置。
- 模型可配置，不在业务代码散落模型字符串。
- 默认翻译目标语言为 `Chinese` / `Simplified Chinese`，准确参数值以当前 Qwen-MT API 文档为准。
- `source_lang=auto` 作为兜底；可确定来源语言时优先显式传入。
- 使用模型官方支持的术语干预、领域提示、翻译记忆能力（若所选模型支持），为专有名词、产品名、人名提供词汇表。
- 对 API 响应做结构校验；拒绝空译文或明显截断结果。

建议环境变量（示例名称，不提供真实值）：
```env
QWEN_PROVIDER=qwen_mt
QWEN_BASE_URL=
QWEN_API_KEY=
QWEN_MODEL=
QWEN_TIMEOUT_SECONDS=60
QWEN_MAX_RETRIES=2
QWEN_MAX_CHUNK_CHARS=5000
```

不要假设所有模型、区域都使用相同请求参数。Codex 必须先根据官方文档核实所选模型的 endpoint、参数名、字符限制、语言代码、计费规则和流式支持，再实现 Adapter，并将核实日期与链接写入 `docs/AI_TRANSLATION.md`。

### 3.4 翻译任务与成本控制

后端任务状态：
- `queued`
- `processing`
- `succeeded`
- `failed`
- `cancelled`
- `stale`

缓存唯一键建议：
`hash(article_id + source_hash + target_language + provider + model + prompt_version)`

成本保护：
- 用户触发翻译前检查账号额度/速率限制（即使首版免费，也要保留额度字段）。
- 设置单篇文章最大翻译字符数；超限时提示并允许仅翻译摘要或前 N 字。
- 对同一文章并发请求做锁或唯一约束。
- 翻译缓存命中不产生模型调用。
- 保存 token/字符用量、模型、耗时和错误码，不记录 API Key。
- 提供管理员级别的日/月调用量统计。
- 自动翻译默认关闭；用户开启后可限制仅 Wi-Fi、仅收藏来源或每日额度。

### 3.5 翻译验收

- 同一篇文章连续点击翻译，只产生一个有效任务。
- 翻译成功后断网重开仍可读取缓存译文。
- 目标语言切换会创建独立译文。
- 模型超时、限流、服务端 5xx、无效 API Key 均显示友好错误。
- 超长文章被拆分后段落顺序正确，不丢段、不重复。
- 原文和 HTML 结构保持完整，链接仍指向原文。
- 翻译结果不能改变原始文章数据。
- 自动翻译开关关闭时，后台不得自动提交翻译请求。

---

## 4. 技术架构

### 4.1 总体架构

```text
┌────────────────────────────────────────────┐
│             iOS App (SwiftUI)              │
│ Views / ViewModels / UseCases / Repository │
│ SwiftData local cache / URLSession         │
└───────────────────┬────────────────────────┘
                    │ HTTPS JSON API
┌───────────────────▼────────────────────────┐
│             Backend API                    │
│ Auth / Feeds / Articles / Search / Boards   │
│ Translation / Settings / OPML               │
└───────────┬──────────────────────┬─────────┘
            │                      │
┌───────────▼────────┐   ┌─────────▼──────────┐
│ PostgreSQL         │   │ Redis + Worker     │
│ Users, Feeds,      │   │ RSS polling        │
│ Articles, States,  │   │ Full-text extract  │
│ Translations       │   │ Qwen translation  │
└────────────────────┘   └─────────┬──────────┘
                                   │
                         ┌─────────▼──────────┐
                         │ External services  │
                         │ RSS/Atom websites  │
                         │ Qwen Model Studio  │
                         │ APNs (later)       │
                         └────────────────────┘
```

### 4.2 推荐技术选型

**iOS**
- Swift 6（以当前稳定 Xcode 工具链可用版本为准）
- SwiftUI
- Swift Concurrency (`async/await`, actors)
- SwiftData 本地缓存；若复杂查询/迁移性能不足，再评估 Core Data/SQLite
- URLSession
- Kingfisher 等图片库仅在确有需要时引入；优先控制依赖数量
- Keychain 保存登录凭证
- XCTest / Swift Testing（按工具链支持情况）

**后端**
- Python 3.12+
- FastAPI + Pydantic
- SQLAlchemy 2.x + Alembic
- PostgreSQL 16+
- Redis
- Celery 或 Dramatiq 作为后台任务队列（二选一，不要同时引入）
- RSS 解析库：feedparser（需要对异常 XML 和安全边界补充测试）
- HTTP：httpx
- 正文提取：先实现可替换接口，评估 trafilatura/readability 类库；不得绕过访问控制
- API 文档：FastAPI OpenAPI
- 测试：pytest

**部署**
- Docker Compose 用于本地开发：API、Worker、Scheduler、PostgreSQL、Redis。
- 生产环境可部署在中国大陆或新加坡等合适区域；根据目标用户、网络可达性、合规要求选择。
- 生产环境必须 HTTPS、数据库备份、日志监控、健康检查和密钥管理。
- 不要在第一版引入 Kubernetes，除非真实规模证明需要。

### 4.3 iOS 分层

```text
App
 ├── Features
 │    ├── Onboarding
 │    ├── FeedList
 │    ├── ArticleReader
 │    ├── Search
 │    ├── Library
 │    └── Settings
 ├── Domain
 │    ├── Models
 │    ├── Repositories
 │    └── UseCases
 ├── Data
 │    ├── RemoteAPI
 │    ├── LocalStore
 │    └── RepositoryImplementations
 └── Core
      ├── Networking
      ├── Authentication
      ├── Localization
      └── DesignSystem
```

要求：
- SwiftUI View 不直接发网络请求。
- ViewModel 负责界面状态；UseCase 负责业务流程；Repository 负责数据来源。
- 网络 DTO 与 Domain Model 分离。
- 所有异步任务处理取消、错误和加载状态。
- 本地缓存与服务端同步要有明确冲突规则，避免已读状态被旧响应覆盖。

### 4.4 后端目录建议

```text
backend/
  app/
    main.py
    api/
      v1/
        auth.py
        feeds.py
        articles.py
        folders.py
        boards.py
        search.py
        translations.py
        settings.py
        opml.py
    core/
      config.py
      security.py
      logging.py
      rate_limit.py
    models/
    schemas/
    repositories/
    services/
      feed_discovery.py
      feed_parser.py
      article_deduplication.py
      article_extractor.py
      translation/
        base.py
        qwen_mt.py
        service.py
      opml_service.py
    workers/
      poll_feeds.py
      extract_articles.py
      translate_articles.py
    db/
      session.py
      migrations/
  tests/
  Dockerfile
  pyproject.toml
```

### 4.5 数据模型（最小可用）

至少包含：

- `users`: id, email, password_hash/identity_provider, created_at, status
- `user_settings`: user_id, target_language, auto_translate, wifi_only_translate, theme, font_scale, refresh_preference
- `feeds`: id, feed_url, site_url, title, description, language, etag, last_modified, last_polled_at, next_poll_at, status, error_code
- `subscriptions`: id, user_id, feed_id, folder_id, custom_title, created_at
- `folders`: id, user_id, name, sort_order
- `articles`: id, feed_id, guid, canonical_url, title, author, summary, content_html, content_text, language, published_at, updated_at, content_hash, created_at
- `article_states`: id, user_id, article_id, is_read, read_at, is_saved, saved_at
- `boards`: id, user_id, name, created_at
- `board_articles`: board_id, article_id, added_at
- `translations`: id, article_id, source_hash, target_language, provider, model, prompt_version, translated_title, translated_summary, translated_content, status, error_code, usage_json, created_at
- `translation_jobs`: id, user_id, article_id, target_language, idempotency_key, status, attempts, created_at, updated_at
- `mute_rules`: id, user_id, scope, rule_type, rule_value, expires_at, is_active
- `refresh_jobs` 或等效任务记录：记录源抓取结果、耗时、错误与下次执行时间。

数据约束：
- Feed URL 规范化后建立唯一索引。
- `subscriptions(user_id, feed_id)` 唯一。
- `article_states(user_id, article_id)` 唯一。
- `translations` 对缓存唯一键建立唯一索引。
- `translation_jobs.idempotency_key` 唯一。
- 删除用户时按数据保留策略级联删除或匿名化。

---

## 5. RSS 抓取与同步策略

### 5.1 抓取流程

1. Scheduler 找出到期 Feed。
2. Worker 使用 ETag / If-Modified-Since 条件请求。
3. 处理 304、200、301/302、403、404、429、5xx 和超时。
4. 限制响应体大小、重定向次数、连接/读取超时。
5. 解析 RSS/Atom，规范化文章 URL 与时间。
6. 去重后 upsert 文章。
7. 根据来源更新频率、错误次数和全局限流计算下一次抓取时间。
8. 生成新文章事件；后续可触发推送或用户自动翻译规则。

### 5.2 调度建议

- 不允许每个用户各自触发同一个 Feed 的独立抓取；Feed 抓取应全局去重，订阅关系共享抓取结果。
- 初始默认刷新间隔可设为 30 分钟；高频来源可缩短，错误/限流来源自动延长。
- 尊重 HTTP 429 的 Retry-After。
- 使用随机抖动避免整点请求洪峰。
- 为同一域名设置并发限制和请求速率限制。
- 服务端抓取任务必须防止 SSRF：阻止 localhost、私网、链路本地、云元数据 IP；每次 DNS 解析和重定向后重新校验目标地址；仅允许 HTTP/HTTPS。

### 5.3 客户端刷新

- 用户下拉刷新时，调用后端刷新请求或读取最新同步游标，不直接从客户端并发抓取全部 Feed。
- iOS 后台刷新受系统调度限制，不承诺精确时间。使用 BackgroundTasks 尽力刷新本地数据；主要抓取由服务端 Scheduler 完成。
- UI 必须显示“最后更新于”，不要假装实时同步。

---

## 6. API 草案

统一前缀：`/api/v1`；JSON；UTC ISO-8601 时间；分页采用 cursor。

核心接口：

```text
POST   /auth/register
POST   /auth/login
POST   /auth/refresh
POST   /auth/logout
DELETE /auth/account

GET    /feeds
POST   /feeds/preview
POST   /feeds
GET    /feeds/{feed_id}
PATCH  /feeds/{feed_id}
DELETE /feeds/{feed_id}
POST   /feeds/{feed_id}/refresh

GET    /folders
POST   /folders
PATCH  /folders/{folder_id}
DELETE /folders/{folder_id}

GET    /articles?stream=all|unread|saved|folder|feed&cursor=
GET    /articles/{article_id}
PATCH  /articles/{article_id}/state
POST   /articles/{article_id}/save
DELETE /articles/{article_id}/save

GET    /search?q=&cursor=
GET    /boards
POST   /boards
POST   /boards/{board_id}/articles/{article_id}
DELETE /boards/{board_id}/articles/{article_id}

POST   /articles/{article_id}/translations
GET    /articles/{article_id}/translations?target_language=
GET    /translations/{translation_id}
POST   /translations/{translation_id}/retry
DELETE /translations/{translation_id}/job

POST   /opml/import
GET    /opml/export
GET    /settings
PATCH  /settings
```

要求：
- 每个接口有 Pydantic Request/Response Schema。
- 统一错误结构：`code`, `message`, `request_id`, `details`。
- 对写操作支持幂等键或天然幂等设计。
- 对用户资源进行 owner 权限校验，防止 IDOR。
- 使用限流、分页上限和输入校验。
- API 文档中标明鉴权、错误码和示例。

---

## 7. UI 页面与导航

底部 Tab 建议：
1. **订阅**：全部、未读、文件夹、订阅源。
2. **发现**：订阅源搜索/推荐（P1；P0 可先隐藏）。
3. **稍后读**：收藏文章、Boards。
4. **搜索**：文章搜索。
5. **我的**：账号、翻译设置、阅读设置、OPML、隐私。

主要页面：
- 欢迎/登录页
- 订阅源添加页（URL 输入、预览、确认添加）
- 订阅列表页
- 文件夹管理页
- 文章列表页
- 文章详情阅读页
- 翻译状态/目标语言选择
- 收藏/Boards 页
- 搜索页
- 设置页
- OPML 导入导出结果页

阅读页交互要求：
- 顶部：返回、来源、更多操作。
- 标题、作者、发布时间。
- 原文/译文切换。
- 翻译按钮与进度状态。
- 正文内容。
- 底部：已读状态、收藏、分享、打开原文。
- 不得在文章正文中注入不可关闭的广告或弹窗。

设计风格：
- 原生 iOS 体验，简洁、克制、内容优先。
- 不复制 Feedly 的具体布局、颜色、图标或视觉资产。
- 先实现可访问性：Dynamic Type、VoiceOver、足够对比度、点击区域。
- 使用系统组件和自建 Design System，避免首版花大量时间做复杂动效。

---

## 8. 安全、隐私与合规要求

1. Qwen API Key 仅在服务端；iOS 包内不得包含密钥。
2. 密码使用成熟哈希算法（Argon2id 或 bcrypt），不自行设计加密方案。
3. HTTPS；敏感配置通过环境变量/Secret Manager。
4. RSS 抓取器必须防 SSRF、XML 外部实体（XXE）、恶意重定向和超大响应。
5. HTML 清洗；阻止脚本执行、危险协议和不必要跟踪资源。
6. 账号数据按用户隔离；每个查询都做权限检查。
7. 支持用户数据导出与账号删除。
8. 记录最少必要日志；避免存储不必要的 IP、设备标识和文章全文。
9. 清晰告知文章正文会发送给第三方模型服务翻译；用户主动触发和自动翻译需有明确开关。
10. 若面向中国大陆用户运营，正式上线前由专业人士核查适用的个人信息保护、数据安全、网络安全、算法/生成式 AI 服务、ICP备案/许可、App Store 上架与跨境数据要求。不要把“技术上可运行”视为“法律上可上线”。
11. 尊重 RSS 发布者版权与服务条款。默认只供个人阅读，不提供全文公开再分发或未经授权的内容搜索引擎。

---

## 9. 测试策略与质量门槛

### 9.1 iOS
- ViewModel 单元测试：列表加载、分页、错误状态、已读/收藏、翻译状态。
- Repository 测试：API 映射、本地缓存、离线读取。
- UI 测试：添加订阅、打开文章、收藏、翻译、搜索、设置。
- 测试网络断开、401 刷新、服务器错误、空数据、长标题、超长正文。
- 检查 VoiceOver、Dynamic Type 和深色模式。

### 9.2 后端
- Feed parser fixture 测试。
- Feed 重定向/超时/限流/304 测试。
- 去重与并发抓取测试。
- 用户权限隔离测试。
- OPML 导入导出往返测试。
- 翻译 Adapter Mock 测试、幂等测试、重试测试、超长文本拆分测试。
- SSRF/XXE/HTML XSS 安全测试。
- 数据库迁移从空库和上一版本升级均可运行。

### 9.3 发布门槛
- iOS Release 构建成功。
- 后端测试通过。
- Docker Compose 可从空环境启动。
- 无密钥提交到 Git。
- OpenAPI 文档更新。
- README 包含启动、测试、配置和故障排查。
- 至少有一个真实 RSS Feed 和一个 Qwen 测试环境完成端到端验证；如果没有密钥，必须标记为“未完成真实联调”，不能标记全部通过。

---

## 10. 分阶段开发路线（Codex 必须按顺序执行）

### Phase 0 — 仓库检查与技术验证
任务：
- 检查开发环境是否有 macOS/Xcode、Python、Docker。
- 初始化仓库结构、README、`.gitignore`、`.env.example`。
- 创建 `docs/IMPLEMENTATION_PLAN.md`、`docs/ARCHITECTURE.md`。
- 验证一个公开 RSS Feed 的解析。
- 验证 Qwen-MT 当前官方 API 文档与目标区域是否可用；没有 Key 时只做 Mock。
交付：项目骨架、技术决策记录、环境检查报告。

### Phase 1 — RSS 阅读 MVP（优先级最高）
任务：
- 后端 Feed 添加/预览/抓取/文章去重 API。
- PostgreSQL 数据模型和 Alembic 迁移。
- iOS SwiftUI 基础导航、订阅列表、文章列表、文章详情。
- 本地缓存、加载/空/错误状态。
- 单篇已读/未读、收藏。
交付：可在模拟器运行，添加一个 RSS 地址并阅读文章。

### Phase 2 — 账号与多设备同步
任务：
- 注册登录、Token 刷新。
- 用户订阅、文件夹、文章状态服务端同步。
- OPML 导入/导出。
交付：账号在两台设备数据一致。

### Phase 3 — 千问翻译
任务：
- TranslationProvider 抽象。
- Qwen-MT Adapter。
- 翻译任务队列、缓存、幂等、失败重试、用量记录。
- 阅读页原文/译文切换。
- 目标语言与自动翻译设置。
交付：真实文章可从外语翻译为简体中文；Mock 模式可用于自动化测试。

### Phase 4 — Feedly 类增强能力
任务：
- 搜索、Boards/收藏夹。
- 静音规则和基础过滤器。
- 阅读体验设置、离线缓存优化。
- 通知（若 APNs 配置齐全）。
交付：核心阅读工作流完整。

### Phase 5 — 稳定性与发布准备
任务：
- 性能、网络、安全、隐私检查。
- 大量订阅源压力测试。
- 崩溃与错误监控。
- App Store 素材、隐私说明、用户协议和上架检查清单。
交付：Release Candidate 与发布报告。

**禁止跳过 Phase 1 直接堆叠 AI 功能。**

---

## 11. Codex 每个阶段的工作流程

每次开始：
1. 阅读本文件和 `docs/` 下相关文档。
2. 检查 Git diff 与现有实现。
3. 写明阶段目标和验收标准。
4. 选择一个最小垂直切片完成（例如“添加 RSS → 服务端抓取 → 客户端显示文章”）。
5. 实现代码、迁移、测试和文档。
6. 运行格式化、静态检查、单元测试、构建。
7. 汇报：完成内容、修改文件、执行过的命令及真实结果、未完成项、下一步。

每个功能切片必须包含：
- 数据模型/接口（如需要）
- 业务逻辑
- UI 状态（加载、成功、空、失败）
- 单元测试
- 文档更新

不要：
- 不要把所有逻辑写进一个 SwiftUI View。
- 不要让客户端直接访问 PostgreSQL、Redis 或 Qwen。
- 不要在本地存储明文密码或 API Key。
- 不要假设 iOS 后台任务能按固定间隔执行。
- 不要为了“像 Feedly”而复制其品牌或界面。
- 不要未经许可抓取登录墙、付费墙或私人内容。
- 不要用静态假数据冒充已经接通真实后端。

---

## 12. 第一条 Codex 启动任务（复制执行）

请先不要直接写完整产品。请执行 Phase 0：

1. 检查当前仓库、操作系统、Xcode、Swift、Python、Docker 和 Git 环境。
2. 若仓库为空，按本文件建立 `ios/`、`backend/`、`docs/` 目录；若已有项目，先分析并提出兼容方案。
3. 创建 `README.md`、`.gitignore`、`backend/.env.example`、`docs/IMPLEMENTATION_PLAN.md`、`docs/ARCHITECTURE.md`。
4. 在 `backend/` 建立最小 FastAPI 健康检查服务，在 `ios/` 建立最小 SwiftUI App（若当前环境无法运行 Xcode，生成项目文件并记录无法构建的原因）。
5. 为 RSS 解析建立一个独立模块和 fixture 测试，至少覆盖一份 RSS 2.0 与一份 Atom 样例。
6. 核实阿里云 Qwen-MT 当前官方 API 文档：endpoint、模型名、语言参数、请求结构、字符限制、错误码、价格入口；将核实日期、文档链接和待确认项写入 `docs/AI_TRANSLATION.md`。不得猜参数。
7. 创建 Mock TranslationProvider，但暂不调用真实 Qwen。
8. 运行能运行的测试和构建命令。
9. 最后只汇报 Phase 0 的结果、阻塞项和 Phase 1 计划。不要提前实现 Phase 2 以后内容。

---

## 13. 参考资料（实现前再次核实）

- Feedly API Overview: https://developers.feedly.com/reference/api-overview
- Feedly Feeds API: https://developers.feedly.com/reference/feeds-api
- Feedly Boards API: https://developers.feedly.com/reference/boards-api
- Feedly AI Feeds: https://developers.feedly.com/docs/ai-feeds-1
- Feedly Mute Filters: https://developers.feedly.com/docs/mute-filters
- Alibaba Cloud Model Studio Qwen-MT API: https://help.aliyun.com/en/model-studio/qwen-mt-api
- Alibaba Cloud Model Studio Machine Translation: https://www.alibabacloud.com/help/en/model-studio/machine-translation
- Apple SwiftData: https://developer.apple.com/documentation/swiftdata
- Apple BackgroundTasks: https://developer.apple.com/documentation/backgroundtasks

注意：Feedly 官方 API 文档仅作为理解 RSS 聚合产品资源模型的参考。本项目应建立自己的后端和数据模型，不依赖 Feedly 私有账户数据，也不假设 Feedly API 免费或允许将其作为本产品的后端。
