import SwiftUI

@main
struct HolyreadApp: App {
    private let repository = ReaderRepository()

    var body: some Scene {
        WindowGroup {
            SubscriptionsView(repository: repository)
                .tint(Color.accentColor)
                .environment(\.locale, Locale(identifier: "zh-Hans-CN"))
        }
    }
}

struct LoadFailure: View {
    let message: String
    var hasCache = false
    let retry: () async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: "exclamationmark.circle")
                .foregroundStyle(.secondary)
            if hasCache {
                Text("正在显示上次读取的内容")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button("重试") { Task { await retry() } }
                .buttonStyle(.borderless)
        }
        .font(.subheadline)
        .padding(.vertical, 4)
    }
}
