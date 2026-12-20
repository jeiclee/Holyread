import SwiftUI

struct ArticleListView: View {
    let repository: ReaderRepository
    @State private var model: ArticleListModel

    init(stream: ArticleStream, feed: Subscription? = nil, repository: ReaderRepository) {
        self.repository = repository
        _model = State(initialValue: ArticleListModel(stream: stream, feed: feed, repository: repository))
    }

    var body: some View {
        List {
            if let error = model.error {
                LoadFailure(message: error, hasCache: !model.articles.isEmpty) {
                    await model.load(refreshFeed: true)
                }
            } else if model.isShowingCachedArticles && !model.articles.isEmpty {
                Text("正在显示上次读取的内容")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let feed = model.feed {
                Text("更新于 \(feed.fetchedAt, format: .dateTime.month().day().hour().minute())")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            if model.loading && model.articles.isEmpty {
                ProgressView("正在加载文章…")
            } else if model.error == nil && model.articles.isEmpty && model.cursor == nil {
                emptyState
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            ForEach(model.articles) { article in
                NavigationLink {
                    ArticleReaderView(article: article, repository: repository, onChange: model.apply)
                } label: {
                    ArticleRow(article: article)
                }
                .accessibilityIdentifier("article-\(article.id)")
            }

            if let pagingError = model.pagingError {
                LoadFailure(message: pagingError) { await model.loadMore() }
            } else if model.loadingMore {
                ProgressView("正在加载更多…")
            } else if model.cursor != nil {
                Button("加载更多") { Task { await model.loadMore() } }
                    .buttonStyle(.borderless)
            }
        }
        .listStyle(.plain)
        .navigationTitle(model.feed?.title ?? model.stream.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.load() }
        .refreshable { await model.load(refreshFeed: true) }
    }

    @ViewBuilder
    private var emptyState: some View {
        switch model.stream {
        case .saved:
            ContentUnavailableView(
                "还没有收藏", systemImage: "bookmark",
                description: Text("在文章详情中点按书签，即可在这里找到它。")
            )
        case .unread:
            ContentUnavailableView("没有未读文章", systemImage: "checkmark.circle")
        case .all, .feed:
            ContentUnavailableView(
                "还没有文章", systemImage: "tray",
                description: Text("添加订阅或下拉刷新后再查看。")
            )
        }
    }
}

private struct ArticleRow: View {
    let article: Article

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                if !article.isRead {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
                Text(article.feedTitle)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let date = article.publishedAt {
                    Text(date, format: .dateTime.month().day())
                }
                if article.isSaved {
                    Image(systemName: "bookmark.fill")
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Text(article.title)
                .font(.headline)
                .foregroundStyle(article.isRead ? .secondary : .primary)
                .lineLimit(3)

            if !article.summary.isEmpty {
                Text(article.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityValue(article.isRead ? "已读" : "未读")
    }
}
