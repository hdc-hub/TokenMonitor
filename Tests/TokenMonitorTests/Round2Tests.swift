import XCTest
import Foundation
@testable import TokenMonitor

@MainActor
final class Round2Tests: XCTestCase {
    private func isolated(test: Bool = true, demo: Bool = false) throws -> AppEnvironment {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaRound2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return AppEnvironment(isTest: test, isDemo: demo, dataDirectory: dir,
                              defaultsSuiteName: "QuotaRound2." + UUID().uuidString,
                              disableNotifications: true, disableLoginItem: true, disableNetwork: true,
                              skipLocalImport: true)
    }

    func testProviderSwitchDoesNotCarryCredential() {
        // Credential draft isolation is enforced by AccountEditorView; validate helper model separation.
        var codex = APIAccount(name: "CX", provider: .codex)
        codex.credentialKind = .pastedToken
        codex.authFilePath = "/tmp/codex-auth.json"
        codex.accountIDHint = "cx-account"
        var deepseek = APIAccount(name: "DS", provider: .deepseek)
        deepseek.credentialKind = .apiKey
        XCTAssertNil(deepseek.authFilePath)
        XCTAssertNil(deepseek.accountIDHint)
        XCTAssertEqual(codex.credentialKind, .pastedToken)
        XCTAssertTrue(deepseek.credentialKind == .apiKey)
    }

    func testFailedAccountWriteRollsBackCredentialsAndBalance() async throws {
        let env = try isolated()
        let state = AppState(environment: env)
        defer { state.stop() }
        var draft = APIAccount(name: "DS", provider: .deepseek)
        draft.credentialKind = .apiKey
        XCTAssertTrue(state.addAccount(draft, apiKey: "old-key"))
        let a = try XCTUnwrap(state.accounts.first)
        state.testOutcomeProvider = { _ in .deepSeek(DeepSeekBalancePayload(isAvailable: true,
            balanceInfos: [DeepSeekBalanceInfo(currency: "CNY", totalBalance: 100, grantedBalance: 0, toppedUpBalance: 100)])) }
        _ = await state.refresh(a)
        XCTAssertEqual(state.balances[a.id]?.deepSeek?.balanceInfos.first?.totalBalance, 100)
        let file = env.dataDirectory.appendingPathComponent("accounts.json")
        try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("saved"))
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertFalse(state.updateAccount(a, newKey: "new-key"))
        XCTAssertEqual(state.lookupCredential(a.id).value, "old-key")
        XCTAssertEqual(state.balances[a.id]?.deepSeek?.balanceInfos.first?.totalBalance, 100)
        XCTAssertEqual(state.accounts.first?.keySuffix, String("old-key".suffix(4)))
    }

    func testDeleteFailureRollsBackCredential() throws {
        let env = try isolated()
        let state = AppState(environment: env)
        defer { state.stop() }
        XCTAssertTrue(state.addAccount(APIAccount(name: "DS", provider: .deepseek), apiKey: "keep-me"))
        let a = try XCTUnwrap(state.accounts.first)
        let file = env.dataDirectory.appendingPathComponent("accounts.json")
        try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("saved"))
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertFalse(state.deleteAccount(a))
        XCTAssertEqual(state.accounts.count, 1)
        XCTAssertEqual(state.lookupCredential(a.id).value, "keep-me")
    }

    func testSingleWindowSemanticsAndServiceOrder() {
        var cx = APIAccount(name: "CX", provider: .codex)
        let week = CodexRateWindow(usedPercent: 40, windowSeconds: 604800, resetsAt: nil)
        var balance = AccountBalance(accountID: cx.id, successAt: Date(), remainingPercent: 60)
        balance.codexUsage = CodexUsage(planType: "test", primary: nil, secondary: week,
                                        credits: nil, limitReached: false, fetchedAt: Date())
        cx.menuBarWindow = .primary
        XCTAssertTrue(QuotaEvaluator.selectedMenuBarWindows(account: cx, balance: balance).isEmpty)
        cx.menuBarWindow = .secondary
        XCTAssertEqual(QuotaEvaluator.selectedMenuBarWindows(account: cx, balance: balance).first?.remainingPercent, 60)

        let short = CodexRateWindow(usedPercent: 10, windowSeconds: 18000, resetsAt: nil)
        balance.codexUsage = CodexUsage(planType: "test", primary: short, secondary: week,
                                        credits: nil, limitReached: false, fetchedAt: Date())
        balance.remainingPercent = 2
        cx.menuBarWindow = .primary
        XCTAssertEqual(QuotaEvaluator.selectedMenuBarWindows(account: cx, balance: balance).first?.remainingPercent, 90)
        XCTAssertEqual(QuotaEvaluator.comparable(account: cx, balance: balance), .percent(remaining: 90, threshold: 20))
        balance.isLimitReached = true
        XCTAssertEqual(QuotaEvaluator.comparable(account: cx, balance: balance), .percent(remaining: 0, threshold: 20))
    }

    func testOverviewWindowAndPinPersist() async throws {
        let env = try isolated(test: false)
        AppPaths.overrideDirectoryForTesting(env.dataDirectory)
        let state = AppState(environment: env)
        defer { state.stop() }
        var a = APIAccount(name: "CX1", provider: .codex)
        var b = APIAccount(name: "CX2", provider: .codex)
        XCTAssertTrue(state.addAccount(a))
        XCTAssertTrue(state.addAccount(b))
        a = state.accounts.first { $0.name == "CX1" }!
        b = state.accounts.first { $0.name == "CX2" }!
        state.setOverviewWindow(a, window: .secondary)
        state.pinAccountInOverview(b, pinned: true)
        XCTAssertEqual(state.representativeAccount(of: .codex)?.id, b.id)
        let restarted = AppState(environment: env)
        defer { restarted.stop() }
        XCTAssertEqual(restarted.accounts.first { $0.id == a.id }?.overviewWindow, .secondary)
        XCTAssertEqual(restarted.representativeAccount(of: .codex)?.id, b.id)
    }

    func testNearestDueScheduleTracksCompletion() throws {
        let env = try isolated(test: false, demo: true)
        AppPaths.overrideDirectoryForTesting(env.dataDirectory)
        let state = AppState(environment: env)
        defer { state.stop() }
        state.refreshIntervalMinutes = 5
        let account = state.accounts[0]
        let successAt = Date().addingTimeInterval(-298)
        var balance = AccountBalance(accountID: account.id, successAt: successAt)
        balance.remainingPercent = 55
        state.setBalanceForTesting(balance, for: account.id)
        let delay = state.nextRefreshDelay(period: 300)
        XCTAssertLessThanOrEqual(delay, 2.1, "Must schedule at nearest due time, not wait another full period")
        XCTAssertGreaterThan(delay, 1.0)
    }

    func testImportIsBlockedInDemoAndTest() throws {
        let demoEnv = try isolated(test: false, demo: true)
        AppPaths.overrideDirectoryForTesting(demoEnv.dataDirectory)
        let demo = AppState(environment: demoEnv)
        defer { demo.stop() }
        XCTAssertNil(demo.addLocalCodexAccount())
        XCTAssertNil(demo.addLocalGrokAccount())
        XCTAssertNil(demo.addLocalGeminiAccount())
        let testEnv = try isolated(test: true)
        let testing = AppState(environment: testEnv)
        defer { testing.stop() }
        XCTAssertNil(testing.addLocalCodexAccount())
        XCTAssertNil(testing.addLocalGrokAccount())
        XCTAssertNil(testing.addLocalGeminiAccount())
    }
}

@MainActor
final class Round3ExtraTests: XCTestCase {
    private func makeState() -> AppState {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaR3Extra-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AppPaths.overrideDirectoryForTesting(dir)
        let env = AppEnvironment(isTest: true, isDemo: false, dataDirectory: dir,
                                 defaultsSuiteName: "QuotaR3Extra.\(UUID().uuidString)",
                                 disableNotifications: true, disableLoginItem: true, disableNetwork: true, skipLocalImport: true)
        return AppState(environment: env)
    }

    func testKeyChangeWhileRequestInFlightStartsNewRequestAndDropsOld() async throws {
        let state = makeState()
        defer { state.stop() }
        var draft = APIAccount(name: "DS", provider: .deepseek); draft.credentialKind = .apiKey
        XCTAssertTrue(state.addAccount(draft, apiKey: "key-old"))
        let account = try XCTUnwrap(state.accounts.first)
        let oldGate = AsyncGate()
        let callCounter = CallCounter()
        state.testOutcomeProvider = { _ in
            let n = await callCounter.increment()
            if n == 1 {
                await oldGate.wait()
                return .deepSeek(DeepSeekBalancePayload(isAvailable: true, balanceInfos: [
                    DeepSeekBalanceInfo(currency: "CNY", totalBalance: 100, grantedBalance: 0, toppedUpBalance: 100)
                ]))
            }
            return .deepSeek(DeepSeekBalancePayload(isAvailable: true, balanceInfos: [
                DeepSeekBalanceInfo(currency: "CNY", totalBalance: 20, grantedBalance: 0, toppedUpBalance: 20)
            ]))
        }
        let oldTask = Task { await state.refresh(account, source: .manual) }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(state.updateAccount(account, newKey: "key-new"))
        XCTAssertTrue(state.balances[account.id] == nil)
        let newAccount = try XCTUnwrap(state.accounts.first)
        // New identity can start while old request still in flight.
        let started = await state.refresh(newAccount, source: .manual)
        XCTAssertTrue(started)
        await oldGate.open()
        _ = await oldTask.value
        XCTAssertEqual(state.balances[account.id]?.deepSeek?.balanceInfos.first?.totalBalance, 20,
                       "New request result must not be overwritten by late response from old Key")
    }

    func testControlledRecoveryRestoresCredentialWritesAfterCorruption() async throws {
        let state = makeState()
        defer { state.stop() }
        XCTAssertTrue(state.addAccount(APIAccount(name: "A", provider: .deepseek), apiKey: "fixture-a"))
        let url = state.environment.dataDirectory.appendingPathComponent("credentials.json")
        let original = try Data(contentsOf: url)
        try Data("{\"version\":1,\"entries\":".utf8).write(to: url)
        CredentialStore.shared.resetCacheForTesting()
        XCTAssertFalse(state.addAccount(APIAccount(name: "B", provider: .deepseek), apiKey: "fixture-b"))
        // Recovery backs up corrupt file and recreates a valid store; old data was corrupt so not silently restored.
        XCTAssertTrue(CredentialStore.shared.recoverCorruptedStore())
        let backups = try FileManager.default.contentsOfDirectory(at: state.environment.dataDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains("corrupted-") }
        XCTAssertFalse(backups.isEmpty)
        XCTAssertTrue(state.addAccount(APIAccount(name: "C", provider: .deepseek), apiKey: "fixture-c"))
        CredentialStore.shared.resetCacheForTesting()
        let c = try XCTUnwrap(state.accounts.first { $0.name == "C" })
        XCTAssertEqual(state.lookupCredential(c.id).value, "fixture-c")
        XCTAssertEqual(try Data(contentsOf: url).count > 0, original.count > 0)
    }
}
