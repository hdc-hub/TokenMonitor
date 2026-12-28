import Foundation
import UserNotifications

/// 低额度预警。走系统通知，不弹自家窗口打扰。
///
/// 每账号独立开关和阈值；DeepSeek 按币种独立阈值（CNY 10 / USD 2 建议初始值）。
/// 沿用 6 小时冷却，恢复后重置，未知、过期、查询失败不触发。
@MainActor
final class AlertEngine {
    static let shared = AlertEngine()

    private var lastNotified: [UUID: Date] = [:]
    private var notifiedCurrencies: [UUID: Set<String>] = [:]
    private let cooldown: TimeInterval = 6 * 3600
    private let disabled: Bool
    private let defaults: UserDefaults
    private let notificationSink: ((String) -> Void)?

    init(disabled: Bool = false, defaults: UserDefaults = .standard, notificationSink: ((String) -> Void)? = nil) {
        self.notificationSink = notificationSink
        self.disabled = disabled
        self.defaults = defaults
    }

    private var notificationsAvailable: Bool {
        !disabled && Bundle.main.bundleIdentifier != nil
    }

    /// 首次启用通知时才请求权限；不能在启动时无条件请求。
    func requestAuthorizationIfNeeded() {
        guard notificationsAvailable else { return }
        guard !defaults.bool(forKey: "notificationsAuthorizationRequested") else { return }
        defaults.set(true, forKey: "notificationsAuthorizationRequested")
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func resetCooldown(for id: UUID) {
        lastNotified[id] = nil
        notifiedCurrencies[id] = nil
    }

    func evaluate(account: APIAccount, balance: AccountBalance, enabled: Bool) {
        guard enabled, account.isEnabled, balance.errorMessage == nil, !disabled else { return }
        let status = QuotaEvaluator.status(account: account, balance: balance, windowPreference: .lowest)
        switch status {
        case .normal, .unknown, .stale, .error, .disabled, .unavailable:
            // 恢复或无效状态：重置冷却，且绝不触发低额通知。
            lastNotified[account.id] = nil
            notifiedCurrencies[account.id] = nil
            return
        case .warning, .exhausted:
            break
        }
        if account.provider == .deepseek {
            guard let payload = balance.deepSeek else { return }
            var notified = notifiedCurrencies[account.id] ?? []
            for info in payload.balanceInfos {
                let threshold = QuotaEvaluator.thresholdForDeepSeek(account: account, currency: info.currency)
                let amount = NSDecimalNumber(decimal: info.totalBalance).doubleValue
                guard payload.isAvailable, amount <= threshold else {
                    notified.remove(info.currency)
                    continue
                }
                guard !notified.contains(info.currency) else { continue }
                if let last = lastNotified[account.id], Date().timeIntervalSince(last) < cooldown { continue }
                lastNotified[account.id] = Date()
                notified.insert(info.currency)
                sendDeepSeek(account: account, info: info, threshold: threshold)
            }
            notifiedCurrencies[account.id] = notified
            return
        }
        if let last = lastNotified[account.id], Date().timeIntervalSince(last) < cooldown { return }
        lastNotified[account.id] = Date()
        sendPercent(account: account, balance: balance)
    }

    private func sendPercent(account: APIAccount, balance: AccountBalance) {
        guard notificationSink != nil || notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(account.provider.displayName) 额度不足"
        if balance.isLimitReached {
            content.body = "「\(account.name)」已触限，请等待重置或升级套餐。"
        } else {
            let percent = Int((balance.quotaWindows.compactMap(\.remainingPercent).min() ?? balance.comparableValue ?? 0).rounded())
            content.body = "「\(account.name)」剩余 \(percent)%，已达到预警线 \(String(format: "%.0f", account.alertThreshold))%。"
        }
        if let notificationSink { notificationSink(content.body); return }
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private func sendDeepSeek(account: APIAccount, info: DeepSeekBalanceInfo, threshold: Double) {
        guard notificationSink != nil || notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "DeepSeek 余额不足"
        let amount = QuotaCurrency.format(info.totalBalance, currency: info.currency)
        let line = QuotaCurrency.format(Decimal(threshold), currency: info.currency)
        content.body = "「\(account.name)」余额 \(amount)，已达到预警线 \(line)。"
        if let notificationSink { notificationSink(content.body); return }
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
