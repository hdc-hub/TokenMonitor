import XCTest
import Foundation
import Combine
@testable import TokenMonitor

@MainActor final class FollowupTests: XCTestCase {
    private func isolated(demo: Bool = false) throws -> AppEnvironment {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaFollowup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return AppEnvironment(isTest: !demo, isDemo: demo, dataDirectory: dir,
            defaultsSuiteName: "QuotaFollowup." + UUID().uuidString,
            disableNotifications: true, disableLoginItem: true, disableNetwork: true, skipLocalImport: true)
    }

    func testFailedAccountWritePreservesOriginalKey() async throws {
        let env = try isolated()
        let state = AppState(environment: env)
        defer { state.stop() }
        let draft = APIAccount(name: "demo", provider: .deepseek)
        XCTAssertTrue(state.addAccount(draft, apiKey: "fixture-old"))
        let a = try XCTUnwrap(state.accounts.first)
        let f = env.dataDirectory.appendingPathComponent("accounts.json")
        try FileManager.default.moveItem(at: f, to: f.appendingPathExtension("saved"))
        try FileManager.default.createDirectory(at: f, withIntermediateDirectories: false)
        XCTAssertFalse(state.updateAccount(a, newKey: "fixture-new"))
        CredentialStore.shared.resetCacheForTesting()
        XCTAssertEqual(state.lookupCredential(a.id).value, "fixture-old")
    }

    func testCannotReportSuccessWithoutVault() async throws {
        let env = try isolated()
        let state = AppState(environment: env)
        defer { state.stop() }
        try FileManager.default.createDirectory(at: env.dataDirectory.appendingPathComponent("credentials.vault.json"), withIntermediateDirectories: false)
        let saved = state.addAccount(APIAccount(name: "demo", provider: .deepseek), apiKey: "dummy")
        CredentialStore.shared.resetCacheForTesting()
        if saved, let account = state.accounts.first {
            XCTAssertEqual(state.lookupCredential(account.id).value, "dummy", "Reported success must survive a fresh read")
        }
        XCTAssertFalse(saved, "Do not accept a failed vault write")
    }

    func testMigrationFailurePreventsCredentialDeletion() async throws {
        let env = try isolated()
        let state = AppState(environment: env)
        defer { state.stop() }
        XCTAssertTrue(state.addAccount(APIAccount(name: "test", provider: .deepseek), apiKey: "fixture"))
        let account = try XCTUnwrap(state.accounts.first)
        try Data("occupied".utf8).write(to: env.dataDirectory.appendingPathComponent("Backups"))
        state.runMigrationForTesting()
        XCTAssertTrue(state.blockedByMigrationFailure)
        state.deleteAccount(account)
        CredentialStore.shared.resetCacheForTesting()
        XCTAssertEqual(state.lookupCredential(account.id).value, "fixture")
        XCTAssertEqual(state.accounts.count, 1)
    }

    func testRefreshMustNotRunInBlockedState() async throws {
        let env = try isolated()
        let state = AppState(environment: env)
        defer { state.stop() }
        try Data("occupied".utf8).write(to: env.dataDirectory.appendingPathComponent("Backups"))
        state.runMigrationForTesting()
        XCTAssertTrue(state.blockedByMigrationFailure)
        state.replaceAccountsForTesting([APIAccount(name: "demo", provider: .codex)])
        state.testOutcomeProvider = { _ in .percent(remaining: 80, limitReached: false) }
        await state.refreshAll(source: .manual)
        XCTAssertEqual(state.requestCounter, 0)
    }

    func testOnlyWeeklyWindow() async throws {
        let state = AppState(environment: try isolated())
        defer { state.stop() }
        var cx = APIAccount(name: "demo", provider: .codex)
        let week = CodexRateWindow(usedPercent: 40, windowSeconds: 604800, resetsAt: nil)
        let usage = CodexUsage(planType: "test", primary: nil, secondary: week, credits: nil, limitReached: false, fetchedAt: Date())
        var balance = AccountBalance(accountID: cx.id, successAt: Date(), remainingPercent: 60)
        balance.codexUsage = usage
        state.setBalanceForTesting(balance, for: cx.id)
        cx.menuBarWindow = .secondary
        XCTAssertTrue(MenuBarTextBuilder.text(for: cx, state: state).contains("60%"), "Weekly must be visible")
        cx.menuBarWindow = .primary
        XCTAssertFalse(MenuBarTextBuilder.text(for: cx, state: state).contains("60%"), "Missing short period must not borrow the weekly value")
    }

    func testSmartUsesSelectedWindow() async throws {
        let state = AppState(environment: try isolated())
        defer { state.stop() }
        var cx = APIAccount(name: "demo", provider: .codex)
        cx.menuBarWindow = .primary
        let gr = APIAccount(name: "demo2", provider: .grok)
        state.replaceAccountsForTesting([cx,gr])
        let short = CodexRateWindow(usedPercent: 10, windowSeconds: 18000, resetsAt: nil)
        let week = CodexRateWindow(usedPercent: 98, windowSeconds: 604800, resetsAt: nil)
        var balance = AccountBalance(accountID: cx.id, successAt: Date(), remainingPercent: 2)
        balance.codexUsage = CodexUsage(planType: "test", primary: short, secondary: week, credits: nil, limitReached: false, fetchedAt: Date())
        state.setBalanceForTesting(balance, for: cx.id)
        let grWeek = GrokRateWindow(usedPercent: 90, windowSeconds: 604800, startsAt: nil, resetsAt: Date().addingTimeInterval(3600))
        var gb = AccountBalance(accountID: gr.id, successAt: Date(), remainingPercent: 10)
        gb.grokUsage = GrokUsage(windows: [grWeek], products: [], limitReached: false, fetchedAt: Date())
        state.setBalanceForTesting(gb, for: gr.id)
        XCTAssertTrue(MenuBarTextBuilder.text(for: cx, state: state).contains("90%"))
        XCTAssertEqual(state.menuBarAccountForDisplay()?.provider, .grok, "Selected CX 90%, GR 10%. Hidden weekly 2% must not affect smart selection.")
    }

    func testCarouselNotifiesObservers() async throws {
        let state = AppState(environment: try isolated(demo: true))
        defer { state.stop() }
        state.menuBarCarouselSeconds = 3
        state.setMenuBarMode(.carousel)
        let first = state.menuBarAccountForDisplay()?.id
        XCTAssertNotNil(first)
        var changes = 0
        let sub = state.objectWillChange.sink { changes += 1 }
        defer { sub.cancel() }
        try await Task.sleep(for: .milliseconds(3700))
        XCTAssertNotEqual(first, state.menuBarAccountForDisplay()?.id)
        XCTAssertGreaterThan(changes, 0, "Active item changed but SwiftUI received no state update")
    }
}

extension FollowupTests {
    func testNewCredentialsCannotInheritOldBalance() async throws {
        let state = AppState(environment: try isolated())
        defer { state.stop() }
        var draft = APIAccount(name: "demo", provider: .deepseek)
        draft.credentialKind = .apiKey
        XCTAssertTrue(state.addAccount(draft, apiKey: "fixture-old"))
        let a = try XCTUnwrap(state.accounts.first)
        state.testOutcomeProvider = { _ in .deepSeek(DeepSeekBalancePayload(isAvailable: true,
            balanceInfos: [DeepSeekBalanceInfo(currency:"CNY",totalBalance:100,grantedBalance:0,toppedUpBalance:100)])) }
        _ = await state.refresh(a)
        XCTAssertNotNil(state.balances[a.id]?.deepSeek)
        XCTAssertTrue(state.updateAccount(a, newKey: "fixture-new"))
        state.testOutcomeProvider = { _ in .failure(message: "invalid fixture key", requiresCredentialEdit: true) }
        _ = await state.refresh(a)
        XCTAssertNil(state.balances[a.id]?.deepSeek, "A different credential must not show money from the former account")
    }
}
