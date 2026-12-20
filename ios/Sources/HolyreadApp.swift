import SwiftUI

@main
struct HolyreadApp: App {
    private let repository = ReaderRepository()
    @AppStorage("readerAppearance") private var appearance: ReaderAppearance = .system
    @State private var selection: MainTab = .home

    private enum MainTab: Hashable {
        case home, discover, saved, profile
    }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selection) {
                HomeView(repository: repository, isActive: selection == .home)
                    .tabItem { Label("首页", systemImage: "house") }
                    .tag(MainTab.home)

                DiscoverView(repository: repository, isActive: selection == .discover)
                    .tabItem { Label("发现", systemImage: "safari") }
                    .tag(MainTab.discover)

                NavigationStack {
                    ArticleListView(stream: .saved, repository: repository, isActive: selection == .saved)
                }
                .tabItem { Label("收藏", systemImage: "bookmark") }
                .tag(MainTab.saved)

                MyView(repository: repository, appearance: $appearance)
                    .tabItem { Label("我的", systemImage: "person.crop.circle") }
                    .tag(MainTab.profile)
            }
            .tint(Color.accentColor)
            .environment(\.locale, Locale(identifier: "zh-Hans-CN"))
            .preferredColorScheme(appearance.colorScheme)
        }
    }
}

enum ReaderStyle {
    static let background = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    static let margin: CGFloat = 16
    static let cardPadding: CGFloat = 12
    static let cardRadius: CGFloat = 14
    static let cardRowInsets = EdgeInsets(top: 5, leading: margin, bottom: 5, trailing: margin)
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
