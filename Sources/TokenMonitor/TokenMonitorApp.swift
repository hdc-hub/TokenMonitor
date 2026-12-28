import SwiftUI
import AppKit
import Combine

@main
struct TokenMonitorApp: App {
    @StateObject private var state: AppState
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        let state = AppState()
        _state = StateObject(wrappedValue: state)
        AppState.shared = state
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView().environmentObject(state)
        } label: {
            MenuBarLabel(state: state)
        }
        .menuBarExtraStyle(.window)
        .commands {
            SettingsCommands()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let app = NSApp, let state = AppState.shared {
            switch state.appearance {
            case .system: app.appearance = nil
            case .light: app.appearance = NSAppearance(named: .aqua)
            case .dark: app.appearance = NSAppearance(named: .darkAqua)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { SettingsWindowController.shared.show() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppState.shared?.stop()
    }

    @MainActor @objc func openSettings() {
        SettingsWindowController.shared.show()
    }
}

// MARK: - 账号编辑器（设置窗口内，不依赖菜单栏弹窗）

struct AccountEditorView: View {
    @EnvironmentObject var state: AppState
    let account: APIAccount?
    let onDone: () -> Void
    let onCancel: () -> Void

    @LocalState private var name = ""
    @LocalState private var provider: Provider = .codex
    @LocalState private var apiKey = ""
    @LocalState private var threshold = "20"
    @LocalState private var enabled = true
    @LocalState private var alertEnabled = true
    @LocalState private var showsInOverview = true
    @LocalState private var showsInMenuBar = true
    @LocalState private var shortName = ""
    @LocalState private var menuBarWindow: WindowPreference = .lowest
    @LocalState private var overviewWindow: WindowPreference? = nil
    @LocalState private var showsReset = false
    @LocalState private var showsPlan = false
    @LocalState private var showsExtra = false
    @LocalState private var showsCredentialExpiry = false
    @LocalState private var credentialKind: LocalCredentialKind = .authFile
    @LocalState private var authPath = ""
    @LocalState private var accountIDHint = ""
    @LocalState private var test: TestState = .idle
    @LocalState private var confirmDelete = false
    @LocalState private var cnyThreshold = "10"
    @LocalState private var usdThreshold = "2"
    @LocalState private var saveError: String?
    @LocalState private var testGeneration: Int = 0

    enum TestState: Equatable {
        case idle, running
        case success(String)
        case failure(String)
    }

    private var isEditing: Bool { account != nil }
    private var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedPath: String { authPath.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section("账号") {
                TextField("名称", text: $name, prompt: Text(placeholderName))
                Picker("服务商", selection: Binding(get: { provider }, set: { value in
                    guard !isEditing, value != provider else { return }
                    provider = value
                    clearCredentialInputs()
                    credentialKind = value == .deepseek ? .apiKey : .authFile
                    threshold = value == .deepseek ? "10" : String(format: "%.0f", state.defaultAlertThreshold)
                })) {
                    ForEach(Provider.allCases) { item in Text(item.displayName).tag(item) }
                }
                .disabled(isEditing)
                TextField("菜单栏简称", text: $shortName, prompt: Text(provider.menuBarPrefix))
            }

            Section("凭据") {
                if provider.usesAuthFile {
                    Picker("凭据来源", selection: Binding(get: { credentialKind }, set: { value in
                        guard value != credentialKind else { return }
                        credentialKind = value
                        clearCredentialInputs()
                    })) {
                        ForEach([LocalCredentialKind.authFile, .pastedToken]) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                    switch credentialKind {
                    case .authFile:
                        TextField("auth.json 路径（留空用默认）", text: $authPath)
                        Text(defaultAuthPlaceholder).font(.caption).foregroundStyle(.secondary)
                    default:
                        SecureField(isEditing ? "access_token（留空表示不修改）" : "access_token", text: $apiKey)
                        if provider == .codex {
                            TextField("ChatGPT account id（可选）", text: $accountIDHint)
                        }
                        Text(pastedTokenWarning).font(.caption).foregroundStyle(.orange)
                    }
                } else if provider == .gemini {
                    Text("Gemini Pro 使用本机 Antigravity 的登录凭据从云端获取额度，无需手动输入 API Key。关掉 Antigravity 后仍可读取，前提是本机登录过一次。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    SecureField(isEditing ? "API Key（留空表示不修改）" : "DeepSeek API Key", text: $apiKey)
                    Text("仅发送到 https://api.deepseek.com/user/balance，只查询余额，不发送模型请求。Key 加密保存在本机。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let account, state.needsKey(account) {
                        Label("当前凭据缺失或无效，请重新填写 API Key。", systemImage: "key.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                HStack {
                    Button("测试连接") { runTest() }.disabled(!canTest || test == .running)
                    testStatus
                }
            }

            Section("显示") {
                Toggle("启用监控", isOn: $enabled)
                Toggle("显示在总览", isOn: $showsInOverview)
                Toggle("显示在菜单栏", isOn: $showsInMenuBar)
                Text("停用后停止请求与预警，但保留显示偏好。隐藏只影响对应视图，监控仍会继续。")
                    .font(.caption).foregroundStyle(.secondary)
                if provider.isPercentBased {
                    Picker("菜单栏周期", selection: $menuBarWindow) {
                        ForEach(WindowPreference.allCases) { pref in Text(pref.displayName).tag(pref) }
                    }
                    Picker("总览周期", selection: Binding(
                        get: { overviewWindow ?? .lowest },
                        set: { overviewWindow = $0 == .lowest ? nil : $0 }
                    )) {
                        Text("全部").tag(WindowPreference.lowest)
                        Text("短周期").tag(WindowPreference.primary)
                        Text("长周期").tag(WindowPreference.secondary)
                    }
                    Toggle("菜单栏显示重置时间", isOn: $showsReset)
                    Toggle("菜单栏显示套餐", isOn: $showsPlan)
                    Toggle("菜单栏显示额外额度", isOn: $showsExtra)
                    Toggle("菜单栏显示凭据到期", isOn: $showsCredentialExpiry)
                }
            }

            Section("通知") {
                Toggle("低额度通知", isOn: $alertEnabled)
                    .onChange(of: alertEnabled) { _, newValue in
                        if newValue, !state.environment.isDemo, !state.environment.isTest,
                           !state.environment.disableNotifications {
                            AlertEngine.shared.requestAuthorizationIfNeeded()
                        }
                    }
                if provider.isPercentBased {
                    HStack {
                        Text("预警线")
                        Spacer()
                        TextField("20", text: $threshold).textFieldStyle(.roundedBorder).frame(width: 80)
                        Text("%")
                    }
                } else {
                    HStack {
                        Text("CNY 预警线")
                        Spacer()
                        TextField("10", text: $cnyThreshold).textFieldStyle(.roundedBorder).frame(width: 80)
                        Text("¥")
                    }
                    HStack {
                        Text("USD 预警线")
                        Spacer()
                        TextField("2", text: $usdThreshold).textFieldStyle(.roundedBorder).frame(width: 80)
                        Text("$")
                    }
                    Text("按币种独立设置，建议 CNY 10、USD 2；不换汇、不相加。").font(.caption).foregroundStyle(.secondary)
                }
            }

            Section {
                HStack {
                    if isEditing {
                        Button("删除账号", role: .destructive) {
                            if confirmDelete { if let account { state.deleteAccount(account); onCancel() } }
                            else { confirmDelete = true }
                        }
                    }
                    Spacer()
                    Button("取消", action: onCancel).keyboardShortcut(.cancelAction)
                    Button(isEditing ? "保存" : "添加") { submit() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSubmit)
                }
                if confirmDelete {
                    Text("再次点击「删除账号」确认。只删除 Quota 的记录和本机保存的 Key，不会删除外部 CLI 的登录文件。")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let saveError {
                    Label(saveError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { prefill() }
    }

    // 仅用户选择不同服务或来源时清空输入。预填直接赋值，不触发 Picker 的 setter。
    private func clearCredentialInputs() {
        testGeneration += 1
        test = .idle
        apiKey = ""
        authPath = ""
        accountIDHint = ""
        saveError = nil
    }

    private var placeholderName: String {
        switch provider {
        case .codex: return "例如：Codex 主力"
        case .gemini: return "例如：Gemini Pro 本机"
        case .grok: return "例如：Grok 主力"
        case .deepseek: return "例如：DeepSeek API"
        }
    }

    private var defaultAuthPlaceholder: String {
        provider == .grok ? "留空 = ~/.grok/auth.json" : "留空 = ~/.codex/auth.json"
    }

    private var pastedTokenWarning: String {
        provider == .grok
            ? "Grok 的 access_token 约 6 小时有效；推荐使用 auth.json，程序会在过期时续期并写回。"
            : "粘贴的 token 约 10 天有效；Codex 的 refresh_token 会轮换，程序刻意不自动续期。"
    }

    @ViewBuilder
    private var testStatus: some View {
        switch test {
        case .idle: EmptyView()
        case .running: ProgressView().controlSize(.small)
        case .success(let detail): Label(detail, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
        case .failure(let message): Label(message, systemImage: "xmark.circle.fill").foregroundStyle(.red).font(.caption)
        }
    }

    private var canTest: Bool {
        if provider == .gemini { return true }
        if provider == .deepseek {
            return !trimmedKey.isEmpty || (isEditing && account.map { state.lookupCredential($0.id).value != nil } == true)
        }
        return credentialKind == .authFile ? true : !trimmedKey.isEmpty
    }

    private var canSubmit: Bool {
        guard !isEditing else { return true }
        if provider == .gemini { return true }
        if provider == .deepseek { return !trimmedKey.isEmpty }
        return credentialKind == .authFile ? true : !trimmedKey.isEmpty
    }

    private func prefill() {
        guard let account else {
            credentialKind = provider == .deepseek ? .apiKey : .authFile
            threshold = provider == .deepseek ? "10" : String(format: "%.0f", state.defaultAlertThreshold)
            return
        }
        name = account.name
        provider = account.provider
        threshold = String(format: "%.0f", account.alertThreshold)
        cnyThreshold = String(format: "%.2f", account.deepSeekThresholds?["CNY"] ?? 10)
        usdThreshold = String(format: "%.2f", account.deepSeekThresholds?["USD"] ?? 2)
        enabled = account.isEnabled
        alertEnabled = account.alertEnabled
        showsInOverview = account.showsInOverview
        showsInMenuBar = account.showsInMenuBar
        shortName = account.shortName
        menuBarWindow = account.menuBarWindow
        overviewWindow = account.overviewWindow
        showsReset = account.menuBarShowsReset
        showsPlan = account.menuBarShowsPlan
        showsExtra = account.menuBarShowsExtra
        showsCredentialExpiry = account.menuBarShowsCredentialExpiry
        credentialKind = account.credentialKind
        authPath = account.authFilePath ?? ""
        accountIDHint = account.accountIDHint ?? ""
    }

    private func runTest() {
        if state.environment.isDemo || state.environment.isTest || state.environment.disableNetwork {
            test = .failure("演示与测试模式已禁用真实连接验证")
            return
        }
        testGeneration += 1
        let generation = testGeneration
        test = .running
        let provider = self.provider
        let key = trimmedKey
        let accountID = account?.id
        let credentialKind = self.credentialKind
        let authURL: URL = trimmedPath.isEmpty
            ? (provider == .grok ? GrokAuthStore.defaultAuthFileURL : CodexAuthStore.defaultAuthFileURL)
            : URL(fileURLWithPath: (trimmedPath as NSString).expandingTildeInPath)
        let hint = accountIDHint.isEmpty ? nil : accountIDHint
        Task { @MainActor in
            guard generation == self.testGeneration, provider == self.provider else { return }
            do {
                let detail: String
                switch provider {
                case .deepseek:
                    let saved: String? = {
                        if !key.isEmpty { return key }
                        guard let accountID, case .found(let value) = state.lookupCredential(accountID) else { return nil }
                        return value
                    }()
                    guard let saved else { throw DeepSeekError.invalidKey }
                    let payload = try await DeepSeekBalanceService.shared.fetch(apiKey: saved)
                    detail = "连接正常 · " + payload.balanceInfos.map { QuotaCurrency.format($0.totalBalance, currency: $0.currency) }.joined(separator: " / ")
                case .grok:
                    let credential: GrokCredential = credentialKind == .authFile ? .authFile(authURL) : .token(key)
                    let usage = try await GrokUsageService.shared.fetch(credential: credential)
                    detail = "连接正常" + (usage.lowestRemaining.map { " · 剩余 \(Int($0.rounded()))%" } ?? "")
                case .codex:
                    let credential: CodexCredential = credentialKind == .authFile ? .authFile(authURL) : .token(key, accountID: hint)
                    let usage = try await CodexUsageService.shared.fetch(credential: credential)
                    let remaining = [usage.primary, usage.secondary].compactMap { $0?.remainingPercent }.min()
                    detail = "连接正常" + (remaining.map { " · 剩余 \(Int($0.rounded()))%" } ?? "")
                case .gemini:
                    let usage = try await GeminiProService.shared.fetch()
                    let remaining = [usage.primary, usage.secondary].compactMap { $0?.remainingPercent }.min()
                    detail = "连接正常" + (remaining.map { " · 剩余 \(Int($0.rounded()))%" } ?? "")
                }
                guard generation == self.testGeneration, provider == self.provider else { return }
                test = .success(detail)
            } catch {
                guard generation == self.testGeneration, provider == self.provider else { return }
                test = .failure(error.localizedDescription)
            }
        }
    }

    private func submit() {
        let value = Double(threshold) ?? (provider == .deepseek ? 10 : state.defaultAlertThreshold)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let account {
            var updated = account
            updated.name = cleanName.isEmpty ? account.name : cleanName
            updated.alertThreshold = value
            updated.isEnabled = enabled
            updated.alertEnabled = alertEnabled
            updated.showsInOverview = showsInOverview
            updated.showsInMenuBar = showsInMenuBar
            updated.shortName = shortName
            updated.menuBarWindow = menuBarWindow
            updated.menuBarShowsReset = showsReset
            updated.menuBarShowsPlan = showsPlan
            updated.menuBarShowsExtra = showsExtra
            updated.menuBarShowsCredentialExpiry = showsCredentialExpiry
            updated.overviewWindow = overviewWindow
            if provider == .deepseek {
                var thresholds = account.deepSeekThresholds ?? [:]
                if let value = Double(cnyThreshold), value >= 0 { thresholds["CNY"] = value }
                if let value = Double(usdThreshold), value >= 0 { thresholds["USD"] = value }
                updated.deepSeekThresholds = thresholds
            }
            let currentKey: String?
            if provider.usesAuthFile {
                updated.credentialKind = credentialKind
                updated.authFilePath = credentialKind == .authFile ? (trimmedPath.isEmpty ? nil : trimmedPath) : nil
                if credentialKind == .pastedToken && provider == .codex {
                    updated.accountIDHint = accountIDHint.isEmpty ? nil : accountIDHint
                } else if credentialKind != account.credentialKind {
                    updated.accountIDHint = nil
                }
                currentKey = credentialKind == .pastedToken ? trimmedKey : nil
            } else if provider == .deepseek {
                currentKey = trimmedKey
            } else {
                currentKey = nil
            }
            let saved = state.updateAccount(updated, newKey: (currentKey?.isEmpty == false) ? currentKey : nil)
            if saved { onDone() }
            else { saveError = "保存失败，请检查凭据文件或数据目录权限后重试。" }
        } else {
            var created = APIAccount(name: cleanName.isEmpty ? provider.displayName : cleanName,
                                     provider: provider, alertThreshold: value)
            created.alertEnabled = alertEnabled
            created.isEnabled = enabled
            created.showsInOverview = showsInOverview
            created.showsInMenuBar = showsInMenuBar
            created.shortName = shortName
            created.menuBarWindow = menuBarWindow
            created.menuBarShowsReset = showsReset
            created.menuBarShowsPlan = showsPlan
            created.menuBarShowsExtra = showsExtra
            created.menuBarShowsCredentialExpiry = showsCredentialExpiry
            created.overviewWindow = overviewWindow
            created.credentialKind = provider == .deepseek ? .apiKey : credentialKind
            created.authFilePath = provider.usesAuthFile && credentialKind == .authFile
                ? (trimmedPath.isEmpty ? nil : trimmedPath) : nil
            created.accountIDHint = provider == .codex && credentialKind == .pastedToken
                ? (accountIDHint.isEmpty ? nil : accountIDHint) : nil
            let currentKey: String?
            if provider.usesAuthFile { currentKey = credentialKind == .pastedToken ? trimmedKey : nil }
            else if provider == .deepseek { currentKey = trimmedKey }
            else { currentKey = nil }
            if provider == .deepseek {
                var thresholds: [String: Double] = [:]
                if let value = Double(cnyThreshold), value >= 0 { thresholds["CNY"] = value }
                if let value = Double(usdThreshold), value >= 0 { thresholds["USD"] = value }
                created.deepSeekThresholds = thresholds
            }
            let saved = state.addAccount(created, apiKey: (currentKey?.isEmpty == false) ? currentKey : nil)
            if saved { onDone() }
            else { saveError = "保存失败，请检查凭据文件或数据目录权限后重试。" }
        }
    }
}

// MARK: - 菜单栏快捷入口与快捷键

extension AppState {
    @MainActor private static var sharedStorage: AppState?
    @MainActor static var shared: AppState? {
        get { sharedStorage }
        set { sharedStorage = newValue }
    }
}

struct SettingsCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { SettingsWindowController.shared.show() }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .appInfo) {
            Button("关于 Quota") { SettingsFocus.shared.section = .about; SettingsWindowController.shared.show() }
        }
        CommandGroup(replacing: .appTermination) {
            Button("退出 Quota") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
        }
    }
}


/// 把 SwiftUI 的 Window 场景登记到共享控制器，确保 ⌘, 和重复打开复用同一窗口。
struct SettingsWindowAdopter: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window { SettingsWindowController.shared.adopt(window) }
        }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window { SettingsWindowController.shared.adopt(window) }
        }
    }
}
