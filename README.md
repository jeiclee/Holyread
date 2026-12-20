# 我去读（iHolyRead）

## 开源初衷

让信息获取更公开、透明、自由，是开发「我去读」的初衷。希望每个人都能更方便地获取和阅读公开信息，自己选择关注的信息源，并跨越语言障碍获取知识。

现在将项目源码开放，希望有需要的人可以自由获取、自行部署、学习、修改和继续开发。

联系邮箱 [jiegoo@gmail.com](mailto:jiegoo@gmail.com)

项目采用 [MIT 许可证](LICENSE)。

## 使用与开发指南

我去读是一款用 SwiftUI 开发的原生阅读器，支持公开的 RSS 和 Atom 订阅源。应用显示为「我去读」，连接自行运行的 FastAPI 后端。订阅源提供的内容以原文保存。

当前以开发版源码开源。运行时需要能够访问所订阅的 RSS 来源，翻译功能需要使用者配置自己的模型接口。真实模型联调尚待完成。

## 在 iPhone 模拟器上运行

准备 Xcode 和 iPhone 模拟器运行环境、Docker Desktop、uv，以及 Python 3.12 或更高版本。在项目根目录启动 PostgreSQL。

```sh
docker compose up -d --wait postgres
```

在终端启动后端服务，并保持终端运行。

```sh
cd backend
uv sync --locked --python 3.12
export DATABASE_URL=postgresql+psycopg://holyread@127.0.0.1:55432/holyread
uv run alembic upgrade head
uv run uvicorn app.main:app --host 127.0.0.1 --port 8000
```

用 Xcode 打开 `ios/Holyread.xcodeproj`，选择 `Holyread` 运行方案和一台 iPhone 模拟器，再按 **⌘R**。如果修改了 `ios/project.yml`，请在项目根目录运行 `xcodegen generate --spec ios/project.yml`，重新生成 Xcode 工程。

如果 Docker 无法使用，请保持 `DATABASE_URL` 未设置，运行相同的迁移和后端启动命令。SQLite 数据保存在 `backend/data/reader.sqlite3`。PostgreSQL 和 SQLite 各自保存一份本地订阅和文章。

打开「我去读」，按 **＋ → 预览订阅 → 确认添加**。可以使用以下公开订阅源试用。

- RSS 2.0 [BBC 科技新闻](https://feeds.bbci.co.uk/news/technology/rss.xml)
- Atom [Stack Overflow 上的 Swift 问答](https://stackoverflow.com/feeds/tag?tagnames=swift)

打开文章后，点按书签图标可以收藏，点按勾选图标可以切换已读状态。已收藏的文章可在「收藏」中查看。首页下拉或点按刷新按钮可以主动刷新全部订阅源，单个订阅源也可以单独刷新。

## 启用简体中文翻译

1. 在 iPhone 打开「我的 → 翻译设置」，填写服务商提供的 HTTPS API 地址、模型名称和 API Key，然后点「保存配置」。密钥保存在这台 iPhone 的系统钥匙串。
2. 打开一篇有文字内容的文章，点按「大模型翻译全文」。只有摘要的文章显示「大模型翻译摘要」。每次请求由所选服务商按该 API 账号的规则计费。
3. 通过「查看原文」和「查看译文」切换。当正文和所选模型匹配时，重新打开文章可直接读取本机缓存。重新配置模型只影响后续翻译。

支持 Chat Completions 兼容接口及阿里云 Qwen-MT。 [千问设置及旧版客户端接入](docs/千问翻译接入说明.md)

## 运行测试与检查

在 `backend/` 目录运行自动化测试和代码格式检查。

```sh
uv run pytest
uv run ruff check
uv run ruff format --check
```

旧版后端翻译接口的测试使用模拟请求和临时 SQLite 数据库。iOS 单元测试使用模拟模型验证本机配置和译文缓存。

启动本机后端和模拟器，然后从项目根目录运行界面联调测试。测试会添加 BBC 公开订阅源，验证重启应用后已读和收藏状态仍然保留。请使用空的开发数据库做隔离测试。

```sh
xcodebuild -project ios/Holyread.xcodeproj -scheme Holyread \
  -destination 'platform=iOS Simulator,id=YOUR_SIMULATOR_UDID' \
  -derivedDataPath "$PWD/ios/build/Debug" -parallel-testing-enabled NO test
```

运行 `xcrun simctl list devices booted` 可以查到模拟器的设备标识符（UDID）。接口文档和健康检查可在 Mac 上打开。 [接口文档](http://localhost:8000/docs) · [健康检查](http://localhost:8000/health)

## 常见问题

- 应用连不上后端时，在 Mac 上打开健康检查页面，确认端口 `8000` 上的服务已启动。
- PostgreSQL 无法连接时，打开 Docker Desktop，再运行 `docker compose up -d --wait postgres`。
- 预览失败时，检查输入的地址是否为公开的 RSS 或 Atom 订阅地址。也可以用上面的示例地址重试。

## 项目文档

- [项目架构与接口](docs/项目架构与接口.md)
- [开发实施计划](docs/开发实施计划.md)
- [千问翻译接入说明](docs/千问翻译接入说明.md)
- [我去读界面设计规范](docs/我去读界面设计规范.md)
- [第一阶段开发指令](第一阶段开发指令.md)
