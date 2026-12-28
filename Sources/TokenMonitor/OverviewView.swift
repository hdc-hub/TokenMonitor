import SwiftUI
import AppKit

// MARK: - 共用样式

/// 横条总览里的单个进度窗口行。
struct QuotaBarRow: View {
    let window: QuotaWindow
    let account: APIAccount
    let balance: AccountBalance?
    let status: QuotaStatus
    let now: Date

    private var isStale: Bool { status == .stale }
    private var isUnknown: Bool { window.remainingPercent == nil || status == .unknown || status == .error }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(window.title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .leading)
                .lineLimit(1)

            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .tint(tint)
                .frame(maxWidth: .infinity)
                .scaleEffect(x: 1, y: 1.5, anchor: .center)
                .accessibilityLabel("\(account.name) \(window.title) 剩余")

            Text(percentText)
                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                .foregroundStyle(isStale ? Color.secondary : tint)
                .frame(width: 42, alignment: .trailing)

            Text(QuotaFormat.resetHint(window.resetsAt, now: now))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 66, alignment: .trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(account.name) \(window.title)，剩余 \(percentText)，\(QuotaFormat.resetHint(window.resetsAt, now: now))")
    }

    private var fraction: Double {
        guard let remaining = window.remainingPercent else { return 0 }
        return max(0, min(1, remaining / 100))
    }

    private var percentText: String {
        guard !isUnknown, let remaining = window.remainingPercent else { return "—" }
        return "\(Int(remaining.rounded()))%"
    }

    private var tint: Color {
        if isStale { return .secondary }
        if status == .exhausted || (account.provider.isPercentBased && window.remainingPercent == 0) { return .red }
        guard let remaining = window.remainingPercent else { return .secondary }
        return remaining <= account.alertThreshold ? .orange : .accentColor
    }
}

/// 常驻的 DeepSeek 金额行（折叠态也显示）。
struct DeepSeekSummaryRow: View {
    let account: APIAccount
    let balance: AccountBalance?
    let status: QuotaStatus
    let now: Date
    var onEdit: () -> Void
    var onRefresh: () -> Void

    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let payload = balance?.deepSeek, !payload.balanceInfos.isEmpty {
                ForEach(payload.balanceInfos, id: \.currency) { info in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(QuotaCurrency.format(info.totalBalance, currency: info.currency))
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                            .foregroundStyle(color(for: info))
                        Spacer(minLength: 4)
                        Text("充值 \(QuotaCurrency.format(info.toppedUpBalance, currency: info.currency))")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("赠金 \(QuotaCurrency.format(info.grantedBalance, currency: info.currency))")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if !payload.isAvailable {
                    Label("账号当前不可用", systemImage: "exclamationmark.octagon.fill")
                        .font(.system(size: 10.5, weight: .medium)).foregroundStyle(.red)
                }
            } else {
                HStack {
                    Text(status == .error ? (balance?.errorMessage ?? "查询失败") : "—")
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                    Spacer()
                    if status == .error || state.needsKey(account) {
                        Button("编辑 Key", action: onEdit).font(.system(size: 10.5))
                    }
                }
            }
            if status == .stale, let successAt = balance?.successAt {
                Text("上次成功：\(QuotaFormat.updateText(successAt, now: now))")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if status == .warning || status == .exhausted {
                Text(status == .exhausted ? "余额已耗尽" : "余额偏低")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(status == .exhausted ? .red : .orange)
            }
        }
        .padding(.leading, 10)
        .padding(.vertical, 2)
        .overlay(alignment: .leading) {
            Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.5)).frame(width: 1)
        }
    }

    private func color(for info: DeepSeekBalanceInfo) -> Color {
        if status == .stale { return .secondary }
        let threshold = QuotaEvaluator.thresholdForDeepSeek(account: account, currency: info.currency)
        if info.totalBalance <= 0 { return .red }
        if info.totalBalance <= Decimal(threshold) { return .orange }
        return .primary
    }
}

/// 服务商分组：代表账号的周期、横条、余量与重置时间常驻；
/// 点击展开仅显示次要详情（额外额度、分项、完整重置时间、凭据到期、其他账号）。
struct ProviderGroupView: View {
    let provider: Provider
    @Binding var expanded: Bool
    let now: Date
    @EnvironmentObject var state: AppState
    var onEdit: (APIAccount) -> Void
    var onRefreshAccount: (APIAccount) -> Void

    private var allAccounts: [APIAccount] { state.overviewAccounts(of: provider) }
    private var representative: APIAccount? { state.representativeAccount(of: provider) }
    private var visibleWindows: [QuotaWindow] {
        guard let representative else { return [] }
        return state.overviewWindows(for: representative)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
            } label: {
                header
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(provider.displayName)，点击\(expanded ? "收起" : "展开")详情")

            if let representative {
                if provider == .deepseek {
                    DeepSeekSummaryRow(account: representative, balance: state.balances[representative.id],
                                       status: state.overviewStatus(for: representative), now: now,
                                       onEdit: { onEdit(representative) }, onRefresh: { onRefreshAccount(representative) })
                } else {
                    VStack(spacing: 3) {
                        ForEach(visibleWindows) { window in
                            QuotaBarRow(window: window, account: representative,
                                        balance: state.balances[representative.id],
                                        status: state.overviewStatus(for: representative), now: now)
                        }
                        if visibleWindows.isEmpty {
                            HStack {
                                Text(state.overviewStatus(for: representative) == .error
                                     ? (state.balances[representative.id]?.errorMessage ?? "查询失败")
                                     : "—")
                                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                                Spacer()
                                Button("重试") { onRefreshAccount(representative) }.font(.system(size: 10.5))
                            }
                            .padding(.leading, 10)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if expanded {
                secondaryDetails
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 6) {
            Text(provider.displayName)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            if allAccounts.count > 1, let representative {
                Text("· \(representative.overviewAccountLabel)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if let representative {
                planBadge(for: representative)
                if expanded && allAccounts.count > 1 {
                    Menu {
                        ForEach(allAccounts) { account in
                            Button {
                                state.pinAccountInOverview(account, pinned: !account.isPinnedInOverview)
                            } label: {
                                Label(account.overviewAccountLabel, systemImage: account.isPinnedInOverview ? "pin.fill" : "pin")
                            }
                        }
                    } label: {
                        Image(systemName: representative.isPinnedInOverview ? "pin.fill" : "pin")
                            .font(.system(size: 10))
                            .foregroundStyle(representative.isPinnedInOverview ? Color.accentColor : Color.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("固定总览中显示的账号")
                }
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
        }
        .contentShape(Rectangle())
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private func planBadge(for account: APIAccount) -> some View {
        let plan = planText(for: account)
        if !plan.isEmpty {
            Text(plan)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func planText(for account: APIAccount) -> String {
        if let plan = state.balances[account.id]?.codexUsage?.planType, !plan.isEmpty { return planDisplayName(plan) }
        return provider.planLabel
    }

    @ViewBuilder
    private var secondaryDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().padding(.vertical, 2)
            if let representative {
                SecondaryDetailsView(account: representative, now: now,
                                     onEdit: { onEdit(representative) },
                                     onRefresh: { onRefreshAccount(representative) })
                if provider.isPercentBased, representative.overviewWindow != nil || (state.balances[representative.id]?.quotaWindows.count ?? 0) > 1 {
                    HStack(spacing: 6) {
                        Text("总览周期").font(.system(size: 10)).foregroundStyle(.secondary)
                        Picker("", selection: Binding(
                            get: { representative.overviewWindow ?? .lowest },
                            set: { state.setOverviewWindow(representative, window: $0 == .lowest ? nil : $0) }
                        )) {
                            Text("全部").tag(WindowPreference.lowest)
                            Text("短周期").tag(WindowPreference.primary)
                            Text("长周期").tag(WindowPreference.secondary)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 180)
                    }
                    .padding(.leading, 10)
                }
            }
            if allAccounts.count > 1 {
                ForEach(allAccounts) { account in
                    if account.id != representative?.id {
                        OtherAccountRow(account: account, now: now,
                                        onEdit: { onEdit(account) },
                                        onRefresh: { onRefreshAccount(account) })
                    }
                }
            }
        }
        .padding(.bottom, 4)
    }
}

/// 次要详情：仅在展开时显示，不重复基本横条与金额。
struct SecondaryDetailsView: View {
    @EnvironmentObject var state: AppState
    let account: APIAccount
    let now: Date
    var onEdit: () -> Void
    var onRefresh: () -> Void

    private var balance: AccountBalance? { state.balances[account.id] }
    private var status: QuotaStatus { state.overviewStatus(for: account) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("详情").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                Spacer()
                Button(action: onRefresh) { Image(systemName: "arrow.clockwise").font(.system(size: 10)) }
                    .buttonStyle(.borderless).help("刷新这个账号")
                    .disabled(state.refreshingAccountIDs.contains(account.id))
                Button(action: onEdit) { Image(systemName: "pencil").font(.system(size: 10)) }
                    .buttonStyle(.borderless).help("编辑这个账号")
            }
            if let balance, balance.isLimitReached {
                Label("已触限，等待窗口重置", systemImage: "exclamationmark.octagon.fill")
                    .font(.system(size: 10.5, weight: .medium)).foregroundStyle(.red)
            }
            if let credits = balance?.codexUsage?.credits, credits.unlimited || credits.hasCredits {
                detailRow("额外额度", credits.unlimited ? "不限量" : (credits.balance.map { "$" + String(format: "%.2f", $0) } ?? "有可用额度"))
            }
            if let products = balance?.grokUsage?.products, products.count > 1 {
                detailRow("额度分项", products.map { "\($0.displayName) \(Int($0.usedPercent.rounded()))%" }.joined(separator: " · "))
            }
            if let expiry = state.codexAuthSummary(for: account)?.expiresAt {
                detailRow("凭据到期", QuotaFormat.credentialExpiryText(expiry))
            }
            if let successAt = balance?.successAt, status == .stale {
                detailRow("上次成功", QuotaFormat.updateText(successAt, now: now))
            }
            if let reset = state.overviewReset(for: account) {
                detailRow("重置时间", QuotaFormat.fullReset(reset))
            }
            if let error = balance?.errorMessage, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5)).foregroundStyle(status == .stale ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if state.needsKey(account) {
                Label("需要重新填写凭据", systemImage: "key")
                    .font(.system(size: 10.5)).foregroundStyle(.orange)
            }
        }
        .padding(.leading, 10)
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
    }
}

/// 展开时列出的其他账号基本额度；折叠时只显示代表账号。
struct OtherAccountRow: View {
    @EnvironmentObject var state: AppState
    let account: APIAccount
    let now: Date
    var onEdit: () -> Void
    var onRefresh: () -> Void

    private var balance: AccountBalance? { state.balances[account.id] }
    private var status: QuotaStatus { state.overviewStatus(for: account) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(account.overviewAccountLabel).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                statusBadge
                Spacer()
                Button(action: onRefresh) { Image(systemName: "arrow.clockwise").font(.system(size: 10)) }
                    .buttonStyle(.borderless).help("刷新这个账号")
                    .disabled(state.refreshingAccountIDs.contains(account.id))
                Button(action: onEdit) { Image(systemName: "pencil").font(.system(size: 10)) }
                    .buttonStyle(.borderless).help("编辑这个账号")
            }
            if account.provider == .deepseek {
                DeepSeekSummaryRow(account: account, balance: balance, status: status, now: now,
                                   onEdit: onEdit, onRefresh: onRefresh)
            } else if !state.overviewWindows(for: account).isEmpty {
                ForEach(state.overviewWindows(for: account)) { window in
                    QuotaBarRow(window: window, account: account, balance: balance, status: status, now: now)
                }
            } else {
                Text(status == .error ? (balance?.errorMessage ?? "查询失败") : "—")
                    .font(.system(size: 11)).foregroundStyle(.secondary).padding(.leading, 10)
            }
        }
        .padding(.vertical, 4)
        .overlay(alignment: .leading) {
            Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.35)).frame(width: 1)
        }
    }

    private var statusBadge: some View {
        let text: String = {
            switch status {
            case .normal: return "正常"
            case .warning: return "偏低"
            case .exhausted: return "已耗尽"
            case .unavailable: return "不可用"
            case .stale: return "已过期"
            case .error: return "查询失败"
            case .unknown: return "未知"
            case .disabled: return "已停用"
            }
        }()
        let color: Color = {
            switch status {
            case .normal: return .accentColor
            case .warning: return .orange
            case .exhausted, .error: return .red
            default: return .secondary
            }
        }()
        return Text(text).font(.system(size: 9.5, weight: .medium)).foregroundStyle(color)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}

// MARK: - 面板

struct PanelView: View {
    @EnvironmentObject var state: AppState
    @LocalState private var expanded: Set<Provider> = []

    var body: some View {
        VStack(spacing: 0) {
            if let notice = state.migrationNotice {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
                    Text(notice).font(.system(size: 11))
                    Spacer()
                    Button { state.migrationNotice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
                .padding(.horizontal, 16).padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.08))
            }
            header
            Divider()
            if let issue = state.storageIssue {
                Button("\(issue.rawValue)无法读取，前往设置恢复") {
                    SettingsWindowController.shared.show()
                }
                .buttonStyle(.link).padding(.vertical, 6)
            }
            if state.migrationWarning != nil {
                Label(state.migrationWarning ?? "", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(.orange)
                    .padding(.horizontal, 16).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            content
            Divider()
            footer
        }
        .frame(width: 356)
        .background(.regularMaterial)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("剩余额度").font(.system(size: 14, weight: .semibold))
            if hasPartialFailure {
                Label("部分未更新", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.orange)
            }
            Spacer()
            Text(QuotaFormat.updateText(latestSuccessAt)).font(.system(size: 10.5)).foregroundStyle(.secondary)
            Button {
                Task { await state.refreshAll(source: .manual) }
            } label: {
                if state.isRefreshing {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium))
                }
            }
            .buttonStyle(.borderless)
            .disabled(state.isRefreshing)
            .help("立即刷新全部账号")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    private var latestSuccessAt: Date? {
        state.overviewAccounts.compactMap { state.balances[$0.id]?.successAt }.max()
    }

    private var hasPartialFailure: Bool {
        let accounts = state.overviewAccounts
        let failed = accounts.filter { state.balances[$0.id]?.errorMessage != nil }
        return !failed.isEmpty && failed.count < accounts.count
    }

    @ViewBuilder
    private var content: some View {
        if state.accounts.isEmpty {
            emptyState(title: "还没有账号", message: "导入本机账号或添加 DeepSeek API Key，开始监控额度。",
                       primary: "导入本机账号", secondary: "添加 API Key")
        } else if state.enabledAccounts.isEmpty {
            emptyState(title: "账号都已停用", message: "重新启用账号后，这里会继续显示额度。", primary: "管理账号", secondary: nil)
        } else if state.overviewAccounts.isEmpty {
            emptyState(title: "总览中没有账号", message: "账号已启用但都隐藏了。可在设置里打开「显示在总览」。", primary: "管理账号", secondary: nil)
        } else if !state.isOnline {
            emptyState(title: "当前离线", message: "已保留上次成功的额度。网络恢复后会自动继续刷新。", primary: "重试刷新", secondary: nil)
        } else {
            overview
        }
    }

    private var overview: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                let providers = state.orderedProviders()
                ForEach(Array(providers.enumerated()), id: \.element) { index, provider in
                    ProviderGroupView(provider: provider,
                                      expanded: binding(for: provider),
                                      now: Date(),
                                      onEdit: { openSettings(selecting: $0.id, section: .accounts) },
                                      onRefreshAccount: { account in Task { await state.refresh(account, source: .manual) } })
                    if index < providers.count - 1 { Divider() }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .frame(maxHeight: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func binding(for provider: Provider) -> Binding<Bool> {
        Binding(get: { expanded.contains(provider) },
                set: { newValue in
                    if newValue { expanded.insert(provider) } else { expanded.remove(provider) }
                })
    }

    private func emptyState(title: String, message: String, primary: String, secondary: String?) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "tray").font(.system(size: 22, weight: .light)).foregroundStyle(.tertiary)
            Text(title).font(.system(size: 13, weight: .medium))
            Text(message).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Button(primary) { handleEmptyPrimary(primary) }.controlSize(.small)
                if let secondary {
                    Button(secondary) { openSettings(selecting: nil, section: .accounts) }.controlSize(.small)
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity)
    }

    private func handleEmptyPrimary(_ title: String) {
        if title == "重试刷新" { Task { await state.refreshAll(source: .manual) } }
        else { openSettings(selecting: nil, section: .accounts) }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text("每 \(state.refreshIntervalMinutes) 分钟刷新").font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer()
            Button("设置") { openSettings(selecting: nil, section: .general) }
                .buttonStyle(.link).font(.system(size: 11))
            Menu {
                Button("立即刷新") { Task { await state.refreshAll(source: .manual) } }
                Button("管理账号") { openSettings(selecting: nil, section: .accounts) }
                Button("关于 Quota") { openSettings(selecting: nil, section: .about) }
                Divider()
                Button("退出 Quota") { NSApplication.shared.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func openSettings(selecting id: UUID?, section: SettingsSection) {
        SettingsFocus.shared.section = section
        SettingsWindowController.shared.show(selecting: id)
    }
}
