import XCTest
import Foundation
@testable import TokenMonitor

@MainActor
final class AppStateAndMigrationTests: XCTestCase {
    private func makeEnv() -> AppEnvironment {
        AppEnvironment(isTest: true, isDemo: false, dataDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("QuotaStateTests-\(UUID().uuidString)", isDirectory: true),
                       defaultsSuiteName: "QuotaStateTests.\(UUID().uuidString)", disableNotifications: true, disableLoginItem: true, disableNetwork: true)
    }

    private func makeState(_ env: AppEnvironment) -> AppState { AppState(environment: env) }

    func testSmartMenuBarModesAndTimerRelease() {
        let env = makeEnv()
        let state = makeState(env)
        defer { state.stop() }
        var ds = APIAccount(name: "DS", provider: .deepseek); ds.sortOrder = 1
        var cx = APIAccount(name: "CX", provider: .codex); cx.sortOrder = 0; cx.alertThreshold = 20
        state.replaceAccountsForTesting([cx, ds])
        var dsB = AccountBalance(accountID: ds.id, successAt: Date())
        dsB.deepSeek = DeepSeekBalancePayload(isAvailable: true, balanceInfos: [DeepSeekBalanceInfo(currency: "CNY", totalBalance: 8, grantedBalance: 0, toppedUpBalance: 8)])
        state.setBalanceForTesting(dsB, for: ds.id)
        state.setBalanceForTesting(AccountBalance(accountID: cx.id, successAt: Date(), remainingPercent: 18), for: cx.id)
        // smart: DS ¥8/10=0.8 beats CX 18%/20=0.9.
        XCTAssertEqual(state.menuBarMode, .smart)
        XCTAssertEqual(state.menuBarAccountForDisplay()?.id, ds.id)
        XCTAssertEqual(state.activeRotationTimerCount, 0)

        state.setMenuBarMode(.carousel)
        XCTAssertEqual(state.activeRotationTimerCount, 0, "test environment never starts real timers")
        // Filtering: hidden accounts never appear; all hidden returns nil but UI still has fallback glyph.
        state.setMenuBarMode(.fixed)
        state.menuBarFixedAccountID = ds.id
        var hidden = ds; hidden.showsInMenuBar = false
        state.updateAccount(hidden, newKey: nil)
        // 固定项被隐藏/停用后回退智能模式，不能因为失效选择让入口消失。
        XCTAssertEqual(state.menuBarAccountForDisplay()?.id, cx.id)
        // 全部隐藏：菜单栏仍有中性可点击图标，AppState 返回 nil 让视图使用兜底。
        var hiddenCX = cx; hiddenCX.showsInMenuBar = false
        state.updateAccount(hiddenCX, newKey: nil)
        XCTAssertNil(state.menuBarAccountForDisplay())
        var visibleDS = ds; visibleDS.showsInMenuBar = true
        state.updateAccount(visibleDS, newKey: nil)
        var visibleCX = cx; visibleCX.showsInMenuBar = true
        state.updateAccount(visibleCX, newKey: nil)
        state.setMenuBarMode(.sideBySide)
        XCTAssertTrue(state.menuBarSideBySideAccounts().count <= 4)
        state.setMenuBarMode(.minimal)
        // 重新启用 DS 后，余额仍是 8/10 阈值，优先于 CX 18/20。
        XCTAssertEqual(state.menuBarAccountForDisplay()?.id, ds.id)
    }

    func testManualRefreshBypassesBackoffAndDeduplicatesConcurrentAccount() async {
        let env = makeEnv()
        let state = makeState(env)
        defer { state.stop() }
        let account = APIAccount(name: "CX", provider: .codex)
        state.replaceAccountsForTesting([account])
        let counter = CallCounter()
        state.testOutcomeProvider = { _ in
            let n = await counter.increment()
            if n == 1 { return .failure(message: "temporary", temporary: false) }
            return .percent(remaining: 77, limitReached: false)
        }
        // First manual refresh fails and sets backoff.
        _ = await state.refresh(account, source: .manual)
        XCTAssertEqual(state.status(for: account), .error)
        XCTAssertNil(state.balances[account.id]?.successAt)
        // Automatic refresh is blocked by backoff and should not issue a request.
        await state.refreshAll(source: .automatic)
        let afterAuto = await counter.value()
        XCTAssertEqual(afterAuto, 1)
        // Manual bypasses backoff.
        _ = await state.refresh(account, source: .manual)
        let vAfterManual = await counter.value()
        XCTAssertEqual(vAfterManual, 2)
        XCTAssertEqual(state.balances[account.id]?.remainingPercent, 77)
        XCTAssertEqual(state.status(for: account), .normal)
        // Two concurrent manual refreshes on the same account issue only one request.
        state.testOutcomeProvider = { _ in
            _ = await counter.increment()
            try? await Task.sleep(for: .milliseconds(100))
            return .percent(remaining: 50, limitReached: false)
        }
        let before = await counter.value()
        async let a = state.refresh(account, source: .manual)
        async let b = state.refresh(account, source: .manual)
        let results = await [a, b]
        let after = await counter.value()
        XCTAssertEqual(after - before, 1)
        XCTAssertEqual(results.filter { $0 }.count, 1)
    }

    func testDisabledDeletedAndCredentialChangedAccountsDropLateResponses() async {
        let env = makeEnv()
        let state = makeState(env)
        defer { state.stop() }
        var account = APIAccount(name: "DS", provider: .deepseek)
        state.replaceAccountsForTesting([account])
        let gate = AsyncGate()
        state.testOutcomeProvider = { _ in
            await gate.wait()
            return .percent(remaining: 5, limitReached: false)
        }
        let task = Task { await state.refresh(account, source: .manual) }
        try? await Task.sleep(for: .milliseconds(60))
        // Delete while the response is in flight.
        state.deleteAccount(account)
        await gate.open()
        _ = await task.value
        XCTAssertNil(state.balances[account.id], "late response after deletion must be discarded")
        XCTAssertFalse(state.accounts.contains { $0.id == account.id })

        // Disable while in flight.
        let gate2 = AsyncGate()
        account = APIAccount(name: "CX", provider: .codex)
        state.replaceAccountsForTesting([account])
        state.testOutcomeProvider = { _ in await gate2.wait(); return .percent(remaining: 12, limitReached: false) }
        let task2 = Task { await state.refresh(account, source: .manual) }
        try? await Task.sleep(for: .milliseconds(60))
        state.setAccountEnabled(account, enabled: false)
        await gate2.open()
        _ = await task2.value
        XCTAssertNil(state.balances[account.id], "late response after disable must be discarded")
        XCTAssertFalse(state.accounts.first(where: { $0.id == account.id })?.isEnabled ?? true)

        // Credential change while in flight invalidates the generation.
        let gate3 = AsyncGate()
        account.isEnabled = true
        state.replaceAccountsForTesting([account])
        state.testOutcomeProvider = { _ in await gate3.wait(); return .percent(remaining: 8, limitReached: false) }
        let task3 = Task { await state.refresh(account, source: .manual) }
        try? await Task.sleep(for: .milliseconds(60))
        let updated = state.updateAccount(account, newKey: "new-secret-key")
        XCTAssertTrue(updated)
        await gate3.open()
        _ = await task3.value
        XCTAssertNil(state.balances[account.id], "late response after credential change must be discarded")
    }

    func testOfflinePausesAutomaticButManualStillWorksAndWakeOnlyDue() async {
        let env = makeEnv()
        let state = makeState(env)
        defer { state.stop() }
        let account = APIAccount(name: "CX", provider: .codex)
        state.replaceAccountsForTesting([account])
        let counter = CallCounter()
        state.testOutcomeProvider = { _ in _ = await counter.increment(); return .percent(remaining: 60, limitReached: false) }
        state.setOfflineForTesting(true)
        await state.refreshAll(source: .automatic)
        let v0 = await counter.value(); XCTAssertEqual(v0, 0, "offline pauses automatic refresh")
        await state.refreshAll(source: .wake)
        let v1 = await counter.value(); XCTAssertEqual(v1, 0, "offline pauses wake refresh")
        await state.refreshAll(source: .manual)
        let v2 = await counter.value(); XCTAssertEqual(v2, 1, "manual refresh is still allowed offline")
        // A successful refresh clears backoff and sets successAt; automatic/wake only refreshes when due.
        await state.refreshAll(source: .automatic)
        let v3 = await counter.value(); XCTAssertEqual(v3, 1, "fresh data should not be refreshed again before interval")
    }

    func testPartialFailureDoesNotOverwriteSuccessTimeAndDeepSeekUnavailableNotZero() async {
        let env = makeEnv()
        let state = makeState(env)
        defer { state.stop() }
        let ds = APIAccount(name: "DS", provider: .deepseek)
        let cx = APIAccount(name: "CX", provider: .codex)
        state.replaceAccountsForTesting([ds, cx])
        state.testOutcomeProvider = { account in
            if account.provider == .deepseek {
                return .deepSeek(DeepSeekBalancePayload(isAvailable: false, balanceInfos: [DeepSeekBalanceInfo(currency: "CNY", totalBalance: 5, grantedBalance: 0, toppedUpBalance: 5)]))
            }
            return .failure(message: "offline", temporary: true, offline: true)
        }
        await state.refreshAll(source: .manual)
        XCTAssertEqual(state.status(for: ds), .unavailable)
        XCTAssertEqual(state.balances[ds.id]?.deepSeek?.balanceInfos.first?.totalBalance, 5)
        XCTAssertNotNil(state.balances[ds.id]?.successAt)
        XCTAssertNil(state.balances[cx.id]?.successAt)
        XCTAssertEqual(state.status(for: cx), .error)
        XCTAssertFalse(state.isOnline)
    }

    func testMigrationBackupUsesIsolatedTempDirectory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaMigrate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("accounts.json")
        let legacy = """
        [
          {"id":"11111111-1111-1111-1111-111111111111","name":"DeepSeek 旧","provider":"deepseek","keySuffix":"","alertThreshold":10,"isEnabled":true},
          {"id":"22222222-2222-2222-2222-222222222222","name":"Codex","provider":"codex","keySuffix":"","alertThreshold":15,"isEnabled":true}
        ]
        """
        try Data(legacy.utf8).write(to: file)
        let defaults = UserDefaults(suiteName: "QuotaMigrate.\(UUID().uuidString)")!
        defaults.set(5, forKey: "menuBarRotateSeconds")
        let store = AccountStore(fileURL: file, backupDirectory: dir.appendingPathComponent("Backups"))
        let backup = try XCTUnwrap(store.backupBeforeMigration(defaults: defaults, credentialFiles: []))
        let backedUp = try Data(contentsOf: backup.appendingPathComponent("accounts.json"))
        XCTAssertEqual(backedUp, Data(legacy.utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appendingPathComponent("preferences.json").path))
    }

}

actor CallCounter {
    private var count = 0
    func increment() -> Int { count += 1; return count }
    func value() -> Int { count }
}

actor AsyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        if opened { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in continuation = c }
    }
    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
final class MigrationBehaviorTests: XCTestCase {
    func testLegacyAccountPreferencesAndDeepSeekArePreservedOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaMigrationBehavior-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("accounts.json")
        let legacy = """
        [
          {"id":"11111111-1111-1111-1111-111111111111","name":"DeepSeek 旧","provider":"deepseek","keySuffix":"abcd","alertThreshold":10,"isEnabled":true},
          {"id":"22222222-2222-2222-2222-222222222222","name":"Codex","provider":"codex","keySuffix":"","alertThreshold":15,"isEnabled":false,"codexAuthPath":"~/.codex/auth.json"}
        ]
        """
        try Data(legacy.utf8).write(to: file)
        let suite = "QuotaMigrationBehavior.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(5, forKey: "menuBarRotateSeconds")
        defaults.set("codex", forKey: "menuBarPinnedProvider")
        defaults.set(false, forKey: "menuBarShowsBalance")
        let env = AppEnvironment(isTest: false, isDemo: false, dataDirectory: dir,
                                 defaultsSuiteName: suite, disableNotifications: true,
                                 disableLoginItem: true, disableNetwork: true, skipLocalImport: true)
        AppPaths.overrideDirectoryForTesting(dir)
        let state = AppState(environment: env)
        defer { state.stop() }
        XCTAssertEqual(state.accounts.count, 2)
        XCTAssertEqual(state.menuBarMode, .carousel)
        XCTAssertEqual(state.menuBarCarouselSeconds, 5)
        XCTAssertFalse(state.menuBarShowsBalance)
        XCTAssertEqual(state.migrationNotice, "Token查询 已更名为 Quota，账号和设置已保留")
        let ds = try XCTUnwrap(state.accounts.first { $0.provider == .deepseek })
        XCTAssertEqual(ds.id.uuidString, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(ds.credentialKind, .apiKey)
        XCTAssertTrue(state.needsKey(ds), "legacy DeepSeek without a stored key must prompt re-entry")
        let codex = try XCTUnwrap(state.accounts.first { $0.provider == .codex })
        XCTAssertFalse(codex.isEnabled)
        XCTAssertEqual(codex.alertThreshold, 15)
        XCTAssertEqual(codex.authFilePath, "~/.codex/auth.json")
        XCTAssertEqual(state.migrationWarning, nil)
        XCTAssertNotNil(defaults.object(forKey: "quotaMigrationVersion"))
        // Backup exists and is outside the repository.
        let backups = dir.appendingPathComponent("Backups")
        let backupDirs = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
        XCTAssertFalse(backupDirs.isEmpty)
        // Second migration is idempotent and does not show the notice again.
        let before = try Data(contentsOf: file)
        state.migrationNotice = nil
        state.runMigrationForTesting()
        XCTAssertNil(state.migrationNotice)
        let after = try Data(contentsOf: file)
        XCTAssertEqual(before, after)
    }

    func testLegacyPinnedProviderMapsToFixedAccountWhenNoRotation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaMigrationPinned-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("accounts.json")
        try Data(#"[{"id":"22222222-2222-2222-2222-222222222222","name":"Codex","provider":"codex"}]"#.utf8).write(to: file)
        let suite = "QuotaMigrationPinned.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(0, forKey: "menuBarRotateSeconds")
        defaults.set("codex", forKey: "menuBarPinnedProvider")
        let env = AppEnvironment(isTest: false, isDemo: false, dataDirectory: dir, defaultsSuiteName: suite,
                                 disableNotifications: true, disableLoginItem: true, disableNetwork: true, skipLocalImport: true)
        AppPaths.overrideDirectoryForTesting(dir)
        let state = AppState(environment: env)
        defer { state.stop() }
        XCTAssertEqual(state.menuBarMode, .fixed)
        XCTAssertEqual(state.menuBarFixedAccountID?.uuidString, "22222222-2222-2222-2222-222222222222")
    }
}
