import SwiftUI

struct ArticleReaderView: View {
    @State private var model: ArticleReaderModel
    @State private var action: ArticleChange?
    @State private var translationRequested = false
    @State private var showingTranslationSettings = false
    @State private var refreshRequested = false
    @State private var fullTextRequested = false
    @State private var readingProgress: Int?
    private let baseURL: URL
    private let repository: ReaderRepository
    let onChange: (Article) -> Void

    init(article: Article, repository: ReaderRepository, onChange: @escaping (Article) -> Void) {
        _model = State(initialValue: ArticleReaderModel(article: article, repository: repository))
        baseURL = repository.baseURL
        self.repository = repository
        self.onChange = onChange
    }

    var body: some View {
        VStack(spacing: 0) {
            if let readingProgress, model.detail?.hasReadableBody == true {
                let fraction = Double(readingProgress) / 100
                let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
                HStack(spacing: 10) {
                    ProgressView(value: fraction)
                    Text(percent)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, ReaderStyle.margin + 4)
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("阅读进度")
                .accessibilityValue(percent)
                .accessibilityIdentifier("article-reading-progress")
            }
            GeometryReader { viewport in
                scrollContent(viewportHeight: viewport.size.height)
            }
        }
        .background(Color(uiColor: .systemBackground))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    action = .read(!model.article.isRead)
                } label: {
                    Label(model.article.isRead ? "标为未读" : "标为已读",
                          systemImage: model.article.isRead ? "checkmark.circle.fill" : "checkmark.circle")
                }
                .accessibilityIdentifier("toggle-read")
                .disabled(!model.canEdit || action != nil || refreshRequested)

                Button {
                    action = .saved(!model.article.isSaved)
                } label: {
                    Label(model.article.isSaved ? "取消收藏" : "收藏文章",
                          systemImage: model.article.isSaved ? "bookmark.fill" : "bookmark")
                }
                .accessibilityIdentifier("toggle-saved")
                .disabled(!model.canEdit || action != nil || refreshRequested)
            }
        }
        .task {
            await model.load()
            await model.checkFullTextStatus()
        }
        .sheet(isPresented: $showingTranslationSettings, onDismiss: {
            Task { await model.reloadTranslationProfile() }
        }) {
            NavigationStack {
                TranslationSettingsView(repository: repository)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showingTranslationSettings = false }
                        }
                    }
            }
        }
        .task(id: refreshRequested) {
            guard refreshRequested else { return }
            await model.load()
            await model.checkFullTextStatus()
            refreshRequested = false
        }
        .task(id: fullTextRequested) {
            guard fullTextRequested else { return }
            await model.fetchFullText()
            fullTextRequested = false
        }
        .task(id: action) {
            guard let change = action else { return }
            let updated = await model.update(change)
            action = nil
            if let updated { onChange(updated) }
        }
        .task(id: translationRequested) {
            guard translationRequested else { return }
            await model.translate()
            translationRequested = false
        }
    }

    private func scrollContent(viewportHeight: CGFloat) -> some View {
        let translation = displayedTranslation
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(title: translation?.title ?? model.article.title)
                Divider()
                Button("检查更新", systemImage: "arrow.clockwise") { refreshRequested = true }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("check-article-update")
                    .disabled(model.loading || refreshRequested || fullTextRequested || action != nil)
                if model.loading || refreshRequested {
                    ProgressView(model.detail == nil ? "正在加载正文…" : "正在检查正文更新…")
                        .font(.subheadline)
                        .accessibilityIdentifier("article-detail-loading")
                }
                if let error = model.error {
                    LoadFailure(message: model.detail == nil
                        ? error : "\(error) 正在显示上次读取的内容，可能不是最新版本。") {
                        refreshRequested = true
                    }
                }
                if let error = model.actionError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let detail = model.detail {
                    if detail.bodyIsSummary {
                        Text("RSS 摘要")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("article-rss-summary")
                    }
                    if model.canFetchFullText { fullTextControls }
                    if detail.hasReadableBody {
                        translationControls(detail)
                        if let translation {
                            ReaderArticleText(text: translation.body, identifier: "translated-article-text")
                                .equatable()
                        } else {
                            ReaderArticleText(text: detail.body, identifier: "article-body")
                                .equatable()
                        }
                    } else {
                        Text("暂无可读正文")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("article-empty-body")
                    }
                    if !detail.images.isEmpty {
                        ArticleImageGallery(articleID: detail.article.id, images: detail.images,
                                            baseURL: baseURL)
                    }
                }
                if let url = model.article.url, let scheme = url.scheme?.lowercased(),
                   ["http", "https"].contains(scheme) {
                    Link(destination: url) {
                        Label("打开原文", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, ReaderStyle.margin + 4)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: Int?.self) { content in
                ArticleScrollMetrics(height: content.size.height,
                                     top: content.frame(in: .named("article-scroll")).minY)
                    .progress(in: viewportHeight).map { Int($0 * 100) }
            } action: { readingProgress = $0 }
        }
        .coordinateSpace(name: "article-scroll")
        .accessibilityIdentifier("article-reader-scroll")
    }

    @ViewBuilder
    private var fullTextControls: some View {
        let actionTitle = model.fullTextProgress?.status == .completed ? "查看全文" :
            (model.hasFullTextToCheck ? "查看全文进度" : "获取全文")
        Button(actionTitle, systemImage: "doc.text.magnifyingglass") {
            fullTextRequested = true
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("fetch-article-full-text")
        .disabled(model.loading || model.checkingFullTextStatus || model.fetchingFullText
                  || refreshRequested || fullTextRequested)

        if model.fetchingFullText {
            ProgressView("正在获取全文…")
                .font(.subheadline)
        } else if let error = model.fullTextError {
            Label(error, systemImage: "exclamationmark.circle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else if let progress = model.fullTextProgress {
            let status: String = switch progress.status {
            case .queued, .running: "正在获取全文，可稍后查询进度。"
            case .retrying: "暂未获取全文，将在稍后重试。"
            case .completed: "全文已获取。"
            case .failed: "未能获取全文，可继续阅读已有内容。"
            }
            Text(progress.message ?? status)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("article-full-text-status")
        }
    }

    private var displayedTranslation: (title: String, body: String)? {
        guard model.showingTranslation, model.detail?.hasReadableBody == true,
              let translation = model.detail?.preferredTranslation else { return nil }
        let parts = translation.content.split(separator: "\n", maxSplits: 1)
        if parts.count == 2 {
            let body = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { return (String(parts[0]), body) }
        }
        return ("简体中文译文", translation.content)
    }

    private func header(title: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.title.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("article-title")
            Text(model.article.feedTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)

            if let author = model.article.author {
                Text(author)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let date = model.article.publishedAt {
                Text(date, format: .dateTime.year().month().day().hour().minute())
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func translationControls(_ detail: ArticleDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if detail.preferredTranslation != nil {
                Button(model.showingTranslation ? "查看原文" : "查看译文", action: model.toggleTranslation)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("toggle-translation")
                if model.showingTranslation {
                    Text(detail.bodyIsSummary ? "AI 摘要译文，仅供参考" : "AI 翻译，仅供参考")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier(detail.bodyIsSummary ? "summary-translation" : "translation-disclaimer")
                    if let modelName = detail.deviceTranslation?.model {
                        Text("译文模型：\(modelName)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if translationRequested || model.translating {
                ProgressView("正在翻译…")
            } else if !model.hasCurrentTranslation {
                if let profile = model.translationProfile {
                    Button {
                        translationRequested = true
                    } label: {
                        Label(model.translationError != nil ? "重试翻译"
                              : (detail.bodyIsSummary ? "大模型翻译摘要" : "大模型翻译全文"), systemImage: "translate")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.loading)
                    .accessibilityIdentifier("translate-article")
                    Text("点按后，将标题和\(detail.bodyIsSummary ? "摘要" : "正文")发送给 \(profile.model)。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("translation-info")
                } else {
                    Button("配置大模型", systemImage: "translate") { showingTranslationSettings = true }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("configure-translation")
                }
            }
            if let error = model.translationError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("translation-error")
            }
        }
    }

}

private struct ReaderArticleText: View, Equatable {
    let text: String
    let identifier: String
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    var body: some View {
        Text(linkedText)
            .font(.body)
            .lineSpacing(6)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .accessibilityIdentifier(identifier)
    }

    private var linkedText: AttributedString {
        var attributed = AttributedString(text)
        let matches = Self.linkDetector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        for match in matches {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let range = Range(match.range, in: text),
                  let start = AttributedString.Index(range.lowerBound, within: attributed),
                  let end = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[start..<end].link = url
        }
        return attributed
    }
}

struct ArticleScrollMetrics {
    var height: CGFloat = 0
    var top: CGFloat = 0

    func progress(in viewportHeight: CGFloat) -> Double? {
        let scrollable = height - viewportHeight
        guard viewportHeight > 0, scrollable > 24 else { return nil }
        return min(max(Double(-top / scrollable), 0), 1)
    }
}
