import SwiftUI

struct ArticleReaderView: View {
    @State private var model: ArticleReaderModel
    @State private var action: ArticleChange?
    @State private var translationRequested = false
    let onChange: (Article) -> Void

    init(article: Article, repository: ReaderRepository, onChange: @escaping (Article) -> Void) {
        _model = State(initialValue: ArticleReaderModel(article: article, repository: repository))
        self.onChange = onChange
    }

    var body: some View {
        let translation = displayedTranslation
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(title: translation?.title ?? model.article.title)
                Divider()
                if let error = model.error {
                    LoadFailure(message: error, hasCache: model.detail != nil) { await model.load() }
                }
                if let error = model.actionError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let detail = model.detail {
                    translationControls(detail)
                    if let translation {
                        Text(translation.body)
                            .font(.body)
                            .lineSpacing(5)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("translated-article-text")
                    } else {
                        articleBody(detail)
                    }
                } else if model.loading {
                    ProgressView("正在加载正文…")
                }
                if let url = model.article.url, let scheme = url.scheme,
                   ["http", "https"].contains(scheme) {
                    Link(destination: url) {
                        Label("打开原文", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 22)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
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
                .disabled(!model.canEdit || action != nil)

                Button {
                    action = .saved(!model.article.isSaved)
                } label: {
                    Label(model.article.isSaved ? "取消收藏" : "收藏文章",
                          systemImage: model.article.isSaved ? "bookmark.fill" : "bookmark")
                }
                .accessibilityIdentifier("toggle-saved")
                .disabled(!model.canEdit || action != nil)
            }
        }
        .task { await model.load() }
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

    private var displayedTranslation: (title: String, body: String)? {
        guard model.showingTranslation, let translation = model.detail?.translation else { return nil }
        let parts = translation.content.split(separator: "\n", maxSplits: 1)
        if parts.count == 2 {
            let body = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { return (String(parts[0]), body) }
        }
        return ("简体中文译文", translation.content)
    }

    private func header(title: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.article.feedTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
            Text(title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("article-title")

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
        if detail.translation != nil {
            VStack(alignment: .leading, spacing: 8) {
                Button(model.showingTranslation ? "查看原文" : "查看译文", action: model.toggleTranslation)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("toggle-translation")
                if model.showingTranslation {
                    Text(detail.bodyIsSummary ? "AI 翻译自 RSS 摘要，仅供参考" : "AI 翻译，仅供参考")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } else if translationRequested || model.translating {
            ProgressView("正在翻译…")
        } else if !detail.body.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    translationRequested = true
                } label: {
                    Label(model.translationError == nil ? "翻译全文" : "重试翻译", systemImage: "translate")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canEdit)
                .accessibilityIdentifier("translate-article")

                Text(model.translationError ?? (detail.bodyIsSummary
                    ? "将标题和订阅源提供的摘要发送给阿里云翻译。"
                    : "将标题和订阅源提供的正文发送给阿里云翻译。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(model.translationError == nil ? "translation-info" : "translation-error")
            }
        }
    }

    @ViewBuilder
    private func articleBody(_ detail: ArticleDetail) -> some View {
        if detail.body.isEmpty {
            Text("订阅源没有提供正文。")
                .foregroundStyle(.secondary)
        } else {
            if detail.bodyIsSummary {
                Text("RSS 摘要")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Text(detail.body)
                .font(.body)
                .lineSpacing(5)
                .textSelection(.enabled)
                .accessibilityIdentifier("article-body")
        }
    }
}
