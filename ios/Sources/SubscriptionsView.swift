import SwiftUI

struct SubscriptionsView: View {
    private enum Destination: Hashable {
        case articles(ArticleStream)
        case feed(Subscription)
    }

    let repository: ReaderRepository
    @State private var model: SubscriptionsModel
    @State private var path: [Destination] = []
    @State private var showingAdd = false
    @State private var confirmingUnsubscribe = false
    @State private var feedToUnsubscribe: Subscription?

    init(repository: ReaderRepository) {
        self.repository = repository
        _model = State(initialValue: SubscriptionsModel(repository: repository))
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section("阅读") {
                    NavigationLink(value: Destination.articles(.all)) {
                        Label("全部文章", systemImage: "tray")
                    }
                    NavigationLink(value: Destination.articles(.unread)) {
                        Label("未读文章", systemImage: "circle.fill")
                    }
                    NavigationLink(value: Destination.articles(.saved)) {
                        Label("收藏", systemImage: "bookmark")
                    }
                    .accessibilityIdentifier("saved-articles")
                }

                Section("订阅源") {
                    if model.isUnsubscribing {
                        ProgressView("正在取消订阅…")
                    } else if let failure = model.unsubscribeFailure {
                        LoadFailure(message: failure.message, hasCache: !model.subscriptions.isEmpty) {
                            await model.unsubscribe(feedID: failure.feedID)
                        }
                    }
                    if let error = model.error {
                        LoadFailure(message: error, hasCache: !model.subscriptions.isEmpty) {
                            await model.load()
                        }
                    } else if model.loading && model.subscriptions.isEmpty {
                        ProgressView("正在加载订阅…")
                    } else if model.subscriptions.isEmpty {
                        ContentUnavailableView {
                            Label("还没有订阅", systemImage: "dot.radiowaves.left.and.right")
                        } description: {
                            Text("添加 RSS 或 Atom 地址，开始阅读。")
                        } actions: {
                            Button("添加订阅") { showingAdd = true }
                                .buttonStyle(.borderedProminent)
                        }
                        .listRowBackground(Color.clear)
                    }

                    ForEach(model.subscriptions) { feed in
                        NavigationLink(value: Destination.feed(feed)) {
                            Label {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(feed.title)
                                        .font(.body.weight(.medium))
                                    Text("更新于 \(feed.fetchedAt, format: .dateTime.month().day().hour().minute())")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "dot.radiowaves.left.and.right")
                                    .foregroundStyle(Color.accentColor)
                            }
                            .padding(.vertical, 4)
                        }
                        .accessibilityIdentifier("subscription-\(feed.id)")
                        .swipeActions(allowsFullSwipe: false) {
                            Button("取消订阅", systemImage: "minus.circle") {
                                feedToUnsubscribe = feed
                                confirmingUnsubscribe = true
                            }
                            .tint(.red)
                            .disabled(model.loading)
                        }
                    }
                }
            }
            .disabled(model.isUnsubscribing)
            .navigationTitle("知流")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingAdd = true } label: {
                        Label("添加订阅", systemImage: "plus")
                    }
                    .accessibilityIdentifier("add-subscription")
                    .disabled(model.isUnsubscribing)
                }
            }
            .navigationDestination(for: Destination.self) { destination in
                switch destination {
                case .articles(let stream):
                    ArticleListView(stream: stream, repository: repository)
                case .feed(let feed):
                    ArticleListView(stream: .feed(feed.id), feed: feed, repository: repository)
                }
            }
            .sheet(isPresented: $showingAdd) {
                AddSubscriptionView(repository: repository) { subscription in
                    model.add(subscription)
                    showingAdd = false
                    path.append(.feed(subscription))
                }
            }
            .alert("取消订阅？", isPresented: $confirmingUnsubscribe, presenting: feedToUnsubscribe) { feed in
                Button("取消订阅", role: .destructive) {
                    Task { await model.unsubscribe(feedID: feed.id) }
                }
                Button("保留订阅", role: .cancel) {}
            } message: { feed in
                Text("取消订阅「\(feed.title)」，已收藏的文章仍可阅读。")
            }
            .task { await model.load() }
        }
    }
}

struct AddSubscriptionView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: AddSubscriptionModel
    @State private var action: AddSubscriptionModel.Action?
    @FocusState private var isEditing: Bool
    let onAdd: (Subscription) -> Void

    init(repository: ReaderRepository, onAdd: @escaping (Subscription) -> Void) {
        _model = State(initialValue: AddSubscriptionModel(repository: repository))
        self.onAdd = onAdd
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section("RSS 或 Atom 地址") {
                    TextField("https://example.com/feed.xml", text: $model.url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .focused($isEditing)
                        .disabled(action != nil)
                        .accessibilityLabel("订阅地址")
                        .accessibilityIdentifier("feed-url")
                        .onSubmit { startPreview() }
                    Button("预览订阅") { startPreview() }
                        .disabled(!model.canPreview || action != nil)
                        .accessibilityIdentifier("preview-subscription")
                }

                if let action {
                    ProgressView(action == .preview ? "正在预览…" : "正在添加…")
                }
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("subscription-error")
                }

                if let preview = model.preview {
                    Section("订阅预览") {
                        Text(preview.title)
                            .font(.headline)
                        if !preview.description.isEmpty {
                            Text(preview.description)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section("最近文章") {
                        if preview.articleTitles.isEmpty {
                            Text("这个订阅源还没有文章。")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(Array(preview.articleTitles.enumerated()), id: \.offset) { _, title in
                            Text(title)
                        }
                    }
                }
            }
            .navigationTitle("添加订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(action != nil)
                }
                if model.preview != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("确认添加") { action = .subscribe }
                            .disabled(action != nil)
                            .accessibilityIdentifier("confirm-subscription")
                    }
                }
            }
            .onChange(of: model.url) { model.resetPreview() }
            .task(id: action) {
                guard let current = action else { return }
                let subscription = await model.submit(current)
                action = nil
                if let subscription { onAdd(subscription) }
            }
        }
        .interactiveDismissDisabled(action != nil)
    }

    private func startPreview() {
        guard model.canPreview && action == nil else { return }
        isEditing = false
        model.resetPreview()
        action = .preview
    }
}
