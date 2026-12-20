import SwiftUI

struct ArticleListView: View {
    private struct LoadTrigger: Equatable {
        let active: Bool
        let revision: Int
    }

    let repository: ReaderRepository
    let title: String?
    let isActive: Bool
    private let homeReading: HomeReadingModel?
    private let showAll: (() -> Void)?
    @State private var model: ArticleListModel
    @State private var selectedArticle: Article?
    @State private var stateError: String?

    init(stream: ArticleStream, feed: Subscription? = nil, repository: ReaderRepository,
         title: String? = nil, isActive: Bool = true,
         homeReading: HomeReadingModel? = nil, showAll: (() -> Void)? = nil) {
        self.repository = repository
        self.title = title
        self.isActive = isActive
        self.homeReading = homeReading
        self.showAll = showAll
        _model = State(initialValue: ArticleListModel(stream: stream, feed: feed, repository: repository))
    }

    var body: some View {
        let articles = model.articles
        return List {
            if let homeReading, homeReading.action != nil || homeReading.refreshBatch != nil
                || homeReading.markedCount != nil || homeReading.error != nil || homeReading.hasPendingResult {
                homeStatus(homeReading)
            }
            if model.refreshingFeed {
                ProgressView("正在刷新订阅源…")
                    .listRowBackground(Color.clear)
            } else if let error = model.feedRefreshError {
                LoadFailure(message: error, hasCache: !articles.isEmpty) { await model.refreshFeed() }
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("feed-refresh-error")
            }
            if let error = model.error {
                LoadFailure(message: error, hasCache: !model.articles.isEmpty) {
                    await model.load()
                }
                .listRowBackground(Color.clear)
            } else if model.isShowingCachedArticles && !model.articles.isEmpty {
                Text("正在显示上次读取的内容")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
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
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if model.error == nil && model.articles.isEmpty && model.cursor == nil {
                emptyState
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            ForEach(Array(articles.enumerated()), id: \.element.id) { index, article in
                if homeReading != nil && startsNewDay(at: index, in: articles) {
                    dayHeading(article.sortAt)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                articleCard(article)
                    .listRowInsets(ReaderStyle.cardRowInsets)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button {
                            Task { await toggleRead(article) }
                        } label: {
                            Label(article.isRead ? "标为未读" : "标为已读", systemImage: "checkmark.circle")
                        }
                        .tint(.accentColor)
                        .disabled(model.updatingReadIDs.contains(article.id) || homeReading?.action == .markRead)
                        .accessibilityIdentifier("list-toggle-read-\(article.id)")
                    }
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
        .accessibilityIdentifier("article-list-scroll")
        .scrollContentBackground(.hidden)
        .background(ReaderStyle.background)
        .navigationTitle(title ?? model.feed?.title ?? model.stream.title)
        .navigationBarTitleDisplayMode(model.feed == nil ? .large : .inline)
        .toolbar {
            if case .feed = model.stream {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("刷新此订阅源", systemImage: "arrow.clockwise") {
                        Task { await model.refreshFeed() }
                    }
                    .disabled(model.loading || model.refreshingFeed)
                    .accessibilityIdentifier("refresh-current-feed")
                }
            }
        }
        .navigationDestination(item: $selectedArticle) { article in
            ArticleReaderView(article: article, repository: repository, onChange: model.apply)
        }
        .alert("无法更新文章", isPresented: Binding(
            get: { stateError != nil },
            set: { if !$0 { stateError = nil } }
        ), presenting: stateError) { _ in
            Button("好", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .task(id: LoadTrigger(active: isActive, revision: homeReading?.reloadRevision ?? 0)) {
            if isActive { await model.load() }
        }
        .refreshable { await refresh() }
    }

    private func refresh() async {
        if let homeReading {
            await homeReading.refresh()
        } else if case .feed = model.stream {
            await model.refreshFeed()
        } else {
            await model.load()
        }
    }

    private func toggleRead(_ article: Article) async {
        do {
            try await model.toggleRead(for: article)
        } catch is CancellationError {
        } catch {
            stateError = error.localizedDescription
        }
    }

    private func startsNewDay(at index: Int, in articles: [Article]) -> Bool {
        index == 0 || !Calendar.current.isDate(articles[index].sortAt,
                                              inSameDayAs: articles[index - 1].sortAt)
    }

    private func dayHeading(_ date: Date) -> some View {
        let calendar = Calendar.current
        let title = calendar.isDateInToday(date) ? "今天" :
            calendar.isDateInYesterday(date) ? "昨天" : date.formatted(.dateTime.year().month().day())
        return Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("article-day")
    }

    private func homeStatus(_ reading: HomeReadingModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if reading.action == .markRead {
                ProgressView("正在标记已读…")
            } else if let count = reading.markedCount {
                Text("已将 \(count) 篇文章标记为已读")
                    .accessibilityIdentifier("mark-all-read-result")
            }

            if let batch = reading.refreshBatch, batch.status.isFinished {
                Text("新增 \(batch.newArticles) 篇 · \(batch.successfulSources)/\(batch.totalSources) 个来源成功")
                    .accessibilityIdentifier("subscription-refresh-result")
                if batch.status == .failed { Text("本轮刷新未完成") }
                ForEach(batch.sources.filter { $0.status == .failed }) { source in
                    Label("\(source.title)：\(source.message ?? "刷新失败")", systemImage: "exclamationmark.circle")
                        .accessibilityIdentifier("refresh-failed-source-\(source.id)")
                }
            } else if let batch = reading.refreshBatch {
                if reading.action == nil {
                    Text("刷新结果待确认，已检查 \(batch.completedSources)/\(batch.totalSources) 个来源。")
                } else if batch.totalSources > 0 {
                    ProgressView("正在刷新订阅…", value: Double(batch.completedSources),
                                 total: Double(batch.totalSources))
                        .accessibilityIdentifier("subscription-refresh-progress")
                } else {
                    ProgressView("正在刷新订阅…")
                        .accessibilityIdentifier("subscription-refresh-progress")
                }
            } else if reading.action == .refresh {
                ProgressView("正在启动刷新…")
                    .accessibilityIdentifier("subscription-refresh-progress")
            }

            if let error = reading.error { Text(error) }
            if reading.hasPendingResult && reading.action == nil {
                Button("查询操作结果") { Task { await reading.checkPendingResults() } }
                    .buttonStyle(.borderless)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func articleCard(_ article: Article) -> some View {
        let updatingFavorite = model.updatingFavoriteIDs.contains(article.id)
        return HStack(alignment: .top, spacing: 4) {
            Button {
                selectedArticle = article
            } label: {
                ArticleRow(article: article)
            }
            .buttonStyle(.plain)
            .disabled(updatingFavorite)
            .accessibilityIdentifier("article-\(article.id)")

            Button {
                Task {
                    do {
                        try await model.toggleFavorite(for: article)
                    } catch is CancellationError {
                    } catch {
                        stateError = error.localizedDescription
                    }
                }
            } label: {
                Group {
                    if updatingFavorite {
                        ProgressView()
                    } else {
                        Image(systemName: article.isSaved ? "bookmark.fill" : "bookmark")
                            .foregroundStyle(article.isSaved ? Color.accentColor : Color.secondary)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(updatingFavorite)
            .accessibilityLabel(article.isSaved ? "取消收藏" : "收藏文章")
            .accessibilityIdentifier("article-favorite-\(article.id)")
        }
        .padding(ReaderStyle.cardPadding)
        .background(ReaderStyle.card, in: .rect(cornerRadius: ReaderStyle.cardRadius))
    }

    @ViewBuilder
    private var emptyState: some View {
        switch model.stream {
        case .saved:
            ContentUnavailableView(
                "还没有收藏", systemImage: "bookmark",
                description: Text("在文章列表或详情点按书签，即可在这里找到它。")
            )
        case .unread:
            if showAll != nil {
                ContentUnavailableView {
                    Label("没有未读文章", systemImage: "checkmark.circle")
                } actions: {
                    Button("查看全部") { showAll?() }
                        .buttonStyle(.borderless)
                    Button("刷新订阅") { Task { await refresh() } }
                        .buttonStyle(.borderless)
                        .disabled(homeReading?.action != nil)
                }
            } else {
                ContentUnavailableView("没有未读文章", systemImage: "checkmark.circle")
            }
        case .feed:
            ContentUnavailableView {
                Label("还没有文章", systemImage: "tray")
            } description: {
                Text("刷新这个订阅源后再查看。")
            } actions: {
                Button("刷新此订阅源") { Task { await model.refreshFeed() } }
                    .buttonStyle(.bordered)
                    .disabled(model.refreshingFeed)
                    .accessibilityIdentifier("refresh-empty-feed")
            }
        case .all:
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
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if !article.isRead {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 3 }
                        .accessibilityHidden(true)
                }
                Text(article.title)
                    .font(.headline.weight(article.isRead ? .medium : .semibold))
                    .lineLimit(3)
            }

            HStack(spacing: 8) {
                Text(article.feedTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let date = article.publishedAt {
                    let thisYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
                    Text(date, format: thisYear ? .dateTime.month().day().hour().minute() : .dateTime.year().month().day())
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if !article.summary.isEmpty {
                Text(article.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(article.isRead ? "已读" : "未读")
    }
}
