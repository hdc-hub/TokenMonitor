import Foundation

// MARK: - 服务商

/// Quota 支持的四个数据源。
///
/// 三家用百分比表示剩余额度，DeepSeek 用分币种金额表示余额。两者共用账号模型，
/// 但绝不把金额和百分比折算成同一种数值。
enum Provider: String, Codable, CaseIterable, Identifiable {
    case codex
    case gemini
    case grok
    case deepseek

    var id: String { rawValue }

    /// 新安装的默认展示顺序；用户可在设置中拖动修改。
    static var allCases: [Provider] { [.codex, .gemini, .grok, .deepseek] }

    var displayName: String {
        switch self {
        case .codex:    return "Codex"
        case .gemini:   return "Gemini Pro"
        case .grok:     return "Grok"
        case .deepseek: return "DeepSeek"
        }
    }

    /// 菜单栏的默认短代码。账号还可以在设置里填自己的简称。
    var menuBarPrefix: String {
        switch self {
        case .codex:    return "CX"
        case .gemini:   return "GP"
        case .grok:     return "GR"
        case .deepseek: return "DS"
        }
    }

    var credentialSummary: String {
        switch self {
        case .codex:    return "Codex 的 auth.json"
        case .gemini:   return "Antigravity 的登录凭据"
        case .grok:     return "Grok CLI 的 auth.json"
        case .deepseek: return "DeepSeek 官方 API Key"
        }
    }

    /// 是否需要用户指定一个本地 auth.json 路径（DeepSeek 走 API Key）。
    var usesAuthFile: Bool { self == .grok || self == .codex }

    var isPercentBased: Bool { self != .deepseek }

    /// 预警线单位；DeepSeek 的阈值按币种单独设置。
    var thresholdUnit: String { isPercentBased ? "%" : "金额" }

    var consoleURL: URL {
        switch self {
        case .grok:     return URL(string: "https://grok.com/?_s=usage")!
        case .codex:    return URL(string: "https://chatgpt.com/#pricing")!
        case .gemini:   return URL(string: "https://aistudio.google.com/app/usage")!
        case .deepseek: return URL(string: "https://platform.deepseek.com/top_up")!
        }
    }

    /// 套餐/类型标签，只用于总览头部的辅助信息。
    var planLabel: String {
        switch self {
        case .grok: return "SuperGrok"
        case .gemini: return "Pro"
        case .deepseek: return "API"
        case .codex: return ""
        }
    }
}

// MARK: - 本地凭据来源

enum LocalCredentialKind: String, Codable, CaseIterable, Identifiable {
    /// 读取对方 CLI 自己的 auth.json。
    case authFile
    /// 用户粘贴的 access_token，保存在本机加密文件里。
    case pastedToken
    /// DeepSeek 官方 API Key，保存在本机加密文件里。
    case apiKey

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .authFile:    return "读取 auth.json"
        case .pastedToken: return "粘贴 access_token"
        case .apiKey:      return "API Key"
        }
    }
}

// MARK: - 显示偏好

/// 一个百分比账号在菜单栏里使用哪些窗口。
///
/// 固定模式与智能模式共用这个偏好。窗口暂时缺失时保留偏好，不回退成另一个窗口。
enum WindowPreference: String, Codable, CaseIterable, Identifiable {
    case lowest
    case primary
    case secondary
    case both

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lowest:    return "最低窗口"
        case .primary:   return "短周期"
        case .secondary: return "长周期"
        case .both:      return "双窗口"
        }
    }
}

enum MenuBarMode: String, Codable, CaseIterable, Identifiable {
    case smart
    case fixed
    case sideBySide
    case carousel
    case minimal

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .smart:      return "智能"
        case .fixed:      return "固定"
        case .sideBySide: return "并排"
        case .carousel:   return "轮播"
        case .minimal:    return "极简"
        }
    }

    var explanation: String {
        switch self {
        case .smart:      return "自动选出最值得关注的一项，显示简称与数值。"
        case .fixed:      return "固定服务、账号和周期，可同时显示双窗口。"
        case .sideBySide: return "默认并排两项，最多四家；会按真实宽度提醒刘海屏空间限制。"
        case .carousel:   return "轮流显示多个账号；仅当候选超过一项时才会启动定时器。"
        case .minimal:    return "只保留一个图标或纯数字；金额保留货币符号。"
        }
    }
}

enum MinimalStyle: String, Codable, CaseIterable, Identifiable {
    case iconOnly
    case numberOnly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .iconOnly:   return "单图标"
        case .numberOnly: return "纯数字"
        }
    }
}

enum AppearanceMode: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light:  return "浅色"
        case .dark:   return "深色"
        }
    }
}

/// 菜单栏/总览使用的状态。颜色之外始终有文字或轮廓提示。
enum QuotaStatus: Equatable {
    case normal
    case warning
    case exhausted
    case unavailable
    case stale
    case error
    case unknown
    case disabled
}

// MARK: - 账号

struct APIAccount: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var provider: Provider

    /// 只保存 Key 的后四位用于界面显示，完整 Key 存在 CredentialStore。
    var keySuffix: String = ""

    /// 剩余百分比低于/等于这个值就预警（DeepSeek 用按币种阈值）。
    var alertThreshold: Double = 20

    /// 启用监控。停用后停止请求与预警，但保留显示偏好。
    var isEnabled: Bool = true
    /// 是否发送低额度通知。
    var alertEnabled: Bool = true

    /// 两个独立的显示开关：隐藏只影响对应视图，监控仍可继续。
    var showsInOverview: Bool = true
    var showsInMenuBar: Bool = true

    /// 用户自定义的菜单栏简称；空串时使用服务商短代码。
    var shortName: String = ""
    /// 账号自定义顺序，值越小越靠前。
    var sortOrder: Int = 0
    /// 总览分组中显示的周期偏好；nil 表示展示服务返回的全部窗口。
    var overviewWindow: WindowPreference? = nil
    // 旧版总览的 nil 和 lowest 都对应「全部」。
    var overviewPreference: WindowPreference {
        switch overviewWindow {
        case .primary: return .primary
        case .secondary: return .secondary
        default: return .both
        }
    }
    /// 固定显示该账号；总览每组优先展示固定账号。
    var isPinnedInOverview: Bool = false

    /// 该账号在菜单栏中使用的窗口；窗口缺失时保留偏好。
    var menuBarWindow: WindowPreference = .lowest
    var menuBarShowsReset: Bool = false
    var menuBarShowsPlan: Bool = false
    var menuBarShowsExtra: Bool = false
    var menuBarShowsCredentialExpiry: Bool = false

    /// DeepSeek 按币种的预警阈值；nil 时使用全局默认值。
    var deepSeekThresholds: [String: Double]?

    // MARK: 凭据字段（全部 Optional 以兼容旧文件）

    /// auth.json 的路径。nil 或空表示用该服务商的默认路径。
    var authFilePath: String?
    /// 凭据来源。用 String 而不是枚举，解码时不会因为未知值整条失败。
    var credentialKindRaw: String?
    /// 粘贴 token 模式下附带的账号 id（Codex 用 ChatGPT account id，非机密）。
    var accountIDHint: String?

    var credentialKind: LocalCredentialKind {
        get {
            if let raw = credentialKindRaw, let kind = LocalCredentialKind(rawValue: raw) { return kind }
            return provider == .deepseek ? .apiKey : .authFile
        }
        set { credentialKindRaw = newValue.rawValue }
    }

    var usesPastedToken: Bool { credentialKind == .pastedToken }
    /// 完整密钥是否需要从本机加密文件里读取。
    var usesStoredKey: Bool { provider == .deepseek || credentialKind == .pastedToken }

    /// 实际使用的 auth.json 路径（未指定则用该服务商的默认值）。
    var resolvedAuthURL: URL {
        guard let path = authFilePath, !path.isEmpty else {
            switch provider {
            case .grok:   return GrokAuthStore.defaultAuthFileURL
            case .codex:  return CodexAuthStore.defaultAuthFileURL
            default:      return CodexAuthStore.defaultAuthFileURL
            }
        }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    var credentialSummary: String {
        switch provider {
        case .gemini: return "Antigravity 的登录凭据"
        case .deepseek: return maskedKey
        default:
            guard provider.usesAuthFile else { return maskedKey }
            switch credentialKind {
            case .pastedToken, .apiKey:
                let suffix = keySuffix.isEmpty ? "" : "…\(keySuffix)"
                return "粘贴的 token\(suffix)"
            case .authFile:
                let fallback = provider == .grok ? "~/.grok/auth.json" : "~/.codex/auth.json"
                let path = authFilePath?.isEmpty == false ? authFilePath! : fallback
                return (path as NSString).abbreviatingWithTildeInPath
            }
        }
    }

    var maskedKey: String {
        keySuffix.isEmpty ? "未设置" : "••••••••\(keySuffix)"
    }

    /// 界面上的显示名：用户简称优先。
    var displayShortName: String {
        let trimmed = shortName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? provider.menuBarPrefix : trimmed
    }

    /// 总览折叠时用于注明是哪一个账号。
    var overviewAccountLabel: String {
        let trimmed = shortName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? name : trimmed
    }

    // MARK: 旧字段迁移

    enum CodingKeys: String, CodingKey {
        case id, name, provider, keySuffix, alertThreshold, isEnabled, alertEnabled
        case showsInOverview, showsInMenuBar, shortName, sortOrder, overviewWindow, isPinnedInOverview
        case menuBarWindow, menuBarShowsReset, menuBarShowsPlan, menuBarShowsExtra
        case menuBarShowsCredentialExpiry, deepSeekThresholds
        case authFilePath, credentialKindRaw, accountIDHint
        case legacyAuthPath = "codexAuthPath"
        case legacyCredentialKind = "codexCredentialKind"
        case legacyAccountID = "codexAccountID"
    }

    init(name: String, provider: Provider, alertThreshold: Double = 20) {
        self.name = name
        self.provider = provider
        self.alertThreshold = alertThreshold
        if provider == .deepseek { self.credentialKind = .apiKey }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "未命名"
        provider = try c.decode(Provider.self, forKey: .provider)
        keySuffix = try c.decodeIfPresent(String.self, forKey: .keySuffix) ?? ""
        alertThreshold = try c.decodeIfPresent(Double.self, forKey: .alertThreshold) ?? 20
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        alertEnabled = try c.decodeIfPresent(Bool.self, forKey: .alertEnabled) ?? true
        showsInOverview = try c.decodeIfPresent(Bool.self, forKey: .showsInOverview) ?? true
        showsInMenuBar = try c.decodeIfPresent(Bool.self, forKey: .showsInMenuBar) ?? true
        shortName = try c.decodeIfPresent(String.self, forKey: .shortName) ?? ""
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        overviewWindow = try c.decodeIfPresent(WindowPreference.self, forKey: .overviewWindow)
        isPinnedInOverview = try c.decodeIfPresent(Bool.self, forKey: .isPinnedInOverview) ?? false
        menuBarWindow = try c.decodeIfPresent(WindowPreference.self, forKey: .menuBarWindow) ?? .lowest
        menuBarShowsReset = try c.decodeIfPresent(Bool.self, forKey: .menuBarShowsReset) ?? false
        menuBarShowsPlan = try c.decodeIfPresent(Bool.self, forKey: .menuBarShowsPlan) ?? false
        menuBarShowsExtra = try c.decodeIfPresent(Bool.self, forKey: .menuBarShowsExtra) ?? false
        menuBarShowsCredentialExpiry = try c.decodeIfPresent(Bool.self, forKey: .menuBarShowsCredentialExpiry) ?? false
        deepSeekThresholds = try c.decodeIfPresent([String: Double].self, forKey: .deepSeekThresholds)

        authFilePath = try c.decodeIfPresent(String.self, forKey: .authFilePath)
            ?? c.decodeIfPresent(String.self, forKey: .legacyAuthPath)
        credentialKindRaw = try c.decodeIfPresent(String.self, forKey: .credentialKindRaw)
            ?? c.decodeIfPresent(String.self, forKey: .legacyCredentialKind)
        accountIDHint = try c.decodeIfPresent(String.self, forKey: .accountIDHint)
            ?? c.decodeIfPresent(String.self, forKey: .legacyAccountID)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(provider, forKey: .provider)
        try c.encode(keySuffix, forKey: .keySuffix)
        try c.encode(alertThreshold, forKey: .alertThreshold)
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encode(alertEnabled, forKey: .alertEnabled)
        try c.encode(showsInOverview, forKey: .showsInOverview)
        try c.encode(showsInMenuBar, forKey: .showsInMenuBar)
        try c.encode(shortName, forKey: .shortName)
        try c.encode(sortOrder, forKey: .sortOrder)
        try c.encodeIfPresent(overviewWindow, forKey: .overviewWindow)
        try c.encode(isPinnedInOverview, forKey: .isPinnedInOverview)
        try c.encode(menuBarWindow, forKey: .menuBarWindow)
        try c.encode(menuBarShowsReset, forKey: .menuBarShowsReset)
        try c.encode(menuBarShowsPlan, forKey: .menuBarShowsPlan)
        try c.encode(menuBarShowsExtra, forKey: .menuBarShowsExtra)
        try c.encode(menuBarShowsCredentialExpiry, forKey: .menuBarShowsCredentialExpiry)
        try c.encodeIfPresent(deepSeekThresholds, forKey: .deepSeekThresholds)
        try c.encodeIfPresent(authFilePath, forKey: .authFilePath)
        try c.encodeIfPresent(credentialKindRaw, forKey: .credentialKindRaw)
        try c.encodeIfPresent(accountIDHint, forKey: .accountIDHint)
    }
}

// MARK: - DeepSeek 余额

struct DeepSeekBalanceInfo: Equatable {
    var currency: String
    var totalBalance: Decimal
    var grantedBalance: Decimal
    var toppedUpBalance: Decimal
}

struct DeepSeekBalancePayload: Equatable {
    var isAvailable: Bool
    var balanceInfos: [DeepSeekBalanceInfo]

    /// 按币种查找，不换汇、不相加。
    func info(for currency: String) -> DeepSeekBalanceInfo? {
        balanceInfos.first { $0.currency.uppercased() == currency.uppercased() }
    }
}

enum DeepSeekError: LocalizedError, Equatable {
    case invalidKey
    case rateLimited(retryAfter: TimeInterval?)
    case server(Int)
    case offline
    case timeout
    case network(String)
    case decoding
    case noBalanceEntries
    case invalidNumber(String)

    var errorDescription: String? {
        switch self {
        case .invalidKey:              return "API Key 无效或已失效"
        case .rateLimited:             return "请求过于频繁，请稍后再试"
        case .server(let code):        return "DeepSeek 服务端返回 \(code)"
        case .offline:                 return "当前离线"
        case .timeout:                 return "请求超时"
        case .network:                 return "连不上 DeepSeek"
        case .decoding:                return "余额数据格式无法识别"
        case .noBalanceEntries:        return "没有返回余额条目"
        case .invalidNumber(let field): return "余额数字不合法（\(field)）"
        }
    }

    var suggestion: String {
        switch self {
        case .invalidKey: return "请到账号设置里编辑这个 DeepSeek 账号并重新填写 API Key。"
        case .rateLimited: return "已遵守服务端限流，稍后会自动重试；也可以手动刷新。"
        case .server: return "DeepSeek 服务暂时异常，已保留上次成功余额；稍后重试。"
        case .offline: return "检查网络连接。自动刷新在离线期间暂停，恢复后继续。"
        case .timeout: return "网络可能较慢。已保留上次成功余额，稍后重试。"
        case .network: return "检查网络或代理。已保留上次成功余额，稍后重试。"
        case .decoding, .noBalanceEntries, .invalidNumber:
            return "DeepSeek 返回了预期之外的内容。若持续出现，请到「关于」查看接口限制。"
        }
    }

    var retryAfter: TimeInterval? {
        if case .rateLimited(let value) = self { return value }
        return nil
    }

    var isTemporary: Bool {
        switch self {
        case .offline, .timeout, .network: return true
        case .rateLimited: return false
        default: return false
        }
    }

    var requiresCredentialEdit: Bool { self == .invalidKey }
}

// MARK: - 实时额度状态

struct AccountBalance: Equatable {
    var accountID: UUID
    /// 最后一次刷新尝试的时间（无论成功失败）。
    var updatedAt: Date = Date()
    /// 最后一次成功取到额度的时间。失败时保留旧值，界面据此标记过期。
    var successAt: Date?
    var errorMessage: String?
    var errorSuggestion: String?

    /// 剩余百分比，取所有窗口里最紧张的那个。DeepSeek 没有这个值。
    var remainingPercent: Double?
    /// 服务端明确判定额度已用完。即使还有真实剩余值也不改写它。
    var isLimitReached: Bool = false

    var grokUsage: GrokUsage?
    var codexUsage: CodexUsage?
    var geminiUsage: GeminiProUsage?
    var deepSeek: DeepSeekBalancePayload?

    var hasValue: Bool { successAt != nil }
    /// 有旧值但最近一次刷新失败。
    var isStale: Bool { errorMessage != nil && hasValue }

    /// 服务端触限时用于排序/预警的有效值；不修改界面展示的真实剩余。
    var comparableValue: Double? {
        if isLimitReached { return 0 }
        return remainingPercent
    }

    /// 统一窗口列表：按可识别时长与原始语义判定长短周期，不依赖 primary/secondary 位置。
    var quotaWindows: [QuotaWindow] {
        func inferSlot(seconds: Double?, raw: String?) -> WindowSlot {
            if let seconds, seconds > 0 {
                return seconds < 3 * 86400 ? .short : .long
            }
            if let raw, !raw.isEmpty {
                let text = raw.lowercased()
                if text.contains("week") || text.contains("month") || text.contains("7d") || text.contains("30d") { return .long }
                if text.contains("hour") || text.contains("5h") || text.contains("1h") || text.contains("minute") { return .short }
            }
            return .unknown
        }
        func makeWindow(id: String, remaining: Double, used: Double, seconds: Double,
                        resets: Date?, raw: String?, forcedUnknown: Bool = false) -> QuotaWindow {
            QuotaWindow(id: id, title: shortWindowTitle(seconds: seconds),
                        remainingPercent: remaining, usedPercent: used, resetsAt: resets,
                        windowSeconds: seconds, rawWindow: raw,
                        slot: forcedUnknown ? .unknown : inferSlot(seconds: seconds, raw: raw))
        }
        var rawWindows: [QuotaWindow] = []
        if let grokUsage {
            for (index, window) in grokUsage.windows.enumerated() {
                rawWindows.append(makeWindow(id: "grok-\(window.windowLabel)-\(index)",
                                             remaining: window.remainingPercent, used: window.usedPercent,
                                             seconds: window.windowSeconds, resets: window.resetsAt,
                                             raw: window.windowLabel, forcedUnknown: true))
            }
        } else if let codexUsage {
            if let primary = codexUsage.primary {
                rawWindows.append(makeWindow(id: "codex-primary", remaining: primary.remainingPercent,
                                             used: primary.usedPercent, seconds: primary.windowSeconds,
                                             resets: primary.resetsAt, raw: primary.windowLabel))
            }
            if let secondary = codexUsage.secondary {
                rawWindows.append(makeWindow(id: "codex-secondary", remaining: secondary.remainingPercent,
                                             used: secondary.usedPercent, seconds: secondary.windowSeconds,
                                             resets: secondary.resetsAt, raw: secondary.windowLabel))
            }
        } else if let geminiUsage {
            if let primary = geminiUsage.primary {
                rawWindows.append(makeWindow(id: "gemini-primary-\(primary.windowRaw ?? "")",
                                             remaining: primary.remainingPercent, used: primary.usedPercent,
                                             seconds: primary.windowSeconds, resets: primary.resetsAt,
                                             raw: primary.windowRaw))
            }
            if let secondary = geminiUsage.secondary {
                rawWindows.append(makeWindow(id: "gemini-secondary-\(secondary.windowRaw ?? "")",
                                             remaining: secondary.remainingPercent, used: secondary.usedPercent,
                                             seconds: secondary.windowSeconds, resets: secondary.resetsAt,
                                             raw: secondary.windowRaw))
            }
        }
        // 去重：同语义周期只保留一份，优先时长更明确者。
        var bySlot: [WindowSlot: QuotaWindow] = [:]
        for window in rawWindows where window.slot != .unknown {
            if let existing = bySlot[window.slot] {
                if (existing.windowSeconds ?? 0) <= 0, (window.windowSeconds ?? 0) > 0 {
                    bySlot[window.slot] = window
                }
            } else {
                bySlot[window.slot] = window
            }
        }
        var result: [QuotaWindow] = []
        if let short = bySlot[.short] { result.append(short) }
        if let long = bySlot[.long] { result.append(long) }
        // 无法识别周期的窗口：仅在还没有任何可识别窗口时保留，避免重复展示。
        if result.isEmpty {
            result = rawWindows
        } else {
            for window in rawWindows where window.slot == .unknown || window.slot == .only {
                if !result.contains(where: { $0.remainingPercent == window.remainingPercent && $0.windowSeconds == window.windowSeconds }) {
                    result.append(window)
                }
            }
        }
        return result
    }

    var nextReset: Date? {
        let now = Date()
        return quotaWindows.compactMap(\.resetsAt).filter { $0 > now }.min()
    }
}

// MARK: - 统一额度窗口

struct QuotaWindow: Identifiable, Equatable {
    var id: String
    var title: String
    var remainingPercent: Double?
    var usedPercent: Double?
    var resetsAt: Date?
    var windowSeconds: Double?
    var rawWindow: String?
    /// 语义周期：短周期 / 长周期 / 仅周期 / 未定，避免依赖数组下标推断窗口。
    var slot: WindowSlot = .unknown
}

enum WindowSlot: String, Equatable {
    case short
    case long
    case only
    case unknown
}

/// 窗口长度的短说法，给进度条行当标题用。
func shortWindowTitle(seconds: Double) -> String {
    guard seconds > 0 else { return "额度" }
    let hours = seconds / 3600
    if hours < 1 { return "\(Int((seconds / 60).rounded())) 分钟" }
    if hours < 24 { return "\(Int(hours.rounded())) 小时" }
    let days = hours / 24
    if days >= 6, days <= 8 { return "周" }
    if days < 10 { return "\(Int(days.rounded())) 天" }
    return "\(Int((days / 30).rounded())) 个月"
}

func planDisplayName(_ raw: String) -> String {
    switch raw.lowercased() {
    case "free":       return "免费版"
    case "plus":       return "Plus"
    case "pro":        return "Pro"
    case "team":       return "Team"
    case "business":   return "Business"
    case "enterprise": return "Enterprise"
    default:           return raw
    }
}

// MARK: - 金额格式化

enum QuotaCurrency {
    static func symbol(for currency: String) -> String {
        switch currency.uppercased() {
        case "CNY": return "¥"
        case "USD": return "$"
        case "EUR": return "€"
        case "GBP": return "£"
        case "JPY": return "JP¥"
        default: return currency.uppercased() + " "
        }
    }

    static func format(_ value: Decimal, currency: String) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        formatter.usesGroupingSeparator = true
        let number = NSDecimalNumber(decimal: value)
        let text = formatter.string(from: number) ?? "\(value)"
        return symbol(for: currency) + text
    }
}
