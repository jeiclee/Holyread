import SwiftUI

struct DiscoverView: View {
    private struct LoadTrigger: Equatable {
        let active: Bool
        let filters: DiscoverModel.Filters
    }

    let isActive: Bool
    @State private var model: DiscoverModel
    @State private var showingUnsubscribeConfirmation = false
    @State private var feedToUnsubscribe: CatalogFeed?
    @FocusState private var isSearching: Bool

    init(repository: ReaderRepository, isActive: Bool) {
        self.isActive = isActive
        _model = State(initialValue: DiscoverModel(repository: repository))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchField
                    .padding(.horizontal, ReaderStyle.margin)
                    .padding(.top, 8)
                categories
                    .padding(.vertical, 6)
                Divider()
                results
            }
            .background(ReaderStyle.background)
            .navigationTitle("发现")
            .navigationBarTitleDisplayMode(.large)
            .alert("取消订阅？", isPresented: $showingUnsubscribeConfirmation, presenting: feedToUnsubscribe) { feed in
                Button("取消订阅", role: .destructive) {
                    Task { await model.setSubscribed(false, feedID: feed.id) }
                }
                Button("保留订阅", role: .cancel) {}
            } message: { feed in
                Text("取消订阅「\(feed.name)」，已收藏的文章仍可阅读。")
            }
        }
        .task(id: LoadTrigger(active: isActive, filters: model.filters)) {
            if isActive { await model.load(debounceSearch: true) }
        }
    }

    private var searchField: some View {
        @Bindable var model = model
        return HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("搜索媒体或感兴趣的主题", text: $model.query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($isSearching)
                .onSubmit { isSearching = false }
                .accessibilityIdentifier("catalog-search")
            if !model.query.isEmpty {
                Button {
                    model.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
                .accessibilityIdentifier("catalog-clear-search")
            }
        }
        .frame(minHeight: 44)
        .padding(.leading, 12)
        .padding(.trailing, model.query.isEmpty ? 12 : 0)
        .background(ReaderStyle.card, in: .rect(cornerRadius: ReaderStyle.cardRadius))
    }

    private var categories: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(DiscoverModel.Category.allCases, id: \.self) { category in
                    let selected = model.category == category
                    Button {
                        model.category = category
                        isSearching = false
                    } label: {
                        Text(verbatim: category.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            .background(
                                selected ? Color.accentColor.opacity(0.12) : ReaderStyle.card,
                                in: .capsule
                            )
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("catalog-category-\(category.rawValue)")
                }
            }
            .padding(.horizontal, ReaderStyle.margin)
        }
        .scrollIndicators(.hidden)
    }

    private var results: some View {
        List {
            if model.isLoading && model.feeds.isEmpty {
                ProgressView("正在加载信息源…")
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("catalog-loading")
            } else if let error = model.error {
                LoadFailure(message: error, hasCache: !model.feeds.isEmpty) {
                    await model.load()
                }
                .accessibilityIdentifier("catalog-error")
            } else if model.feeds.isEmpty {
                ContentUnavailableView(
                    "未找到信息源", systemImage: "magnifyingglass",
                    description: Text("试试其他关键词或分类。")
                )
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("catalog-empty")
            }

            ForEach(model.feeds) { feed in
                CatalogFeedRow(feed: feed, isUpdating: model.updatingSubscriptionIDs.contains(feed.id)) {
                    Task { await selectSubscription(for: feed) }
                }
                .listRowInsets(ReaderStyle.cardRowInsets)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                if let error = model.subscriptionError(for: feed) {
                    LoadFailure(message: error) { await selectSubscription(for: feed) }
                }
            }

            if model.isLoadingMore {
                ProgressView("正在加载更多…")
            } else if let error = model.pagingError {
                LoadFailure(message: error) { await model.loadMore() }
            } else if model.hasMore {
                Button("加载更多") { Task { await model.loadMore() } }
                    .disabled(model.isLoading)
                    .accessibilityIdentifier("catalog-load-more")
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await model.load() }
        .accessibilityIdentifier("catalog-list")
    }

    private func selectSubscription(for feed: CatalogFeed) async {
        guard !model.updatingSubscriptionIDs.contains(feed.id) else { return }
        if feed.isSubscribed {
            feedToUnsubscribe = feed
            showingUnsubscribeConfirmation = true
        } else {
            await model.setSubscribed(true, feedID: feed.id)
        }
    }
}

private struct CatalogFeedRow: View {
    let feed: CatalogFeed
    let isUpdating: Bool
    let changeSubscription: () -> Void

    private var metadata: String {
        let locale = Locale(identifier: "zh-Hans-CN")
        let country = feed.country.map { locale.localizedString(forRegionCode: $0) ?? $0 }
        let language = feed.language.map { locale.localizedString(forIdentifier: $0) ?? $0 }
        return [feed.category, country, language].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            icon
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(feed.name)
                        .font(.headline)
                        .layoutPriority(1)
                    Spacer(minLength: 4)
                    subscriptionButton
                }
                if !feed.description.isEmpty {
                    Text(feed.description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if !metadata.isEmpty {
                    Text(metadata)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(ReaderStyle.cardPadding)
        .background(ReaderStyle.card, in: .rect(cornerRadius: ReaderStyle.cardRadius))
    }

    private var subscriptionButton: some View {
        Button(action: changeSubscription) {
            HStack(spacing: 4) {
                if isUpdating {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityHidden(true)
                }
                Text(feed.isSubscribed ? "已添加" : "添加")
            }
            .font(.caption.weight(.semibold))
            .fixedSize()
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .foregroundStyle(feed.isSubscribed ? Color.secondary : Color.accentColor)
            .background(
                feed.isSubscribed ? Color(uiColor: .tertiarySystemFill) : Color.accentColor.opacity(0.12),
                in: .capsule
            )
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isUpdating)
        .accessibilityHint(feed.isSubscribed ? "点按后确认取消订阅" : "点按订阅此信息源")
        .accessibilityIdentifier("catalog-subscription-\(feed.id)")
    }

    private var icon: some View {
        AsyncImage(url: feed.iconURL) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Image(systemName: "newspaper")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.accentColor.opacity(0.10))
            }
        }
        .frame(width: 42, height: 42)
        .clipShape(.rect(cornerRadius: 11))
        .accessibilityHidden(true)
    }
}
