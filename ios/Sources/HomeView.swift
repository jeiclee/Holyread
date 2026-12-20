import SwiftUI

struct HomeView: View {
    let repository: ReaderRepository
    let isActive: Bool
    @State private var stream: ArticleStream = .unread
    @State private var reading: HomeReadingModel
    @State private var confirmingMarkRead = false
    @State private var showingAdd = false
    @State private var addedFeed: Subscription?

    init(repository: ReaderRepository, isActive: Bool) {
        self.repository = repository
        self.isActive = isActive
        _reading = State(initialValue: HomeReadingModel(repository: repository))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("筛选文章", selection: $stream) {
                    Text("全部").tag(ArticleStream.all)
                    Text("未读").tag(ArticleStream.unread)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("home-article-filter")
                .padding(.horizontal, ReaderStyle.margin)
                .padding(.vertical, 8)
                .background(ReaderStyle.background)

                ArticleListView(stream: stream, repository: repository, title: "首页",
                                isActive: isActive, homeReading: reading, showAll: { stream = .all })
                    .id(stream)
            }
            .navigationTitle("首页")
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            Task { await reading.refresh() }
                        } label: {
                            Label("刷新订阅", systemImage: "arrow.clockwise")
                        }
                        .disabled(reading.action != nil)
                        .accessibilityIdentifier("refresh-subscriptions")

                        Button {
                            confirmingMarkRead = true
                        } label: {
                            Label("一键已阅", systemImage: "checkmark.circle")
                        }
                        .disabled(reading.action != nil)
                        .accessibilityIdentifier("mark-all-read")

                        Button {
                            showingAdd = true
                        } label: {
                            Label("添加订阅", systemImage: "plus")
                        }
                        .accessibilityIdentifier("add-subscription")
                    }
                }
                .confirmationDialog("一键已阅", isPresented: $confirmingMarkRead, titleVisibility: .visible) {
                    Button("标记全部为已读", role: .destructive) {
                        Task { await reading.markAllRead() }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("将标记全部现有未读文章为已读，包括已退订来源和未加载的文章。文章、收藏和译文会保留。")
                }
                .navigationDestination(item: $addedFeed) { feed in
                    ArticleListView(stream: .feed(feed.id), feed: feed, repository: repository, isActive: isActive)
                }
                .sheet(isPresented: $showingAdd) {
                    AddSubscriptionView(repository: repository) { feed in
                        showingAdd = false
                        addedFeed = feed
                    }
                }
        }
        .task(id: isActive) {
            if isActive { await reading.checkPendingResults() }
        }
        .onChange(of: reading.readRevision) { _, _ in stream = .unread }
    }
}
