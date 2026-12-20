import SwiftUI

enum ReaderAppearance: String, CaseIterable {
    case system, light, dark

    var title: LocalizedStringKey {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

struct MyView: View {
    let repository: ReaderRepository
    @Binding var appearance: ReaderAppearance

    var body: some View {
        NavigationStack {
            List {
                Section("订阅") {
                    NavigationLink {
                        SubscriptionsView(repository: repository, allowsManagement: false)
                    } label: {
                        Label("我的订阅", systemImage: "dot.radiowaves.left.and.right")
                    }
                    NavigationLink {
                        SubscriptionsView(repository: repository, allowsManagement: true)
                    } label: {
                        Label("订阅源管理", systemImage: "slider.horizontal.3")
                    }
                }

                Section("偏好设置") {
                    NavigationLink {
                        readingSettings
                    } label: {
                        Label("阅读设置", systemImage: "textformat")
                    }
                    NavigationLink {
                        TranslationSettingsView(repository: repository)
                    } label: {
                        Label("翻译设置", systemImage: "translate")
                    }
                    NavigationLink {
                        languageSettings
                    } label: {
                        Label("语言设置", systemImage: "globe")
                    }
                }

                NavigationLink {
                    about
                } label: {
                    Label("关于 iHolyRead", systemImage: "info.circle")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("我的")
        }
    }

    private var readingSettings: some View {
        Form {
            Section {
                Picker("阅读外观", selection: $appearance) {
                    ForEach(ReaderAppearance.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.inline)
            } footer: {
                Text("外观仅保存在本机。文字大小跟随系统设置。")
            }
        }
        .navigationTitle("阅读设置")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var languageSettings: some View {
        Form {
            Section {
                LabeledContent("界面语言", value: "简体中文")
            } footer: {
                Text("更多界面语言暂未开放。文章保留来源提供的原文。")
            }
        }
        .navigationTitle("语言设置")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var about: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("我去读")
                        .font(.title.bold())
                    Text("iHolyRead")
                        .foregroundStyle(.secondary)
                    Text("RSS 阅读与简体中文翻译")
                        .font(.subheadline)
                }
                .padding(.vertical, 8)
            }
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                LabeledContent("版本", value: version)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("关于 iHolyRead")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct TranslationSettingsView: View {
    private enum Field { case address, model, apiKey }

    let repository: ReaderRepository
    @FocusState private var focusedField: Field?
    @State private var address = ""
    @State private var model = ""
    @State private var apiKey = ""
    @State private var savedProfile: TranslationProfile?
    @State private var feedback: String?
    @State private var saving = false
    @State private var confirmingRemoval = false

    var body: some View {
        Form {
            Section {
                TextField("HTTPS API 地址", text: $address)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .address)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .model }
                    .accessibilityIdentifier("translation-api-address")
                TextField("模型名称", text: $model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .model)
                    .submitLabel(.next)
                    .onSubmit { focusedField = .apiKey }
                    .accessibilityIdentifier("translation-model-name")
                SecureField(savedProfile == nil ? "API Key" : "API Key 已保存，留空保留", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .apiKey)
                    .submitLabel(.done)
                    .onSubmit { focusedField = nil }
                    .accessibilityIdentifier("translation-api-key")
                Button("保存配置") { Task { await save() } }
                    .accessibilityIdentifier("save-translation-configuration")
                    .disabled(address.isEmpty || model.isEmpty || (apiKey.isEmpty && savedProfile == nil))
            } header: {
                Text("我的大模型")
            } footer: {
                Text("填写服务商提供的兼容接口地址和模型名称。配置保存在这台 iPhone。点按文章里的翻译按钮时，标题和正文才会发送给所选模型，费用按你的 API 账号规则结算。")
            }

            if let feedback {
                Text(feedback)
                    .font(.subheadline)
                    .accessibilityIdentifier("translation-configuration-feedback")
            }
            Section {
                LabeledContent("目标语言", value: "简体中文")
                LabeledContent("翻译方式", value: "手动翻译")
                LabeledContent("配置状态", value: savedProfile == nil ? "尚未配置" : "已配置")
            }
            if savedProfile != nil {
                Button("移除模型配置", role: .destructive) { confirmingRemoval = true }
            }
        }
        .disabled(saving)
        .navigationTitle("翻译设置")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("移除模型配置？", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("移除配置", role: .destructive) { Task { await remove() } }
        } message: {
            Text("移除地址、模型和 API Key。已经保存的译文仍可阅读。")
        }
        .task {
            do { show(try await repository.translationProfile()) }
            catch { feedback = error.localizedDescription }
        }
    }

    private func show(_ profile: TranslationProfile?) {
        savedProfile = profile
        address = profile?.endpoint.absoluteString ?? ""
        model = profile?.model ?? ""
        apiKey = ""
    }

    private func save() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            show(try await repository.saveTranslationProfile(address: address, model: model, apiKey: apiKey))
            focusedField = nil
            feedback = "模型配置已保存。"
        } catch {
            feedback = error.localizedDescription
        }
    }

    private func remove() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            try await repository.removeTranslationProfile()
            show(nil)
            feedback = "模型配置已移除。"
        } catch {
            feedback = error.localizedDescription
        }
    }
}
