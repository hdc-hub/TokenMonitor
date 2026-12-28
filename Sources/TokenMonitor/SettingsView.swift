import SwiftUI
import AppKit
import ServiceManagement
import UniformTypeIdentifiers

/// 独立设置窗口。用原生 Form / Section / Picker / Toggle，支持 ⌘,。
/// 从菜单栏打开时主动激活并聚焦；重复打开复用同一个窗口。
@MainActor
final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func show(selecting accountID: UUID? = nil) {
        if let existing = NSApp.windows.first(where: { $0.identifier?.rawValue == "quota-settings" }) {
            window = existing
        }
        if window == nil, let existing = NSApp.windows.first(where: { $0.title == "Quota 设置" }) {
            window = existing
        }
        if window == nil {
            let state = AppState.shared ?? AppState()
            AppState.shared = state
            let hosting = NSHostingController(rootView: SettingsView().environmentObject(state))
            let newWindow = NSWindow(contentViewController: hosting)
            newWindow.title = "Quota 设置"
            newWindow.styleMask = [NSWindow.StyleMask.titled, .closable, .miniaturizable, .resizable]
            newWindow.setContentSize(NSSize(width: 840, height: 620))
            newWindow.minSize = NSSize(width: 760, height: 540)
            newWindow.isReleasedWhenClosed = false
            // 菜单位置可能位于右侧/外接屏；用当前主屏可见区域居中，避免窗口跑到屏幕外。
            if let screen = NSScreen.main ?? NSScreen.screens.first {
                let visible = screen.visibleFrame
                let size = newWindow.frame.size
                let x = visible.midX - size.width / 2
                let y = visible.midY - size.height / 2
                newWindow.setFrameOrigin(NSPoint(x: max(visible.minX + 12, x), y: max(visible.minY + 12, y)))
            } else {
                newWindow.center()
            }
            newWindow.identifier = NSUserInterfaceItemIdentifier("quota-settings")
            window = newWindow
        }
        if let accountID {
            SettingsFocus.shared.requestedAccountID = accountID
            SettingsFocus.shared.section = .accounts
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    func adopt(_ window: NSWindow) {
        window.identifier = NSUserInterfaceItemIdentifier("quota-settings")
        self.window = window
    }

    func close() { window?.close() }
}

@MainActor
final class SettingsFocus: ObservableObject {
    @Published var section: SettingsSection = .general
    @Published var requestedAccountID: UUID?
    static let shared = SettingsFocus()
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "通用"
    case accounts = "服务与账号"
    case notifications = "通知"
    case about = "关于"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .accounts: return "person.2"
        case .notifications: return "bell"
        case .about: return "info.circle"
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var focus = SettingsFocus.shared
    @LocalState private var confirming: AppState.StorageIssue?

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $focus.section) { section in
                Label(section.rawValue, systemImage: section.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .tag(section)
            }
            .listStyle(.sidebar)
            .frame(minWidth: 148, idealWidth: 160)
        } detail: {
            if let issue = state.storageIssue {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                    Text("\(issue.rawValue)无法读取").font(.headline)
                    Text("已暂停监控和写入。请先检查文件权限或从备份还原，再重新读取。")
                    if let hint = state.recoveryHint { Text(hint).foregroundStyle(.secondary) }
                    HStack {
                        Button("重新读取") { state.repairStorage(issue) }
                        Button("备份并重建…", role: .destructive) { confirming = issue }
                    }
                }
                .multilineTextAlignment(.center).padding(24)
                .alert(item: $confirming) { target in
                    Alert(title: Text("重建\(target.rawValue)？"),
                          message: Text("将在数据目录保留原文件副本。\(target.consequence)备份校验失败时将停止。"),
                          primaryButton: .destructive(Text("备份并重建")) { state.repairStorage(target, rebuild: true) },
                          secondaryButton: .cancel(Text("取消")))
                }
            } else {
                settingsDetail
            }
        }
        .frame(minWidth: 640, minHeight: 520)
    }

    @ViewBuilder private var settingsDetail: some View {
            switch focus.section {
            case .general: GeneralSettingsView()
            case .accounts: AccountsSettingsView()
            case .notifications: NotificationsSettingsView()
            case .about: AboutSettingsView()
            }
    }
}

// MARK: - 通用

struct GeneralSettingsView: View {
    @EnvironmentObject var state: AppState
    @LocalState private var launchAtLoginStatus: String = "未注册"
    @LocalState private var launchAtLoginError: String?

    var body: some View {
        Form {
            Section("菜单栏") {
                Picker("显示模式", selection: Binding(get: { state.menuBarMode }, set: { state.setMenuBarMode($0) })) {
                    ForEach(MenuBarMode.allCases) { mode in Text(mode.displayName).tag(mode) }
                }
                Text(state.menuBarMode.explanation).font(.caption).foregroundStyle(.secondary)
                MenuBarPreview()
                if state.menuBarMode == .minimal {
                    Picker("极简样式", selection: Binding(get: { state.minimalStyle }, set: { state.minimalStyle = $0; state.persistSettings() })) {
                        ForEach(MinimalStyle.allCases) { style in Text(style.displayName).tag(style) }
                    }
                    .pickerStyle(.segmented)
                }
                if state.menuBarMode == .carousel {
                    Picker("轮播间隔", selection: Binding(get: { state.menuBarCarouselSeconds }, set: { state.menuBarCarouselSeconds = $0; state.persistSettings() })) {
                        ForEach([3, 5, 10, 30], id: \.self) { seconds in Text("\(seconds) 秒").tag(seconds) }
                    }
                    Text("仅当菜单栏候选账号超过一个时才会启动定时器；当前 \(state.menuBarVisibleAccounts.count) 个候选。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if state.menuBarMode == .fixed {
                    Picker("固定账号", selection: Binding(
                        get: { state.menuBarFixedAccountID ?? state.menuBarVisibleAccounts.first?.id },
                        set: { state.menuBarFixedAccountID = $0; state.persistSettings() })) {
                        ForEach(state.menuBarVisibleAccounts) { account in Text(account.name).tag(Optional(account.id)) }
                    }
                    if let id = state.menuBarFixedAccountID, !state.menuBarVisibleAccounts.contains(where: { $0.id == id }) {
                        Text("固定账号已停用或删除，当前回退智能模式。").font(.caption).foregroundStyle(.orange)
                    }
                }
                if state.menuBarMode == .sideBySide {
                    SideBySidePicker()
                    Text("并排最多四家；刘海屏上可用宽度更少，可缩短简称或减少并排项。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("显示数值", isOn: Binding(get: { state.menuBarShowsBalance }, set: { state.menuBarShowsBalance = $0; state.persistSettings() }))
            }
            Section("刷新与外观") {
                Picker("自动刷新间隔", selection: Binding(get: { state.refreshIntervalMinutes }, set: { state.refreshIntervalMinutes = $0; state.persistSettings() })) {
                    ForEach([1, 5, 15, 30, 60], id: \.self) { minutes in Text(minutes == 60 ? "1 小时" : "\(minutes) 分钟").tag(minutes) }
                }
                Picker("外观", selection: Binding(get: { state.appearance }, set: { state.appearance = $0; state.persistSettings(); applyAppearance() })) {
                    ForEach(AppearanceMode.allCases) { mode in Text(mode.displayName).tag(mode) }
                }
                Toggle("登录时启动", isOn: Binding(get: { state.launchAtLogin }, set: { state.launchAtLogin = $0; state.persistSettings(); applyLaunchAtLogin($0) }))
                if let launchAtLoginError {
                    Text(launchAtLoginError).font(.caption).foregroundStyle(.orange)
                }
                Text("登录项状态：\(launchAtLoginStatus)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refreshLaunchAtLoginStatus)
    }

    private func applyAppearance() {
        let app = NSApplication.shared
        switch state.appearance {
        case .system: app.appearance = nil
        case .light: app.appearance = NSAppearance(named: .aqua)
        case .dark: app.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        let env = state.environment
        if env.isTest || env.isDemo || env.disableLoginItem { return }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = "登录项注册失败：\(error.localizedDescription)"
            state.launchAtLogin = SMAppService.mainApp.status == .enabled
        }
        refreshLaunchAtLoginStatus()
    }

    private func refreshLaunchAtLoginStatus() {
        switch SMAppService.mainApp.status {
        case .enabled: launchAtLoginStatus = "已注册"
        case .requiresApproval: launchAtLoginStatus = "等待系统设置批准"
        case .notRegistered: launchAtLoginStatus = "未注册"
        case .notFound: launchAtLoginStatus = "不可用"
        @unknown default: launchAtLoginStatus = "未知"
        }
    }
}

struct MenuBarPreview: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("即时预览").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if state.menuBarMode == .sideBySide {
                    ForEach(state.menuBarSideBySideAccounts()) { account in
                        Text(MenuBarTextBuilder.text(for: account, state: state, compact: true))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                    }
                } else if let account = state.menuBarAccountForDisplay() {
                    MenuBarLabel(state: state, previewAccount: account, previewOnly: true)
                } else {
                    MenuBarTextBuilder.glyph(for: .unknown).font(.system(size: 15))
                }
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5))
        }
    }
}

struct SideBySidePicker: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("并排账号（最多 4 个）").font(.caption).foregroundStyle(.secondary)
            ForEach(state.menuBarVisibleAccounts) { account in
                Toggle(isOn: Binding(
                    get: { state.menuBarSideBySideIDs.contains(account.id) || (state.menuBarSideBySideIDs.isEmpty && state.menuBarSideBySideAccounts().contains { $0.id == account.id }) },
                    set: { on in
                        var ids = state.menuBarSideBySideIDs.isEmpty ? state.menuBarSideBySideAccounts().map(\.id) : state.menuBarSideBySideIDs
                        if on { if !ids.contains(account.id) && ids.count < 4 { ids.append(account.id) } }
                        else { ids.removeAll { $0 == account.id } }
                        state.menuBarSideBySideIDs = ids
                        state.persistSettings()
                    })) {
                    Text("\(account.displayShortName) · \(account.name)")
                }
            }
        }
    }
}

// MARK: - 账号设置

struct AccountsSettingsView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var focus = SettingsFocus.shared
    @LocalState private var editingAccountID: UUID?
    @LocalState private var isAdding = false

    var body: some View {
        HSplitView {
            List(selection: Binding(get: { editingAccountID }, set: { editingAccountID = $0; isAdding = false })) {
                Section("服务商顺序") {
                    ForEach(state.providerOrder) { provider in
                        HStack {
                            Text(provider.displayName)
                            Spacer()
                            Text("\(state.accounts.filter { $0.provider == provider }.count) 个账号")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .contextMenu {
                            Button("上移") { moveProvider(provider, by: -1) }
                            Button("下移") { moveProvider(provider, by: 1) }
                        }
                    }
                }
                Section("账号（拖动调整顺序）") {
                    ForEach(state.menuBarOrderedAccounts) { account in
                        AccountRow(account: account).tag(account.id)
                    }
                    .onMove { source, destination in state.moveAccount(from: source, to: destination) }
                }
            }
            .listStyle(.sidebar)
            .frame(minWidth: 220, idealWidth: 240)
            .toolbar {
                ToolbarItemGroup {
                    Button { isAdding = true; editingAccountID = nil } label: { Label("添加账号", systemImage: "plus") }
                    Button { importLocal() } label: { Label("导入本机账号", systemImage: "square.and.arrow.down") }
                }
            }

            Group {
                if isAdding {
                    AccountEditorView(account: nil, onDone: { isAdding = false }, onCancel: { isAdding = false })
                } else if let id = editingAccountID, let account = state.accounts.first(where: { $0.id == id }) {
                    AccountEditorView(account: account, onDone: { editingAccountID = id }, onCancel: { editingAccountID = nil })
                        .id(account.id)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 36, weight: .light)).foregroundStyle(.tertiary)
                        Text("选择一个账号进行编辑").font(.headline)
                        Text("或点击「添加账号」录入 DeepSeek API Key。账号编辑器独立于菜单栏弹窗，收起弹窗后仍可输入。")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .frame(maxWidth: 300)
                        HStack {
                            Button("添加账号") { isAdding = true }
                            Button("导入本机账号") { importLocal() }
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 360)
        }
        .onAppear {
            if let requested = focus.requestedAccountID { editingAccountID = requested; focus.requestedAccountID = nil }
        }
    }

    private func moveProvider(_ provider: Provider, by delta: Int) {
        guard let index = state.providerOrder.firstIndex(of: provider) else { return }
        let target = index + delta
        guard state.providerOrder.indices.contains(target) else { return }
        state.providerOrder.swapAt(index, target)
        state.persistSettings()
    }

    private func importLocal() {
        let env = state.environment
        guard !env.isDemo, !env.isTest, !env.disableNetwork, !env.skipLocalImport else { return }
        if CodexAuthStore.hasDefaultCredential, state.addLocalCodexAccount() != nil { return }
        if GrokAuthStore.hasDefaultCredential, state.addLocalGrokAccount() != nil { return }
        if state.geminiAvailable, state.addLocalGeminiAccount() != nil { return }
    }
}

struct AccountRow: View {
    @EnvironmentObject var state: AppState
    let account: APIAccount

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(account.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                Text(account.provider.displayName + (account.isEnabled ? "" : " · 已停用"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if state.needsKey(account) {
                Image(systemName: "key.fill").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button(account.isEnabled ? "停用" : "启用") { state.setAccountEnabled(account, enabled: !account.isEnabled) }
            Button("删除", role: .destructive) { state.deleteAccount(account) }
        }
    }

    private var color: Color {
        switch state.status(for: account) {
        case .normal: return .accentColor
        case .warning: return .orange
        case .exhausted, .error: return .red
        default: return .secondary
        }
    }
}

// MARK: - 通知

struct NotificationsSettingsView: View {
    @EnvironmentObject var state: AppState
    @LocalState private var thresholdDrafts: [UUID: String] = [:]

    var body: some View {
        Form {
            Section("低额度通知") {
                Text("每账号独立开关与阈值，默认 20%。首次启用通知时才会请求系统权限；6 小时冷却，恢复后重置，未知、过期和查询失败不会触发。")
                    .font(.caption).foregroundStyle(.secondary)
                if state.accounts.isEmpty {
                    Text("还没有账号。先在「服务与账号」中添加账号。").foregroundStyle(.secondary)
                }
                ForEach(state.accounts) { account in
                    Toggle(isOn: Binding(get: { account.alertEnabled }, set: { newValue in
                        var updated = account; updated.alertEnabled = newValue
                        state.updateAccount(updated, newKey: nil)
                        if newValue, !state.environment.isDemo, !state.environment.isTest,
                           !state.environment.disableNotifications {
                            AlertEngine.shared.requestAuthorizationIfNeeded()
                        }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.name)
                            Text(account.provider.displayName + " · " + (account.provider == .deepseek ? "按币种金额" : "剩余百分比"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if account.provider.isPercentBased {
                        HStack {
                            Text("预警线")
                            Spacer()
                            TextField("20", text: Binding(get: { thresholdDrafts[account.id] ?? String(format: "%.0f", account.alertThreshold) },
                                                           set: { thresholdDrafts[account.id] = $0; saveThreshold($0, account: account) }))
                                .textFieldStyle(.roundedBorder).frame(width: 80)
                            Text("%")
                        }
                    } else {
                        HStack {
                            Text("CNY 阈值")
                            Spacer()
                            TextField("10", text: Binding(get: { String(format: "%.2f", account.deepSeekThresholds?["CNY"] ?? 10) },
                                                           set: { saveCurrencyThreshold($0, account: account, currency: "CNY") }))
                                .textFieldStyle(.roundedBorder).frame(width: 90)
                        }
                        HStack {
                            Text("USD 阈值")
                            Spacer()
                            TextField("2", text: Binding(get: { String(format: "%.2f", account.deepSeekThresholds?["USD"] ?? 2) },
                                                           set: { saveCurrencyThreshold($0, account: account, currency: "USD") }))
                                .textFieldStyle(.roundedBorder).frame(width: 90)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func saveThreshold(_ text: String, account: APIAccount) {
        guard let value = Double(text), value >= 0 else { return }
        var updated = account; updated.alertThreshold = value
        state.updateAccount(updated, newKey: nil)
    }

    private func saveCurrencyThreshold(_ text: String, account: APIAccount, currency: String) {
        guard let value = Double(text), value >= 0 else { return }
        var updated = account
        var dict = updated.deepSeekThresholds ?? [:]
        dict[currency] = value
        updated.deepSeekThresholds = dict
        state.updateAccount(updated, newKey: nil)
    }
}

// MARK: - 关于

struct AboutSettingsView: View {
    @EnvironmentObject var state: AppState
    @LocalState private var confirmClear = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    if let icon = NSImage(named: "AppIcon") ?? NSImage(contentsOfFile: Bundle.main.path(forResource: "AppIcon", ofType: "icns") ?? "") {
                        Image(nsImage: icon).resizable().frame(width: 64, height: 64)
                    } else {
                        Image(systemName: "q.circle.fill").font(.system(size: 56)).foregroundStyle(Color.accentColor)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Quota").font(.title2.weight(.semibold))
                        Text("AI 额度监控 · \(AppVersion.display)").foregroundStyle(.secondary)
                        Text("只在本机运行，无自建中转、遥测或云同步。").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Section(title: "数据来源与适用范围") {
                    Text("Codex：chatgpt.com 的 wham/usage 接口（非官方，可能随厂商改版失效）。")
                    Text("Grok：grok.com 的 GrokBuildBilling 接口（非官方），access_token 过期时会尝试续期并写回 auth.json。")
                    Text("Gemini Pro：读取本机 Antigravity 登录凭据后访问 Google 云端额度接口（非官方，需要本机曾登录过 Antigravity）。")
                    Text("DeepSeek：官方公开余额接口 https://api.deepseek.com/user/balance，仅查询余额，不发送模型请求。")
                    Text("金额按币种独立展示，不换汇、不相加；百分比与金额不做直接比较。")
                }
                Section(title: "数据目录与凭据") {
                    Text(AppPaths.displayPath).textSelection(.enabled)
                    Text("凭据加密文件：\(state.credentialStorageLocation)（\(state.credentialBindingDescription)）")
                        .font(.caption).textSelection(.enabled)
                    Text("粘贴型凭据使用 AES-GCM 加密，密钥由本机硬件标识派生；同一用户下的进程仍可解密，这是相比系统钥匙串的明确取舍。")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("启用文件诊断日志（默认关闭，仅记录事件类别）", isOn: Binding(
                        get: { DebugLog.isEnabled },
                        set: { DebugLog.setFileLogEnabled($0) }
                    ))
                    HStack {
                        Button("打开数据文件夹") { NSWorkspace.shared.open(AppPaths.dataDirectory) }
                        Button("清空诊断日志") { DebugLog.clear() }
                    }
                }
                Section(title: "诊断与隐私") {
                    Text("日志位置：\(DebugLog.location)").font(.caption).foregroundStyle(.secondary)
                    Text("日志不包含 API Key、请求头或原始服务响应。发布构建关闭详细调试输出，文件日志有大小上限。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section(title: "项目链接") {
                    Link("GitHub 项目", destination: URL(string: "https://github.com/hdc-hub/TokenMonitor")!)
                    Text("MIT License。未经确认不会覆盖现有安装、推送或公开发布。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func Section<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }
}
