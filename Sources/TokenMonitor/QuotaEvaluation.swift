import Foundation
import SwiftUI
import AppKit

/// 菜单栏与总览共用的状态判定。颜色之外必须有文字或图形提示。
enum QuotaStyle {
    static func tint(for remaining: Double, threshold: Double = 20) -> Color {
        if remaining <= threshold { return .orange }
        return .accentColor
    }

    static func nsTint(for remaining: Double, threshold: Double = 20) -> NSColor {
        if remaining <= threshold { return .systemOrange }
        return .labelColor
    }
}

/// 把账号余额与阈值转成统一状态。未知、过期、错误互不混淆。
enum QuotaEvaluator {

    /// 菜单/status 口径：仅依据用户选中的周期计算状态；触限属于账号级信号。
    static func status(account: APIAccount, balance: AccountBalance?,
                       windowPreference: WindowPreference? = nil) -> QuotaStatus {
        guard account.isEnabled else { return .disabled }
        guard let balance else { return .unknown }
        if let error = balance.errorMessage, !error.isEmpty {
            return balance.hasValue ? .stale : .error
        }
        if account.provider == .deepseek {
            guard let payload = balance.deepSeek else { return .unknown }
            if !payload.isAvailable { return .unavailable }
            if payload.balanceInfos.contains(where: { $0.totalBalance <= 0 }) { return .exhausted }
            if payload.balanceInfos.contains(where: {
                $0.totalBalance <= Decimal(thresholdForDeepSeek(account: account, currency: $0.currency))
            }) { return .warning }
            return .normal
        }
        if balance.isLimitReached { return .exhausted }
        let pref = windowPreference ?? account.menuBarWindow
        guard let remaining = remaining(account: account, balance: balance, preference: pref) else { return .unknown }
        if remaining <= 0 { return .exhausted }
        if remaining <= account.alertThreshold { return .warning }
        return .normal
    }

    static func thresholdForDeepSeek(account: APIAccount, currency: String) -> Double {
        let key = currency.uppercased()
        if let value = account.deepSeekThresholds?[key] { return value }
        switch key {
        case "CNY": return 10
        case "USD": return 2
        default: return 0
        }
    }

    /// 账号在总览/菜单栏中的可比较项。金额与百分比不做跨类型比较。
    enum ComparableValue: Equatable {
        case percent(remaining: Double, threshold: Double)
        case currency(amount: Double, threshold: Double, currency: String)
        case none

        var exhausted: Bool {
            switch self {
            case .percent(let remaining, _): return remaining <= 0
            case .currency(let amount, _, _): return amount <= 0
            case .none: return false
            }
        }
    }

    /// 根据指定周期偏好解析窗口；缺失返回空，不借用其他窗口。
    static func selectedWindows(account: APIAccount, balance: AccountBalance?,
                                preference: WindowPreference) -> [QuotaWindow] {
        guard let balance else { return [] }
        let windows = balance.quotaWindows
        guard !windows.isEmpty else { return [] }
        func bySlot(_ slot: WindowSlot) -> QuotaWindow? {
            if let exact = windows.first(where: { $0.slot == slot }) { return exact }
            switch slot {
            case .short:
                return windows.first { if let s = $0.windowSeconds { return s < 3 * 86400 }; return false }
            case .long:
                return windows.first { if let s = $0.windowSeconds { return s >= 3 * 86400 }; return false }
            default:
                return nil
            }
        }
        switch preference {
        case .lowest:
            if let min = windows.min(by: { ($0.remainingPercent ?? .infinity) < ($1.remainingPercent ?? .infinity) }) {
                return [min]
            }
            return []
        case .primary:
            if let w = bySlot(.short) { return [w] }
            if windows.count == 1, windows[0].slot == .only { return [windows[0]] }
            return []
        case .secondary:
            if let w = bySlot(.long) { return [w] }
            return []
        case .both:
            let short = bySlot(.short)
            let long = bySlot(.long)
            if short == nil && long == nil, windows.count == 1, windows[0].slot == .only { return [windows[0]] }
            return [short, long].compactMap { $0 }
        }
    }

    static func selectedMenuBarWindows(account: APIAccount, balance: AccountBalance?) -> [QuotaWindow] {
        selectedWindows(account: account, balance: balance, preference: account.menuBarWindow)
    }

    /// 按指定偏好计算候选值；过期、未知返回 .none，触限为账号级信号。
    static func comparable(account: APIAccount, balance: AccountBalance?,
                           windowPreference: WindowPreference? = nil) -> ComparableValue {
        guard account.isEnabled, let balance, balance.errorMessage == nil else { return .none }
        if account.provider == .deepseek {
            guard let payload = balance.deepSeek, payload.isAvailable, let info = primaryDeepSeekInfo(payload: payload, account: account) else { return .none }
            let threshold = thresholdForDeepSeek(account: account, currency: info.currency)
            let amount = NSDecimalNumber(decimal: info.totalBalance).doubleValue
            return .currency(amount: amount, threshold: threshold, currency: info.currency)
        }
        if balance.isLimitReached { return .percent(remaining: 0, threshold: account.alertThreshold) }
        let pref = windowPreference ?? account.menuBarWindow
        guard let value = remaining(account: account, balance: balance, preference: pref) else { return .none }
        return .percent(remaining: value, threshold: account.alertThreshold)
    }

    private static func remaining(account: APIAccount, balance: AccountBalance, preference: WindowPreference) -> Double? {
        // 仅兼容没有结构化周期的旧数据，缺少指定周期时不能借用其他周期。
        guard !balance.quotaWindows.isEmpty else { return balance.comparableValue }
        return selectedWindows(account: account, balance: balance, preference: preference)
            .compactMap(\.remainingPercent).min()
    }

    static func isAlerting(_ value: ComparableValue) -> Bool {
        switch value {
        case .percent(let remaining, let threshold): return remaining <= threshold
        case .currency(let amount, let threshold, _): return threshold > 0 ? amount <= threshold : amount <= 0
        case .none: return false
        }
    }

    static func isExhausted(_ value: ComparableValue) -> Bool {
        switch value {
        case .percent(let remaining, _): return remaining <= 0
        case .currency(let amount, _, _): return amount <= 0
        case .none: return false
        }
    }

    /// 多币种账号在菜单栏/排序中选一项：优先已耗尽/达阈值的币种，再按剩余值÷阈值；
    /// 否则保持接口返回的固定顺序。绝不把不同币种相加或换汇。
    static func primaryDeepSeekInfo(payload: DeepSeekBalancePayload, account: APIAccount) -> DeepSeekBalanceInfo? {
        let available = payload.balanceInfos
        guard !available.isEmpty else { return nil }
        if let exhausted = available.first(where: { $0.totalBalance <= 0 }) { return exhausted }
        let alerting = available.filter { info in
            let threshold = thresholdForDeepSeek(account: account, currency: info.currency)
            return threshold > 0 && info.totalBalance <= Decimal(threshold)
        }
        if !alerting.isEmpty {
            return alerting.min { a, b in
                let at = max(thresholdForDeepSeek(account: account, currency: a.currency), 0.000001)
                let bt = max(thresholdForDeepSeek(account: account, currency: b.currency), 0.000001)
                let ar = NSDecimalNumber(decimal: a.totalBalance).doubleValue / at
                let br = NSDecimalNumber(decimal: b.totalBalance).doubleValue / bt
                return ar < br
            }
        }
        return available.first
    }

    /// 优先耗尽、预警，再按正常百分比升序和正常金额原序。全部失效时保留原序兜底。
    static func smartOrder(_ accounts: [APIAccount], balances: [UUID: AccountBalance],
                           restrictToMenuBar: Bool = true,
                           windowPreference: WindowPreference? = nil,
                           useOverviewPreference: Bool = false) -> [APIAccount] {
        let candidates = accounts.enumerated().filter { item in
            item.element.isEnabled && (!restrictToMenuBar || item.element.showsInMenuBar)
        }
        let annotated = candidates.map { index, account -> (APIAccount, ComparableValue, Int) in
            let pref: WindowPreference? = useOverviewPreference ? account.overviewPreference : windowPreference
            return (account, comparable(account: account, balance: balances[account.id], windowPreference: pref), index)
        }
        let valid = annotated.filter { item in
            if case .none = item.1 { return false }
            return true
        }
        let source = valid.isEmpty ? annotated : valid
        func sortKey(_ value: ComparableValue, _ order: Int) -> (Int, Double, Int) {
            if isExhausted(value) { return (0, 0, order) }
            if isAlerting(value) { return (1, ratio(value), order) }
            if case .percent(let remaining, _) = value { return (2, remaining, order) }
            return (3, 0, order)
        }
        return source.sorted { a, b in sortKey(a.1, a.2) < sortKey(b.1, b.2) }.map(\.0)
    }

    private static func ratio(_ value: ComparableValue) -> Double {
        switch value {
        case .percent(let remaining, let threshold):
            return threshold > 0 ? remaining / threshold : 0
        case .currency(let amount, let threshold, _):
            return threshold > 0 ? amount / threshold : 0
        case .none:
            return .infinity
        }
    }
}

/// 额度格式与重置时间格式化。所有时间以本地时区显示；详情给出完整日期和时区。
enum QuotaFormat {
    static func remainingText(from now: Date, to date: Date) -> String {
        let seconds = max(0, date.timeIntervalSince(now))
        let days = Int(seconds) / 86400
        let hours = (Int(seconds) % 86400) / 3600
        let minutes = (Int(seconds) % 3600) / 60
        if days > 0 { return "\(days)天 \(hours)小时" }
        if hours > 0 { return "\(hours)小时 \(minutes)分" }
        return "\(minutes)分"
    }

    /// 同日显示相对时间；跨日显示星期和本地时刻。过点未刷新显示「待更新」。
    static func resetHint(_ date: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date else { return "未知" }
        if date <= now { return "待更新" }
        if calendar.isDate(date, inSameDayAs: now) {
            return remainingText(from: now, to: date) + "后"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEE HH:mm"
        return formatter.string(from: date)
    }

    static func fullReset(_ date: Date?, timeZone: TimeZone = .current) -> String {
        guard let date else { return "未知" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy年M月d日 EEE HH:mm:ss (zzz)"
        return formatter.string(from: date)
    }

    static func updateText(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "尚未更新" }
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "刚刚更新" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前更新" }
        if seconds < 86400 { return "\(Int(seconds / 3600)) 小时前更新" }
        return "\(Int(seconds / 86400)) 天前更新"
    }

    static func credentialExpiryText(_ date: Date?) -> String {
        guard let date else { return "未知" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }
}
