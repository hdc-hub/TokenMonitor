import Foundation
import Combine
import SwiftUI

/// 一个账号的一次刷新结果。服务层和 AppState 用它解耦，便于用假服务测试。
enum RefreshOutcome: Equatable {
    case percent(remaining: Double?, limitReached: Bool,
                 grok: GrokUsage? = nil, codex: CodexUsage? = nil, gemini: GeminiProUsage? = nil)
    case deepSeek(DeepSeekBalancePayload)
    case failure(message: String, suggestion: String? = nil,
                 temporary: Bool = false, retryAfter: TimeInterval? = nil,
                 requiresCredentialEdit: Bool = false, offline: Bool = false)
    case skipped

    var isSuccess: Bool {
        if case .percent = self { return true }
        if case .deepSeek = self { return true }
        return false
    }
}

enum RefreshSource: Equatable {
    case automatic
    case manual
    case wake
}

enum RefreshTrigger: Equatable {
    case automatic
    case manual
    case wake
    case offlineRecovery
}

@MainActor
final class AppState: ObservableObject {

    @Published var accounts: [APIAccount] = [] {
        didSet { recomputeMenuBarState() }
    }
    @Published var balances: [UUID: AccountBalance] = [:]
    @Published var isRefreshing = false
    /// 正在刷新中的账号集合。菜单栏的「部分未更新」靠它和逐账号状态判断。
    @Published var refreshingAccountIDs: Set<UUID> = []
    @Published var lastRefresh: Date?
    @Published var accountsNeedingKey: Set<UUID> = []
    @Published var geminiAvailable = false
    @Published var isOnline = true
    @Published var migrationNotice: String?
    @Published var migrationWarning: String?
    enum StorageIssue: String, Identifiable {
        case accounts = "账号列表"
        case credentials = "凭据库"
        var id: String { rawValue }
        var consequence: String {
            self == .accounts ? "账号列表将清空，需要重新添加账号。" : "已保存的密钥将清空，需要重新填写。"
        }
    }
    @Published private(set) var storageIssue: StorageIssue?
    @Published private(set) var recoveryHint: String?

    // MARK: 显示设置（UserDefaults 持久化）
    @Published var menuBarMode: MenuBarMode = .smart
    @Published var minimalStyle: MinimalStyle = .iconOnly
    @Published var menuBarCarouselSeconds: Int = 5
    @Published var menuBarSideBySideIDs: [UUID] = []
    @Published var menuBarFixedAccountID: UUID?
    @Published var menuBarShowsBalance: Bool = true
    @Published var appearance: AppearanceMode = .system
    @Published var providerOrder: [Provider] = Provider.allCases
    @Published var refreshIntervalMinutes: Int = 5
    @Published var alertCooldownEnabled: Bool = true
    @Published var launchAtLogin: Bool = false

    private let env: AppEnvironment
    var environment: AppEnvironment { env }
    private let defaults: UserDefaults
    private let accountStore: AccountStore
    private let credentials: CredentialStore
    private let alertEngine: AlertEngine
    private let demoMode: Bool
    /// 测试可注入的服务结果；生产为 nil，走真实服务。
    var testOutcomeProvider: (@Sendable (APIAccount) async -> RefreshOutcome)?

    private var refreshTimer: Timer?
    private var lastBackoffCleanup: Date = .distantPast
    private var rotationTimer: Timer?
    @Published private var menuBarRotation: Int = 0
    private var inFlightGenerations: [UUID: Int] = [:]
    private var backoffUntil: [UUID: Date] = [:]
    private var lastAttemptAt: [UUID: Date] = [:]
    private var consecutiveTemporaryFailures: [UUID: Int] = [:]
    private let minimumTemporaryBackoff: TimeInterval = 30
    private let defaultRateLimitCooldown: TimeInterval = 60
    /// 服务端明确限流的截止时间（Retry-After）。与本地退避分离，所有触发源均遵守且联网恢复不清空。
    private var rateLimitedUntil: [UUID: Date] = [:]
    /// 测试/模拟时钟；生产为 nil。
    var currentDateProvider: (() -> Date)?
    private var refreshTasks: [UUID: Task<Void, Never>] = [:]
    private var accountGenerations: [UUID: Int] = [:]
    private var requestCount: Int = 0
    private var rotationTimerCount: Int = 0
    private var isTerminating = false
    private var observers: [NSObjectProtocol] = []
    /// 仅缓存必要的显示字段，不缓存 token。刷新或账号变化时失效。
    private var codexAuthSummaryCache: [UUID: CodexAuthSummary] = [:]
    private var codexAuthSummaryCheckedAt: [UUID: Date] = [:]
    private var migrationFailed = false
    var blockedByMigrationFailure: Bool { migrationFailed || storageIssue != nil }

    static let defaultThreshold: Double = 20
    private let backoffInterval: TimeInterval = 15 * 60

    init(environment: AppEnvironment = .current) {
        self.env = environment
        self.defaults = environment.defaults
        self.demoMode = environment.isDemo || environment.isTest
        if environment.isTest || environment.isDemo {
            AppPaths.overrideDirectoryForTesting(environment.dataDirectory)
        }
        self.alertEngine = AlertEngine(disabled: environment.disableNotifications, defaults: environment.defaults)
        let store = AccountStore()
        self.accountStore = store
        let creds = CredentialStore.shared
        self.credentials = creds

        loadSettings()
        let loadResult = store.load()
        accounts = loadResult.accounts
        if loadResult.preservedUnknownCount > 0 {
            migrationWarning = "有 \(loadResult.preservedUnknownCount) 条无法识别的账号记录已原样保留，未删除。"
        }
        sortAccountsIfNeeded()

        if store.isBlockedForWrite || creds.isBlockedForWrite {
            storageIssue = store.isBlockedForWrite ? .accounts : .credentials
        } else if environment.isTest {
            accountsNeedingKey = []
        } else if environment.isDemo {
            seedDemoDataIfNeeded()
        } else {
            performUpgradeIfNeeded(store: store)
            if !environment.skipLocalImport, !blockedByMigrationFailure {
                seedLocalAccountsIfNeeded()
                refreshAccountsNeedingKey()
            }
        }
        recomputeMenuBarState()
        restartTimer()
        installObservers()
        if !demoMode && !environment.isTest && !environment.disableNetwork && !environment.skipLocalImport && !blockedByMigrationFailure {
            Task { @MainActor [weak self] in
                await self?.bootstrap()
            }
        } else if environment.isDemo {
            seedDemoBalancesIfNeeded()
        }
    }

    /// 默认只重新读取，只有来自确认对话框的调用才允许尝试重建。
    func repairStorage(_ issue: StorageIssue, rebuild: Bool = false) {
        guard storageIssue == issue else { return }
        recoveryHint = nil
        let success: Bool
        switch issue {
        case .accounts:
            if rebuild && !accountStore.recoverWithValidAccounts([]) {
                success = false
            } else {
                let loaded = accountStore.load()
                success = loaded.rawData != nil && !accountStore.isBlockedForWrite
                if success {
                    accounts = loaded.accounts
                    sortAccountsIfNeeded()
                    migrationWarning = loaded.preservedUnknownCount == 0 ? nil :
                        "有 \(loaded.preservedUnknownCount) 条无法识别的账号记录已原样保留。"
                }
            }
        case .credentials:
            success = rebuild ? credentials.recoverCorruptedStore() : credentials.reloadAfterRepair()
        }
        guard success else {
            recoveryHint = "未能完成恢复。请检查文件权限或还原备份，再重新读取。"
            return
        }
        storageIssue = credentials.isBlockedForWrite ? .credentials : nil
        guard !blockedByMigrationFailure else { return }
        if !env.isTest && !env.isDemo {
            performUpgradeIfNeeded(store: accountStore)
            guard !blockedByMigrationFailure else { return }
        }
        refreshAccountsNeedingKey()
        recomputeMenuBarState()
        restartTimer()
        migrationNotice = rebuild ? "已备份旧文件并重建\(issue.rawValue)。" : "已重新读取\(issue.rawValue)。"
    }

    // MARK: - 启动与升级

    private func bootstrap() async {
        await refreshGeminiAvailability()
        seedLocalGeminiIfNeeded()
        await refreshAll(source: .automatic)
    }

    private func performUpgradeIfNeeded(store: AccountStore) {
        let version = defaults.integer(forKey: "quotaMigrationVersion")
        if version < 3 {
            let backup = store.backupBeforeMigration(defaults: defaults,
                                                     credentialFiles: [AppPaths.file("credentials.json"),
                                                                       AppPaths.file("credentials.vault.json")])
            guard backup != nil else {
                migrationWarning = "升级前备份失败，已保留原数据，未写入新格式。"
                migrationFailed = true
                return
            }
            DebugLog.write(.migrationBackupCreated)
            // 旧设置优先：只有从未写过新键时才从旧版设置映射。
            if defaults.object(forKey: "menuBarMode") == nil {
                let oldRotate = defaults.integer(forKey: "menuBarRotateSeconds")
                if defaults.object(forKey: "menuBarRotateSeconds") != nil, oldRotate > 0 {
                    menuBarMode = .carousel
                    menuBarCarouselSeconds = oldRotate
                } else if let pinned = defaults.string(forKey: "menuBarPinnedProvider"), !pinned.isEmpty {
                    menuBarMode = .fixed
                    if let first = accounts.first(where: { $0.provider.rawValue == pinned }) {
                        menuBarFixedAccountID = first.id
                    }
                }
                if defaults.object(forKey: "menuBarShowsBalance") != nil {
                    menuBarShowsBalance = defaults.bool(forKey: "menuBarShowsBalance")
                }
            }
            let oldDefault = defaults.double(forKey: "defaultAlertThreshold")
            if oldDefault > 0, defaults.object(forKey: "quotaDefaultThresholdMigrated") == nil {
                defaults.set(oldDefault, forKey: "quotaDefaultThresholdMigrated")
            }
            for index in accounts.indices where accounts[index].provider == .deepseek {
                if accounts[index].credentialKindRaw == nil { accounts[index].credentialKind = .apiKey }
                if case .found = credentials.lookup(for: accounts[index].id) { continue }
                accountsNeedingKey.insert(accounts[index].id)
            }
            if let savedOrder = defaults.array(forKey: "providerOrder") as? [String] {
                let parsed = savedOrder.compactMap(Provider.init(rawValue:))
                if Set(parsed) == Set(Provider.allCases) { providerOrder = parsed }
            }
            if !accounts.isEmpty {
                guard accountStore.save(accounts) else {
                    migrationWarning = "账号迁移写入校验失败，已保留备份，未标记完成。"
                    DebugLog.write(.migrationWriteFailed)
                    migrationFailed = true
                    return
                }
            }
            // 先保存并验证新键，确认回读一致后再写迁移标志。
            persistSettings()
            guard defaults.string(forKey: "menuBarMode") == menuBarMode.rawValue,
                  defaults.string(forKey: "menuBarFixedAccountID") == (menuBarFixedAccountID?.uuidString ?? ""),
                  defaults.integer(forKey: "menuBarCarouselSeconds") == menuBarCarouselSeconds else {
                migrationWarning = "偏好迁移写入校验失败，已保留备份，未标记完成。"
                migrationFailed = true
                return
            }
            defaults.set(3, forKey: "quotaMigrationVersion")
            DebugLog.write(.migrationCompleted)
            if !defaults.bool(forKey: "quotaRenameNoticeShown") {
                migrationNotice = "Token查询 已更名为 Quota，账号和设置已保留"
                defaults.set(true, forKey: "quotaRenameNoticeShown")
            }
        } else if defaults.object(forKey: "menuBarMode") == nil {
            // 已运行 3.0 且迁移标志已写、新偏好缺失的用户：补齐一次默认，不覆盖主动选择。
            let oldRotate = defaults.integer(forKey: "menuBarRotateSeconds")
            if defaults.object(forKey: "menuBarRotateSeconds") != nil, oldRotate > 0 {
                menuBarMode = .carousel
                menuBarCarouselSeconds = oldRotate
            } else if let pinned = defaults.string(forKey: "menuBarPinnedProvider"), !pinned.isEmpty {
                menuBarMode = .fixed
                if let first = accounts.first(where: { $0.provider.rawValue == pinned }) {
                    menuBarFixedAccountID = first.id
                }
            }
            persistSettings()
        }
    }

    /// 测试专用：在当前隔离环境执行升级迁移。
    func runMigrationForTesting() { performUpgradeIfNeeded(store: accountStore) }

    private func seedLocalAccountsIfNeeded() {
        if !defaults.bool(forKey: "grokAutoSeedDone") {
            defaults.set(true, forKey: "grokAutoSeedDone")
            if !accounts.contains(where: { $0.provider == .grok }), GrokAuthStore.hasDefaultCredential {
                var account = APIAccount(name: "Grok（本机）", provider: .grok, alertThreshold: Self.defaultThreshold)
                account.credentialKind = .authFile
                account.sortOrder = nextSortOrder()
                accounts.append(account)
                accountStore.save(accounts)
            }
        }
        if !defaults.bool(forKey: "codexAutoSeedDone") {
            defaults.set(true, forKey: "codexAutoSeedDone")
            if !accounts.contains(where: { $0.provider == .codex }), CodexAuthStore.hasDefaultCredential {
                var account = APIAccount(name: "Codex（本机）", provider: .codex, alertThreshold: Self.defaultThreshold)
                account.credentialKind = .authFile
                account.sortOrder = nextSortOrder()
                accounts.append(account)
                accountStore.save(accounts)
            }
        }
    }

    private func seedLocalGeminiIfNeeded() {
        guard !defaults.bool(forKey: "geminiAutoSeedDone") else { return }
        guard !accounts.contains(where: { $0.provider == .gemini }) else {
            defaults.set(true, forKey: "geminiAutoSeedDone")
            return
        }
        guard geminiAvailable else { return }
        defaults.set(true, forKey: "geminiAutoSeedDone")
        let account = APIAccount(name: "Gemini Pro", provider: .gemini, alertThreshold: Self.defaultThreshold)
        accounts.append(account)
        accountStore.save(accounts)
    }

    func refreshGeminiAvailability() async {
        guard !env.isDemo && !env.isTest && !env.disableNetwork && !blockedByMigrationFailure else {
            geminiAvailable = false
            return
        }
        let available = await Task.detached(priority: .utility) {
            GeminiOAuth.hasCredentials || AntigravityProbe.isRunning
        }.value
        if geminiAvailable != available { geminiAvailable = available }
    }

    // MARK: - 演示数据（M0/M1 预览用，绝不读取真实账号或网络）

    private func seedDemoDataIfNeeded() {
        let variant = demoVariant()
        if variant == "empty" { return }
        guard accounts.isEmpty else { return }
        func add(_ name: String, _ provider: Provider, _ short: String) -> APIAccount {
            var account = APIAccount(name: name, provider: provider, alertThreshold: 20)
            account.shortName = short
            account.sortOrder = nextSortOrder()
            if provider == .deepseek { account.credentialKind = .apiKey; account.keySuffix = "DEMO" }
            accounts.append(account)
            return account
        }
        if variant == "one" {
            _ = add("Codex 主力", .codex, "CX")
            _ = accountStore.save(accounts)
            return
        }
        if variant == "three" {
            _ = add("Codex 主力", .codex, "CX")
            _ = add("Gemini Pro", .gemini, "GP")
            _ = add("Grok 本机", .grok, "GR")
            _ = accountStore.save(accounts)
            return
        }
        _ = add("Codex 主力", .codex, "CX")
        _ = add("Gemini Pro", .gemini, "GP")
        _ = add("Grok 本机", .grok, "GR")
        _ = add("DeepSeek API", .deepseek, "DS")
        if variant == "multi" {
            _ = add("Codex 备用账号（公司）", .codex, "C2")
            _ = add("DeepSeek 海外 USD", .deepseek, "DS2")
        }
        _ = accountStore.save(accounts)
    }

    private func seedDemoBalancesIfNeeded() {
        let now = Date()
        let variant = demoVariant()
        for (index, account) in accounts.enumerated() where balances[account.id] == nil {
            if variant == "states" {
                switch index {
                case 0:
                    var b = demoBalance(account, windows: [(0, 5 * 3600, now.addingTimeInterval(3_600)), (100, 7 * 86400, now.addingTimeInterval(4 * 86400))], plan: "plus")
                    b.isLimitReached = true
                    balances[account.id] = b
                case 1:
                    var b = AccountBalance(accountID: account.id, updatedAt: now, successAt: now.addingTimeInterval(-1800), remainingPercent: 45)
                    b.errorMessage = "离线"
                    balances[account.id] = b
                case 2:
                    var b = AccountBalance(accountID: account.id, updatedAt: now, successAt: now.addingTimeInterval(-600), remainingPercent: 82)
                    b.errorMessage = "请求超时"
                    balances[account.id] = b
                default:
                    var b = AccountBalance(accountID: account.id, updatedAt: now, successAt: now.addingTimeInterval(-300))
                    b.errorMessage = "API Key 无效或已失效"
                    balances[account.id] = b
                }
                continue
            }
            if variant == "multi" && index >= 4 {
                if account.provider == .codex {
                    balances[account.id] = demoBalance(account, windows: [(4, 5 * 3600, now.addingTimeInterval(2_000)), (30, 7 * 86400, now.addingTimeInterval(2 * 86400))], plan: "plus")
                } else {
                    var balance = AccountBalance(accountID: account.id, updatedAt: now, successAt: now)
                    balance.deepSeek = DeepSeekBalancePayload(isAvailable: true, balanceInfos: [
                        DeepSeekBalanceInfo(currency: "USD", totalBalance: Decimal(string: "1.20")!, grantedBalance: Decimal(string: "0.20")!, toppedUpBalance: Decimal(string: "1.00")!)
                    ])
                    balances[account.id] = balance
                }
                continue
            }
            switch account.provider {
            case .codex:
                balances[account.id] = demoBalance(account, windows: [(18, 5 * 3600, now.addingTimeInterval(5_000)), (63, 7 * 86400, now.addingTimeInterval(3 * 86400))], plan: "plus")
            case .gemini:
                balances[account.id] = demoBalance(account, windows: [(82, 5 * 3600, now.addingTimeInterval(11_000)), (54, 7 * 86400, now.addingTimeInterval(4 * 86400))], plan: "pro")
            case .grok:
                balances[account.id] = demoBalance(account, windows: [(71, 7 * 86400, now.addingTimeInterval(5 * 86400))], plan: "supergrok")
            case .deepseek:
                var balance = AccountBalance(accountID: account.id, updatedAt: now, successAt: now)
                balance.deepSeek = DeepSeekBalancePayload(isAvailable: true, balanceInfos: [
                    DeepSeekBalanceInfo(currency: "CNY", totalBalance: Decimal(string: "86.52")!, grantedBalance: Decimal(string: "6.52")!, toppedUpBalance: Decimal(string: "80.00")!)
                ])
                balances[account.id] = balance
            }
        }
    }

    private func demoBalance(_ account: APIAccount, windows: [(Double, Double, Date)], plan: String) -> AccountBalance {
        let now = Date()
        var balance = AccountBalance(accountID: account.id, updatedAt: now, successAt: now)
        balance.remainingPercent = windows.map(\.0).min()
        switch account.provider {
        case .codex:
            let primary = CodexRateWindow(usedPercent: 100 - windows[0].0, windowSeconds: windows[0].1, resetsAt: windows[0].2)
            let secondary = CodexRateWindow(usedPercent: 100 - windows[1].0, windowSeconds: windows[1].1, resetsAt: windows[1].2)
            balance.codexUsage = CodexUsage(planType: plan, primary: primary, secondary: secondary, credits: nil, limitReached: false, fetchedAt: now)
        case .gemini:
            let primary = GeminiRateWindow(usedPercent: 100 - windows[0].0, windowSeconds: windows[0].1, windowRaw: "5h", resetsAt: windows[0].2)
            let secondary = GeminiRateWindow(usedPercent: 100 - windows[1].0, windowSeconds: windows[1].1, windowRaw: "weekly", resetsAt: windows[1].2)
            balance.geminiUsage = GeminiProUsage(primary: primary, secondary: secondary, limitReached: false, fetchedAt: now)
        case .grok:
            let window = GrokRateWindow(usedPercent: 100 - windows[0].0, windowSeconds: windows[0].1, startsAt: nil, resetsAt: windows[0].2)
            balance.grokUsage = GrokUsage(windows: [window], products: [GrokProductUsage(id: 1, usedPercent: 10), GrokProductUsage(id: 2, usedPercent: 25)], limitReached: false, fetchedAt: now)
        case .deepseek:
            break
        }
        return balance
    }

    // MARK: - 设置持久化

    private func now() -> Date { currentDateProvider?() ?? Date() }

    private func loadSettings() {
        if let raw = defaults.string(forKey: "menuBarMode"), let mode = MenuBarMode(rawValue: raw) { menuBarMode = mode }
        if let raw = defaults.string(forKey: "minimalStyle"), let style = MinimalStyle(rawValue: raw) { minimalStyle = style }
        let carousel = defaults.integer(forKey: "menuBarCarouselSeconds")
        if carousel > 0 { menuBarCarouselSeconds = carousel }
        if let ids = defaults.stringArray(forKey: "menuBarSideBySideIDs") { menuBarSideBySideIDs = ids.compactMap(UUID.init(uuidString:)) }
        if let id = defaults.string(forKey: "menuBarFixedAccountID") { menuBarFixedAccountID = UUID(uuidString: id) }
        if defaults.object(forKey: "menuBarShowsBalance") != nil { menuBarShowsBalance = defaults.bool(forKey: "menuBarShowsBalance") }
        if let raw = defaults.string(forKey: "appearance"), let value = AppearanceMode(rawValue: raw) { appearance = value }
        if let raw = defaults.array(forKey: "providerOrder") as? [String] {
            let parsed = raw.compactMap(Provider.init(rawValue:))
            if Set(parsed) == Set(Provider.allCases) { providerOrder = parsed }
        }
        let interval = defaults.integer(forKey: "refreshIntervalMinutes")
        if interval > 0 { refreshIntervalMinutes = interval }
        if defaults.object(forKey: "alertCooldownEnabled") != nil { alertCooldownEnabled = defaults.bool(forKey: "alertCooldownEnabled") }
        if defaults.object(forKey: "launchAtLogin") != nil { launchAtLogin = defaults.bool(forKey: "launchAtLogin") }
    }

    func persistSettings() {
        defaults.set(menuBarMode.rawValue, forKey: "menuBarMode")
        defaults.set(minimalStyle.rawValue, forKey: "minimalStyle")
        defaults.set(menuBarCarouselSeconds, forKey: "menuBarCarouselSeconds")
        defaults.set(menuBarSideBySideIDs.map(\.uuidString), forKey: "menuBarSideBySideIDs")
        defaults.set(menuBarFixedAccountID?.uuidString ?? "", forKey: "menuBarFixedAccountID")
        defaults.set(menuBarShowsBalance, forKey: "menuBarShowsBalance")
        defaults.set(appearance.rawValue, forKey: "appearance")
        defaults.set(providerOrder.map(\.rawValue), forKey: "providerOrder")
        defaults.set(refreshIntervalMinutes, forKey: "refreshIntervalMinutes")
        defaults.set(alertCooldownEnabled, forKey: "alertCooldownEnabled")
        defaults.set(launchAtLogin, forKey: "launchAtLogin")
        restartTimer()
        recomputeMenuBarState()
    }

    func setMenuBarMode(_ mode: MenuBarMode) {
        menuBarMode = mode
        persistSettings()
    }

    // MARK: - 定时刷新

    /// 按最近到期时间调度下一次自动刷新，避免固定周期错过刚过期的账号。
    var hasRefreshTimer: Bool { refreshTimer?.isValid == true }

    func restartTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        guard !env.isTest, !env.isDemo, !blockedByMigrationFailure,
              !env.disableNetwork, !isTerminating, isOnline, !enabledAccounts.isEmpty else { return }
        let period = TimeInterval(max(60, refreshIntervalMinutes * 60))
        let delay = nextRefreshDelay(period: period)
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                await self.refreshAll(source: .automatic)
                self.restartTimer()
            }
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func nextRefreshDelay(period: TimeInterval) -> TimeInterval {
        let now = now()
        var earliest = now.addingTimeInterval(period)
        for account in accounts where account.isEnabled {
            if let until = rateLimitedUntil[account.id], until > now {
                earliest = min(earliest, until)
                continue
            }
            if let until = backoffUntil[account.id], until > now {
                earliest = min(earliest, until)
                continue
            }
            if inFlightGenerations[account.id] == accountGenerations[account.id, default: 0],
               let attempted = lastAttemptAt[account.id] {
                earliest = min(earliest, attempted.addingTimeInterval(period))
            } else if balances[account.id]?.errorMessage != nil {
                earliest = now
            } else if let successAt = balances[account.id]?.successAt {
                // 按成功完成时间或上次尝试时间中较晚者判定到期，避免刚失败就立刻重试。
                let anchor = max(successAt, lastAttemptAt[account.id] ?? .distantPast)
                earliest = min(earliest, anchor.addingTimeInterval(period))
            } else if let attempted = lastAttemptAt[account.id] {
                earliest = min(earliest, attempted.addingTimeInterval(max(period, minimumTemporaryBackoff)))
            } else {
                earliest = now
            }
        }
        return max(0.5, earliest.timeIntervalSince(now))
    }

    /// 轮播定时器只在轮播模式且候选数大于一时存在。
    func restartRotationTimer() {
        rotationTimer?.invalidate()
        rotationTimer = nil
        rotationTimerCount = 0
        menuBarRotation = 0
        guard menuBarMode == .carousel, !env.isTest else { return }
        let candidates = menuBarCandidates
        guard candidates.count > 1 else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(3, menuBarCarouselSeconds)), repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let count = self.menuBarCandidates.count
                guard count > 1 else { self.restartRotationTimer(); return }
                self.menuBarRotation = (self.menuBarRotation + 1) % count
            }
        }
        rotationTimer = timer
        rotationTimerCount = 1
        RunLoop.main.add(timer, forMode: .common)
    }

    var activeRotationTimerCount: Int { rotationTimerCount }

    private func installObservers() {
        guard !env.isTest, !env.isDemo else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleBecameActive() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAll(source: .wake) }
        })
        let path = NSNotification.Name("NSProcessInfoPowerStateDidChange")
        observers.append(center.addObserver(forName: path, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handlePowerStateChange() }
        })
        // 网络恢复：NWPathMonitor 在主线程之外回报，避免为它增加常驻 timer。
        NetworkMonitor.shared.start { [weak self] online in
            Task { @MainActor in self?.setOnline(online) }
        }
    }

    private func handleBecameActive() {
        if env.isDemo || env.isTest { return }
        refreshIfDue()
    }

    private func handlePowerStateChange() {
        if env.isDemo || env.isTest { return }
        // 低电量模式只影响轮播动画；请求调度不因此改变，避免把低电量误判成离线。
    }

    func setOnline(_ online: Bool) {
        guard isOnline != online else { return }
        isOnline = online
        if online {
            backoffUntil.removeAll() // 服务端限流截止时间是全局约束，联网恢复不清空
            restartTimer()
            Task { @MainActor [weak self] in await self?.refreshAll(source: .automatic) }
        } else {
            refreshTimer?.invalidate()
            refreshTimer = nil
        }
    }

    private func refreshIfDue() {
        let now = now()
        let due = accounts.contains { account in
            guard account.isEnabled else { return false }
            guard let balance = balances[account.id], let successAt = balance.successAt else { return true }
            return now.timeIntervalSince(successAt) >= TimeInterval(refreshIntervalMinutes * 60)
        }
        if due, isOnline { Task { @MainActor in await refreshAll(source: .automatic) } }
    }

    // MARK: - 刷新调度

    func refreshAll(source: RefreshSource = .automatic) async {
        guard !blockedByMigrationFailure else { return }
        if env.disableNetwork && testOutcomeProvider == nil { return }
        guard !env.isTest || source == .manual || testOutcomeProvider != nil else { return }
        guard isOnline || source == .manual else { return }
        let eligible = accounts.filter { $0.isEnabled }
        guard !eligible.isEmpty else { return }
        if source == .automatic || source == .wake {
            let now = now()
            let due = eligible.filter { account in
                if let until = rateLimitedUntil[account.id], until > now { return false }
                if source == .automatic, let until = backoffUntil[account.id], until > now { return false }
                guard let balance = balances[account.id], balance.errorMessage == nil,
                      let successAt = balance.successAt else { return true }
                return now.timeIntervalSince(successAt) >= TimeInterval(refreshIntervalMinutes * 60)
            }
            guard !due.isEmpty else { return }
            isRefreshing = true
            defer { isRefreshing = false }
            await withTaskGroup(of: Void.self) { group in
                for account in due {
                    group.addTask { @MainActor [weak self] in
                        await self?.refresh(account, source: source)
                    }
                }
            }
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        await withTaskGroup(of: Void.self) { group in
            for account in eligible {
                group.addTask { @MainActor [weak self] in
                    await self?.refresh(account, source: source)
                }
            }
        }
    }

    /// 单个账号刷新。同一账号并发只发一次；手动/唤醒绕过本地退避，遵守服务器限流。
    @discardableResult
    func refresh(_ account: APIAccount, source: RefreshSource = .manual) async -> Bool {
        guard !blockedByMigrationFailure, account.isEnabled else { return false }
        if env.disableNetwork && testOutcomeProvider == nil { return false }
        if env.isTest && !demoMode && testOutcomeProvider == nil { return false }
        guard let current = accounts.first(where: { $0.id == account.id }), current.isEnabled else { return false }
        if !isOnline && source == .automatic { return false }
        let now = now()
        if let until = rateLimitedUntil[current.id], until > now { return false }
        if source == .automatic, let until = backoffUntil[current.id], until > now { return false }
        let generation = accountGenerations[current.id, default: 0]
        if inFlightGenerations[current.id] == generation { return false }

        lastAttemptAt[current.id] = now
        inFlightGenerations[current.id] = generation
        refreshingAccountIDs.insert(current.id)
        defer {
            // 只清理本次代数；若已换 Key 且新请求在途，不误删新请求的状态。
            if inFlightGenerations[current.id] == generation {
                inFlightGenerations[current.id] = nil
                refreshingAccountIDs.remove(current.id)
            }
            refreshTasks[current.id] = nil
        }
        let outcome: RefreshOutcome
        if env.isDemo {
            outcome = demoOutcome(for: current)
            try? await Task.sleep(for: .milliseconds(150))
        } else if let provider = testOutcomeProvider {
            outcome = await provider(current)
        } else {
            outcome = await fetchOutcome(for: current)
        }

        // 停用、删除或改 Key 后丢弃旧响应。
        guard accounts.contains(where: { $0.id == current.id && $0.isEnabled }),
              accountGenerations[current.id, default: 0] == generation else { return false }
        requestCount += 1
        apply(outcome, for: current)
        if !env.isTest, !env.isDemo { restartTimer() }
        return outcome.isSuccess
    }

    private func demoVariant() -> String {
        ProcessInfo.processInfo.environment["QUOTA_DEMO_VARIANT"]
            ?? (Bundle.main.object(forInfoDictionaryKey: "QuotaDemoVariant") as? String)
            ?? ""
    }

    private func demoOutcome(for account: APIAccount) -> RefreshOutcome {
        guard let balance = balances[account.id] else { return .failure(message: "演示数据缺失") }
        if account.provider == .deepseek, let payload = balance.deepSeek { return .deepSeek(payload) }
        return .percent(remaining: balance.remainingPercent,
                        limitReached: balance.isLimitReached,
                        grok: balance.grokUsage, codex: balance.codexUsage, gemini: balance.geminiUsage)
    }

    private func fetchOutcome(for account: APIAccount) async -> RefreshOutcome {
        // 演示/测试绝不进入真实服务层；即使外部调用 refresh 也只返回模拟结果。
        if env.isDemo || env.isTest || env.disableNetwork {
            if let provider = testOutcomeProvider { return await provider(account) }
            return .failure(message: "模拟模式已阻止真实请求")
        }
        switch account.provider {
        case .deepseek:
            guard case .found(let key) = credentials.lookup(for: account.id), !key.isEmpty else {
                return .failure(message: "未设置 API Key", suggestion: "请在账号设置里填写 DeepSeek 官方 API Key。", requiresCredentialEdit: true)
            }
            do {
                let payload = try await DeepSeekBalanceService.shared.fetch(apiKey: key)
                return .deepSeek(payload)
            } catch let error as DeepSeekError {
                return .failure(message: error.errorDescription ?? "读取失败",
                                suggestion: error.suggestion,
                                temporary: error.isTemporary,
                                retryAfter: error.retryAfter,
                                requiresCredentialEdit: error.requiresCredentialEdit,
                                offline: error == .offline)
            } catch {
                return .failure(message: "读取失败", temporary: true)
            }
        case .grok:
            let credential: GrokCredential
            switch account.credentialKind {
            case .authFile:
                credential = .authFile(account.resolvedAuthURL)
            case .pastedToken, .apiKey:
                guard case .found(let token) = credentials.lookup(for: account.id), !token.isEmpty else {
                    return .failure(message: "未设置 access_token", suggestion: "请重新填写凭据。", requiresCredentialEdit: true)
                }
                credential = .token(token)
            }
            do {
                let usage = try await GrokUsageService.shared.fetch(credential: credential)
                return .percent(remaining: usage.lowestRemaining, limitReached: usage.limitReached, grok: usage)
            } catch let error as GrokError {
                let temporary: Bool
                switch error {
                case .notInstalled, .notLoggedIn, .authFileMissing, .tokenExpired: temporary = true
                default: temporary = false
                }
                return .failure(message: error.errorDescription ?? "读取失败", suggestion: error.suggestion, temporary: temporary)
            } catch {
                return .failure(message: error.localizedDescription, temporary: true)
            }
        case .codex:
            let credential: CodexCredential
            switch account.credentialKind {
            case .authFile:
                credential = .authFile(account.resolvedAuthURL)
            case .pastedToken, .apiKey:
                guard case .found(let token) = credentials.lookup(for: account.id), !token.isEmpty else {
                    return .failure(message: "未设置 access_token", suggestion: "请重新填写凭据。", requiresCredentialEdit: true)
                }
                credential = .token(token, accountID: account.accountIDHint)
            }
            do {
                let usage = try await CodexUsageService.shared.fetch(credential: credential)
                let windows = [usage.primary, usage.secondary].compactMap { $0 }
                return .percent(remaining: windows.map(\.remainingPercent).min(), limitReached: usage.limitReached, codex: usage)
            } catch let error as CodexUsageError {
                let temporary: Bool
                switch error {
                case .network: temporary = true
                default: temporary = false
                }
                return .failure(message: error.errorDescription ?? "读取失败", suggestion: error.suggestion, temporary: temporary)
            } catch {
                return .failure(message: error.localizedDescription, temporary: true)
            }
        case .gemini:
            do {
                let usage = try await GeminiProService.shared.fetch()
                let windows = [usage.primary, usage.secondary].compactMap { $0 }
                return .percent(remaining: windows.map(\.remainingPercent).min(), limitReached: usage.limitReached, gemini: usage)
            } catch let error as GeminiProError {
                let temporary: Bool
                switch error {
                case .notRunning, .credentials, .network: temporary = true
                default: temporary = false
                }
                return .failure(message: error.errorDescription ?? "读取失败", suggestion: error.suggestion, temporary: temporary)
            } catch {
                return .failure(message: error.localizedDescription, temporary: true)
            }
        }
    }

    private func apply(_ outcome: RefreshOutcome, for account: APIAccount) {
        switch outcome {
        case .skipped:
            return
        case .percent(let remaining, let limitReached, let grok, let codex, let gemini):
            consecutiveTemporaryFailures[account.id] = nil
            rateLimitedUntil[account.id] = nil
            var balance = balances[account.id] ?? AccountBalance(accountID: account.id)
            balance.updatedAt = now()
            balance.successAt = now()
            balance.errorMessage = nil
            balance.errorSuggestion = nil
            balance.remainingPercent = remaining
            balance.isLimitReached = limitReached
            if let grok { balance.grokUsage = grok }
            if let codex { balance.codexUsage = codex }
            if let gemini { balance.geminiUsage = gemini }
            balance.deepSeek = nil
            balances[account.id] = balance
            accountsNeedingKey.remove(account.id)
            backoffUntil[account.id] = nil
            invalidateCodexAuthSummary(account.id)
            alertEngine.evaluate(account: account, balance: balance, enabled: account.alertEnabled)
        case .deepSeek(let payload):
            var balance = balances[account.id] ?? AccountBalance(accountID: account.id)
            balance.updatedAt = now()
            balance.successAt = now()
            balance.errorMessage = nil
            balance.errorSuggestion = nil
            balance.deepSeek = payload
            balance.remainingPercent = nil
            balance.isLimitReached = false
            balances[account.id] = balance
            accountsNeedingKey.remove(account.id)
            backoffUntil[account.id] = nil
            rateLimitedUntil[account.id] = nil
            consecutiveTemporaryFailures[account.id] = nil
            alertEngine.evaluate(account: account, balance: balance, enabled: account.alertEnabled)
        case .failure(let message, let suggestion, let temporary, let retryAfter, let requiresCredentialEdit, let offline):
            var previous = balances[account.id] ?? AccountBalance(accountID: account.id)
            previous.updatedAt = now()
            previous.errorMessage = message
            previous.errorSuggestion = suggestion
            balances[account.id] = previous
            if requiresCredentialEdit { accountsNeedingKey.insert(account.id) }
            if offline { isOnline = false }
            let current = now()
            // 429（有无 Retry-After）为服务端限流，所有触发源均遵守；缺失重试头使用默认冷却。
            let isRateLimit = message == "429" || message.contains("过于频繁") || retryAfter != nil
            if isRateLimit {
                let cooldown = retryAfter.map { max($0, 1) } ?? defaultRateLimitCooldown
                rateLimitedUntil[account.id] = current.addingTimeInterval(cooldown)
                backoffUntil[account.id] = nil
            } else if temporary {
                let streak = min((consecutiveTemporaryFailures[account.id] ?? 0) + 1, 5)
                consecutiveTemporaryFailures[account.id] = streak
                let delay = minimumTemporaryBackoff * TimeInterval(streak)
                backoffUntil[account.id] = current.addingTimeInterval(delay)
            } else {
                backoffUntil[account.id] = current.addingTimeInterval(backoffInterval)
                consecutiveTemporaryFailures[account.id] = nil
            }
            if current.timeIntervalSince(lastBackoffCleanup) > 300 {
                lastBackoffCleanup = current
                backoffUntil = backoffUntil.filter { $0.value > current }
                rateLimitedUntil = rateLimitedUntil.filter { $0.value > current }
            }
            DebugLog.write(.refreshFailed)
        }
    }

    var requestCounter: Int { requestCount }

    // MARK: - 菜单栏状态

    private var menuBarCandidates: [APIAccount] {
        accounts.filter { $0.isEnabled && $0.showsInMenuBar }
    }

    func recomputeMenuBarState() {
        // 只有「轮播且候选数大于一」时允许存在定时器；其余模式立即释放。
        if menuBarMode == .carousel, menuBarCandidates.count > 1 {
            restartRotationTimer()
        } else {
            restartRotationTimer()
        }
    }

    var menuBarOrderedAccounts: [APIAccount] {
        accounts.sorted { $0.sortOrder < $1.sortOrder }
    }

    var menuBarVisibleAccounts: [APIAccount] {
        menuBarOrderedAccounts.filter { $0.isEnabled && $0.showsInMenuBar }
    }

    func menuBarAccountForDisplay() -> APIAccount? {
        let visible = menuBarVisibleAccounts
        guard !visible.isEmpty else { return nil }
        switch menuBarMode {
        case .smart:
            let ordered = QuotaEvaluator.smartOrder(visible, balances: balances)
            return ordered.first ?? visible.first
        case .fixed:
            if let id = menuBarFixedAccountID, let account = visible.first(where: { $0.id == id }) { return account }
            // 固定项删除或停用：回退智能模式，保留说明。
            return QuotaEvaluator.smartOrder(visible, balances: balances).first ?? visible.first
        case .sideBySide:
            let selected = menuBarSideBySideIDs.compactMap { id in visible.first { $0.id == id } }
            let chosen = selected.isEmpty ? Array(visible.prefix(2)) : Array(selected.prefix(4))
            return chosen.first
        case .carousel:
            return visible[menuBarRotation % visible.count]
        case .minimal:
            return QuotaEvaluator.smartOrder(visible, balances: balances).first ?? visible.first
        }
    }

    func menuBarSideBySideAccounts() -> [APIAccount] {
        let visible = menuBarVisibleAccounts
        let selected = menuBarSideBySideIDs.compactMap { id in visible.first { $0.id == id } }
        return selected.isEmpty ? Array(visible.prefix(2)) : Array(selected.prefix(4))
    }

    func status(for account: APIAccount, windowPreference: WindowPreference? = nil) -> QuotaStatus {
        QuotaEvaluator.status(account: account, balance: balances[account.id], windowPreference: windowPreference)
    }

    /// 菜单栏显示的选中窗口重置时刻；不使用所有窗口最早时间。
    func menuBarReset(for account: APIAccount) -> Date? {
        let selected = QuotaEvaluator.selectedMenuBarWindows(account: account, balance: balances[account.id])
        let now = now()
        return selected.compactMap(\.resetsAt).filter { $0 > now }.min()
    }

    func overviewWindows(for account: APIAccount) -> [QuotaWindow] {
        QuotaEvaluator.selectedWindows(account: account, balance: balances[account.id],
                                       preference: account.overviewPreference)
    }

    func overviewStatus(for account: APIAccount) -> QuotaStatus {
        status(for: account, windowPreference: account.overviewPreference)
    }

    func overviewReset(for account: APIAccount) -> Date? {
        let selected = overviewWindows(for: account)
        let now = now()
        return selected.compactMap(\.resetsAt).filter { $0 > now }.min()
    }

    /// 测试/预览注入；不用于真实运行路径。
    func setBalanceForTesting(_ balance: AccountBalance, for id: UUID) {
        balances[id] = balance
    }

    func isRequestInFlight(_ id: UUID) -> Bool { inFlightGenerations[id] != nil }
    func setOfflineForTesting(_ offline: Bool) { isOnline = !offline }
    func fetchOutcomeForTesting(_ account: APIAccount) async -> RefreshOutcome { await fetchOutcome(for: account) }

    /// 测试辅助：直接替换账号集合，不触发真实导入或网络。
    func replaceAccountsForTesting(_ newAccounts: [APIAccount]) {
        accounts = newAccounts
        for account in newAccounts { accountGenerations[account.id, default: 0] += 1 }
        _ = saveAccounts()
    }

    // MARK: - 账号管理

    private func nextSortOrder() -> Int {
        (accounts.map(\.sortOrder).max() ?? -1) + 1
    }

    private func sortAccountsIfNeeded() {
        if accounts.allSatisfy({ $0.sortOrder == 0 }), accounts.count > 1 {
            for index in accounts.indices { accounts[index].sortOrder = index }
        }
    }

    @discardableResult
    func saveAccounts() -> Bool {
        guard !blockedByMigrationFailure else { return false }
        let ok = accountStore.save(accounts)
        codexAuthSummaryCache.removeAll()
        codexAuthSummaryCheckedAt.removeAll()
        recomputeMenuBarState()
        return ok
    }

    /// 新增与编辑共用完整模型；保存成功后才按需刷新一次。返回是否落盘成功。
    @discardableResult
    func addAccount(_ account: APIAccount, apiKey: String? = nil) -> Bool {
        guard !blockedByMigrationFailure else { return false }
        var newAccount = account
        newAccount.id = UUID()
        newAccount.sortOrder = nextSortOrder()
        let accountsBefore = accounts
        let needsBefore = accountsNeedingKey
        let writeKey = apiKey.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        if let writeKey {
            newAccount.keySuffix = String(writeKey.suffix(4))
            guard credentials.setKey(writeKey, for: newAccount.id) else {
                DebugLog.write(.credentialsSaveFailed)
                return false
            }
        }
        accounts.append(newAccount)
        guard accountStore.save(accounts) else {
            accounts = accountsBefore
            accountsNeedingKey = needsBefore
            if writeKey != nil { _ = credentials.removeKey(for: newAccount.id) }
            DebugLog.write(.accountsSaveFailed)
            return false
        }
        codexAuthSummaryCache.removeAll()
        codexAuthSummaryCheckedAt.removeAll()
        restartTimer()
        recomputeMenuBarState()
        accountsNeedingKey.remove(newAccount.id)
        if !env.isTest && newAccount.isEnabled && !env.isDemo {
            Task { await refresh(newAccount, source: .manual) }
        }
        return true
    }

    @discardableResult
    func updateAccount(_ account: APIAccount, newKey: String?) -> Bool {
        guard !blockedByMigrationFailure,
              let index = accounts.firstIndex(where: { $0.id == account.id }) else { return false }
        var updated = account
        let old = accounts[index]
        let accountsBefore = accounts
        let needsBefore = accountsNeedingKey
        let balanceBefore = balances[account.id]
        let writeKey = newKey.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        let oldCredential = credentials.lookup(for: account.id).value
        let removeStoredKey = updated.provider != .deepseek && updated.credentialKind == .authFile
            && old.usesStoredKey && account.credentialKindRaw == LocalCredentialKind.authFile.rawValue
        let identityChanged = writeKey != nil || old.credentialKind != updated.credentialKind
            || old.authFilePath != updated.authFilePath || old.accountIDHint != updated.accountIDHint
            || removeStoredKey

        // 1) 先执行凭据变更；任何失败立即回滚凭据和内存状态。
        if let writeKey {
            updated.keySuffix = String(writeKey.suffix(4))
            guard credentials.setKey(writeKey, for: account.id) else {
                DebugLog.write(.credentialsSaveFailed)
                return false
            }
        } else if removeStoredKey {
            guard credentials.removeKey(for: account.id) else {
                DebugLog.write(.credentialsSaveFailed)
                return false
            }
            updated.keySuffix = ""
        } else if case .found(let saved) = credentials.lookup(for: account.id) {
            updated.keySuffix = String(saved.suffix(4))
        }
        // 2) 再保存账号列表；失败则把凭据也完整回滚，避免磁盘出现新 Key 配旧账号。
        accounts[index] = updated
        guard accountStore.save(accounts) else {
            accounts = accountsBefore
            accountsNeedingKey = needsBefore
            if writeKey != nil {
                if let oldCredential { _ = credentials.setKey(oldCredential, for: account.id) }
                else { _ = credentials.removeKey(for: account.id) }
            } else if removeStoredKey, let oldCredential {
                _ = credentials.setKey(oldCredential, for: account.id)
            }
            DebugLog.write(.accountsSaveFailed)
            return false
        }
        // 3) 保存成功后才清旧余额、递增代数并按需刷新。
        if old.isEnabled && !updated.isEnabled && !identityChanged {
            accountGenerations[account.id, default: 0] += 1
        }
        if identityChanged {
            accountGenerations[account.id, default: 0] += 1
            balances[account.id] = nil
            backoffUntil[account.id] = nil
            rateLimitedUntil[account.id] = nil
            consecutiveTemporaryFailures[account.id] = nil
            lastAttemptAt[account.id] = nil
            alertEngine.resetCooldown(for: account.id)
            invalidateCodexAuthSummary(account.id)
        }
        codexAuthSummaryCache.removeAll()
        codexAuthSummaryCheckedAt.removeAll()
        restartTimer()
        recomputeMenuBarState()
        if writeKey != nil || removeStoredKey {
            accountsNeedingKey.remove(account.id)
        }
        if !env.isTest && updated.isEnabled && !env.isDemo {
            Task { await refresh(updated, source: .manual) }
        }
        _ = balanceBefore
        return true
    }

    @discardableResult
    func deleteAccount(_ account: APIAccount) -> Bool {
        guard !blockedByMigrationFailure else { return false }
        let accountsBefore = accounts
        let needsBefore = accountsNeedingKey
        let oldCredential = credentials.lookup(for: account.id).value
        guard credentials.removeKey(for: account.id) else { return false }
        let balancesBefore = balances[account.id]
        accountGenerations[account.id, default: 0] += 1
        accounts.removeAll { $0.id == account.id }
        guard accountStore.save(accounts) else {
            accounts = accountsBefore
            accountsNeedingKey = needsBefore
            if let oldCredential { _ = credentials.setKey(oldCredential, for: account.id) }
            DebugLog.write(.accountsSaveFailed)
            return false
        }
        balances[account.id] = nil
        accountsNeedingKey.remove(account.id)
        backoffUntil[account.id] = nil
        rateLimitedUntil[account.id] = nil
        consecutiveTemporaryFailures[account.id] = nil
        lastAttemptAt[account.id] = nil
        menuBarSideBySideIDs.removeAll { $0 == account.id }
        if menuBarFixedAccountID == account.id { menuBarFixedAccountID = nil }
        codexAuthSummaryCache.removeAll()
        codexAuthSummaryCheckedAt.removeAll()
        restartTimer()
        recomputeMenuBarState()
        _ = balancesBefore
        return true
    }

    func setOverviewWindow(_ account: APIAccount, window: WindowPreference?) {
        guard !blockedByMigrationFailure,
              let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        let before = accounts
        accounts[index].overviewWindow = window
        guard accountStore.save(accounts) else { accounts = before; return }
        recomputeMenuBarState()
    }

    func pinAccountInOverview(_ account: APIAccount, pinned: Bool) {
        guard !blockedByMigrationFailure else { return }
        let before = accounts
        for index in accounts.indices where accounts[index].provider == account.provider {
            accounts[index].isPinnedInOverview = pinned && accounts[index].id == account.id
        }
        guard accountStore.save(accounts) else { accounts = before; return }
    }

    func setAccountEnabled(_ account: APIAccount, enabled: Bool) {
        guard !blockedByMigrationFailure,
              let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        let before = accounts
        accounts[index].isEnabled = enabled
        guard accountStore.save(accounts) else { accounts = before; return }
        if !enabled {
            accountGenerations[account.id, default: 0] += 1
            lastAttemptAt[account.id] = nil
        }
        restartTimer()
        recomputeMenuBarState()
    }

    func moveAccount(from source: IndexSet, to destination: Int) {
        guard !blockedByMigrationFailure else { return }
        let before = accounts
        var ordered = menuBarOrderedAccounts
        ordered.move(fromOffsets: source, toOffset: destination)
        for index in ordered.indices { ordered[index].sortOrder = index }
        accounts = ordered
        guard accountStore.save(accounts) else { accounts = before; return }
        recomputeMenuBarState()
    }

    @discardableResult
    func addLocalGrokAccount() -> APIAccount? {
        guard !blockedByMigrationFailure, !env.isDemo, !env.isTest,
              !env.disableNetwork, !env.skipLocalImport else { return nil }
        let target = GrokAuthStore.defaultAuthFileURL
        guard GrokAuthStore.hasDefaultCredential else { return nil }
        guard !accounts.contains(where: { $0.provider == .grok && $0.credentialKind == .authFile && $0.resolvedAuthURL.path == target.path }) else { return nil }
        let before = accounts
        var account = APIAccount(name: "Grok（本机）", provider: .grok, alertThreshold: Self.defaultThreshold)
        account.credentialKind = .authFile
        account.sortOrder = nextSortOrder()
        accounts.append(account)
        guard accountStore.save(accounts) else { accounts = before; return nil }
        restartTimer()
        recomputeMenuBarState()
        Task { await refresh(account, source: .manual) }
        return account
    }

    @discardableResult
    func addLocalCodexAccount() -> APIAccount? {
        guard !blockedByMigrationFailure, !env.isDemo, !env.isTest,
              !env.disableNetwork, !env.skipLocalImport else { return nil }
        let target = CodexAuthStore.defaultAuthFileURL
        guard CodexAuthStore.hasDefaultCredential else { return nil }
        guard !accounts.contains(where: { $0.provider == .codex && $0.credentialKind == .authFile && $0.resolvedAuthURL.path == target.path }) else { return nil }
        let before = accounts
        var account = APIAccount(name: "Codex（本机）", provider: .codex, alertThreshold: Self.defaultThreshold)
        account.credentialKind = .authFile
        account.sortOrder = nextSortOrder()
        accounts.append(account)
        guard accountStore.save(accounts) else { accounts = before; return nil }
        restartTimer()
        recomputeMenuBarState()
        Task { await refresh(account, source: .manual) }
        return account
    }

    @discardableResult
    func addLocalGeminiAccount() -> APIAccount? {
        guard !blockedByMigrationFailure, !env.isDemo, !env.isTest,
              !env.disableNetwork, !env.skipLocalImport, geminiAvailable else { return nil }
        guard !accounts.contains(where: { $0.provider == .gemini }) else { return nil }
        let before = accounts
        let account = APIAccount(name: "Gemini Pro", provider: .gemini, alertThreshold: Self.defaultThreshold)
        accounts.append(account)
        guard accountStore.save(accounts) else { accounts = before; return nil }
        restartTimer()
        recomputeMenuBarState()
        Task { await refresh(account, source: .manual) }
        return account
    }

    func needsKey(_ account: APIAccount) -> Bool { accountsNeedingKey.contains(account.id) }
    func lookupCredential(_ id: UUID) -> CredentialLookup { credentials.lookup(for: id) }
    func clearCredential(for id: UUID) {
        guard !blockedByMigrationFailure else { return }
        if credentials.removeKey(for: id) { accountsNeedingKey.remove(id) }
    }

    private func refreshAccountsNeedingKey() {
        var needs: Set<UUID> = []
        for account in accounts {
            if account.provider == .deepseek {
                if case .found = credentials.lookup(for: account.id) { continue }
                needs.insert(account.id)
                continue
            }
            guard !account.keySuffix.isEmpty else { continue }
            if case .found = credentials.lookup(for: account.id) { continue }
            needs.insert(account.id)
        }
        accountsNeedingKey = needs
    }

    var credentialStorageLocation: String { credentials.storageLocation }
    var credentialBindingDescription: String { credentials.bindingDescription }

    var defaultAlertThreshold: Double {
        let value = defaults.double(forKey: "defaultAlertThreshold")
        return value > 0 ? value : Self.defaultThreshold
    }

    var enabledAccounts: [APIAccount] { accounts.filter(\.isEnabled) }
    var overviewAccounts: [APIAccount] {
        menuBarOrderedAccounts.filter { $0.isEnabled && $0.showsInOverview }
    }

    func enabledAccounts(of provider: Provider) -> [APIAccount] {
        menuBarOrderedAccounts.filter { $0.provider == provider && $0.isEnabled }
    }

    func overviewAccounts(of provider: Provider) -> [APIAccount] {
        overviewAccounts.filter { $0.provider == provider }
    }

    func orderedProviders() -> [Provider] {
        providerOrder.filter { provider in overviewAccounts.contains { $0.provider == provider } }
    }

    /// 仅生产 Codex authFile 账号可生成不含 token 的显示摘要；演示/测试与非 Codex 账号一律 nil。
    /// 视图只能读取缓存，不得触发文件探测。
    func codexAuthSummary(for account: APIAccount) -> CodexAuth? {
        guard !env.isDemo && !env.isTest, account.provider == .codex,
              account.credentialKind == .authFile, account.isEnabled else { return nil }
        let now = now()
        if let cached = codexAuthSummaryCache[account.id],
           let checked = codexAuthSummaryCheckedAt[account.id],
           now.timeIntervalSince(checked) < 60 {
            return cached.asCodexAuth
        }
        let resolved = CodexAuthStore.load(from: account.resolvedAuthURL)
        if let resolved {
            codexAuthSummaryCache[account.id] = CodexAuthSummary(planType: resolved.planType, expiresAt: resolved.expiresAt)
        } else {
            codexAuthSummaryCache[account.id] = nil
        }
        codexAuthSummaryCheckedAt[account.id] = now
        return resolved
    }

    func invalidateCodexAuthSummary(_ id: UUID) {
        codexAuthSummaryCache[id] = nil
        codexAuthSummaryCheckedAt[id] = nil
    }

    /// 折叠时的代表账号：取有效余量最低的账号，并注明名称；绝不拼接不同账号窗口。
    func representativeAccount(of provider: Provider) -> APIAccount? {
        let candidates = overviewAccounts(of: provider)
        guard !candidates.isEmpty else { return nil }
        if let pinned = candidates.first(where: { $0.isPinnedInOverview }) { return pinned }
        return QuotaEvaluator.smartOrder(candidates, balances: balances, restrictToMenuBar: false, useOverviewPreference: true).first ?? candidates.first
    }
    func stop() {
        isTerminating = true
        refreshTimer?.invalidate()
        rotationTimer?.invalidate()
        refreshTimer = nil
        rotationTimer = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        observers.removeAll()
        if !env.isTest && !env.isDemo { NetworkMonitor.shared.stop() }
    }

    deinit {
        refreshTimer?.invalidate()
        rotationTimer?.invalidate()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}


/// 仅保留界面需要的凭据显示字段，不包含 access token。
struct CodexAuthSummary: Equatable {
    var planType: String?
    var expiresAt: Date?

    var asCodexAuth: CodexAuth {
        CodexAuth(accessToken: "", accountID: nil, planType: planType, expiresAt: expiresAt)
    }
}
