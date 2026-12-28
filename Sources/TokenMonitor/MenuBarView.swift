import SwiftUI
import AppKit

/// 菜单栏文本的统一生成器。总览、菜单栏预览和实际 MenuBarExtra 共用它。
@MainActor
enum MenuBarTextBuilder {
    static func text(for account: APIAccount, state: AppState, compact: Bool = false) -> String {
        let balance = state.balances[account.id]
        let status = state.status(for: account)
        let short = compact ? String(account.displayShortName.prefix(2)) : account.displayShortName
        if account.provider == .deepseek {
            guard let payload = balance?.deepSeek, payload.isAvailable,
                  let info = QuotaEvaluator.primaryDeepSeekInfo(payload: payload, account: account) else {
                return "\(short) —"
            }
            if status == .stale { return "\(short) \(QuotaCurrency.format(info.totalBalance, currency: info.currency))" }
            let amount = QuotaCurrency.format(info.totalBalance, currency: info.currency)
            return compact ? "\(short) \(amount)" : "\(short) \(amount)"
        }
        guard let balance else { return "\(short) —" }
        let selected = QuotaEvaluator.selectedMenuBarWindows(account: account, balance: balance)
        if selected.isEmpty { return "\(short) —" }
        let parts = selected.map { window -> String in
            guard let remaining = window.remainingPercent else { return "—" }
            return "\(Int(remaining.rounded()))%"
        }
        return "\(short) " + parts.joined(separator: "/")
    }

    static func symbol(for status: QuotaStatus) -> String {
        switch status {
        case .normal: return "q.circle"
        case .warning: return "q.circle.fill"
        case .exhausted: return "xmark.octagon.fill"
        case .unavailable: return "slash.circle"
        case .stale: return "clock.arrow.circlepath"
        case .error: return "exclamationmark.triangle.fill"
        case .unknown: return "q.circle.dashed"
        case .disabled: return "pause.circle"
        }
    }

    static func glyph(for status: QuotaStatus) -> Image {
        Image(nsImage: MenuBarGlyph.image(for: status))
    }

    static func accessibility(for account: APIAccount, state: AppState) -> String {
        let text = text(for: account, state: state)
        switch state.status(for: account, windowPreference: account.menuBarWindow) {
        case .normal: return "\(text)，额度正常"
        case .warning: return "\(text)，额度偏低"
        case .exhausted: return "\(text)，额度已耗尽或已触限"
        case .unavailable: return "\(text)，账号不可用"
        case .stale: return "\(text)，数据已过期"
        case .error: return "\(text)，查询失败"
        case .unknown: return "\(text)，未知"
        case .disabled: return "\(text)，已停用"
        }
    }
}

struct MenuBarLabel: View {
    @ObservedObject var state: AppState
    var previewAccount: APIAccount?
    var previewOnly = false

    var body: some View {
        Group {
            if previewOnly {
                previewBody
            } else {
                menuBarBody
            }
        }
    }

    @ViewBuilder
    private var previewBody: some View {
        if let account = previewAccount {
            HStack(spacing: 3) {
                MenuBarTextBuilder.glyph(for: state.status(for: account, windowPreference: account.menuBarWindow))
                if state.menuBarMode != .minimal || state.minimalStyle == .numberOnly {
                    let text = MenuBarTextBuilder.text(for: account, state: state)
                    Text(state.menuBarMode == .minimal ? text.replacingOccurrences(of: account.displayShortName + " ", with: "") : text)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                }
            }
        }
    }

    @ViewBuilder
    private func optionalSuffix(for account: APIAccount) -> some View {
        if account.menuBarShowsReset, let reset = state.menuBarReset(for: account) {
            Text("· " + QuotaFormat.resetHint(reset))
                .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
        }
        if account.menuBarShowsPlan {
            let plan = state.balances[account.id]?.codexUsage?.planType ?? (account.provider == .codex ? "" : account.provider.planLabel)
            if !plan.isEmpty {
                Text("· " + planDisplayName(plan)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        if account.menuBarShowsExtra, let credits = state.balances[account.id]?.codexUsage?.credits, credits.unlimited || credits.hasCredits {
            Text("· " + (credits.unlimited ? "不限量" : (credits.balance.map { "$" + String(format: "%.2f", $0) } ?? "有额度")))
                .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
        }
        if account.menuBarShowsCredentialExpiry, let expiry = state.codexAuthSummary(for: account)?.expiresAt {
            Text("· " + QuotaFormat.credentialExpiryText(expiry)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    @ViewBuilder
    private var menuBarBody: some View {
        if state.menuBarMode == .sideBySide {
            HStack(spacing: 7) {
                ForEach(state.menuBarSideBySideAccounts()) { account in
                    HStack(spacing: 2) {
                        MenuBarTextBuilder.glyph(for: state.status(for: account, windowPreference: account.menuBarWindow))
                        if state.menuBarShowsBalance {
                            Text(MenuBarTextBuilder.text(for: account, state: state, compact: true))
                                .font(.system(size: 12, weight: .medium).monospacedDigit())
                        }
                    }
                    .accessibilityLabel(MenuBarTextBuilder.accessibility(for: account, state: state))
                }
                if state.menuBarSideBySideAccounts().isEmpty {
                    MenuBarTextBuilder.glyph(for: .unknown).accessibilityLabel("Quota，没有菜单栏候选账号")
                }
            }
        } else if state.menuBarMode == .minimal {
            if let account = state.menuBarAccountForDisplay() {
                HStack(spacing: 3) {
                    if state.minimalStyle == .iconOnly || !state.menuBarShowsBalance {
                        MenuBarTextBuilder.glyph(for: state.status(for: account, windowPreference: account.menuBarWindow))
                    } else {
                        Text(MenuBarTextBuilder.text(for: account, state: state).replacingOccurrences(of: account.displayShortName + " ", with: ""))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                    }
                }
                .accessibilityLabel(MenuBarTextBuilder.accessibility(for: account, state: state))
            } else {
                MenuBarTextBuilder.glyph(for: .unknown).accessibilityLabel("Quota，没有菜单栏候选账号")
            }
        } else {
            if let account = state.menuBarAccountForDisplay() {
                HStack(spacing: 3) {
                    MenuBarTextBuilder.glyph(for: state.status(for: account, windowPreference: account.menuBarWindow))
                    if state.menuBarShowsBalance {
                        Text(MenuBarTextBuilder.text(for: account, state: state))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .lineLimit(1)
                    }
                    optionalSuffix(for: account)
                }
                .accessibilityLabel(MenuBarTextBuilder.accessibility(for: account, state: state))
            } else {
                MenuBarTextBuilder.glyph(for: .unknown).accessibilityLabel("Quota，没有菜单栏候选账号")
            }
        }
    }
}
