import XCTest
import Foundation
@testable import TokenMonitor

@MainActor final class AcceptanceTests: XCTestCase {
    private func makeState(timer: Bool = false) throws -> AppState {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaAcceptance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AppPaths.overrideDirectoryForTesting(dir)
        let env = AppEnvironment(isTest: !timer, isDemo: false, dataDirectory: dir,
            defaultsSuiteName: "QuotaAcceptance." + UUID().uuidString,
            disableNotifications: true, disableLoginItem: true, disableNetwork: true, skipLocalImport: true)
        return AppState(environment: env)
    }

    private func sample(_ a: APIAccount, short: Double, week: Double, reverse: Bool = false) -> AccountBalance {
        let first = CodexRateWindow(usedPercent: 100-short, windowSeconds: 18000, resetsAt: Date().addingTimeInterval(600))
        let second = CodexRateWindow(usedPercent: 100-week, windowSeconds: 604800, resetsAt: Date().addingTimeInterval(86400))
        var b = AccountBalance(accountID: a.id, successAt: Date(), remainingPercent: min(short, week))
        b.codexUsage = CodexUsage(planType: "demo", primary: reverse ? second : first, secondary: reverse ? first : second, credits: nil, limitReached: false, fetchedAt: Date())
        return b
    }

    func testNoRetryStormOnTemporaryFailure() async throws {
        let s = try makeState(timer: true)
        defer { s.stop() }
        s.testOutcomeProvider = { _ in .failure(message: "mock timeout", temporary: true) }
        s.replaceAccountsForTesting([APIAccount(name:"test", provider:.deepseek)])
        await s.refreshAll(source:.manual)
        let delay = s.nextRefreshDelay(period: 300)
        try await Task.sleep(for: .milliseconds(2250))
        print("Temporary failure: delay=\(delay), attempts including first in 2.25s=\(s.requestCounter)")
        XCTAssertLessThanOrEqual(s.requestCounter, 2, "Repeated immediate automatic retries after temporary failure")
    }

    func testRateLimitWithoutHeader() async throws {
        let s = try makeState()
        defer { s.stop() }
        let err = DeepSeekError.rateLimited(retryAfter:nil)
        s.testOutcomeProvider = { _ in .failure(message: "429", temporary:err.isTemporary, retryAfter:err.retryAfter) }
        s.replaceAccountsForTesting([APIAccount(name:"test",provider:.deepseek)])
        await s.refreshAll(source:.manual)
        await s.refreshAll(source:.automatic)
        XCTAssertEqual(s.requestCounter,1,"Missing Retry-After needs a fallback cooldown")
    }

    func testReversedWindows() async throws {
        var a = APIAccount(name:"cx",provider:.codex)
        let b = sample(a,short:87,week:15,reverse:true)
        a.menuBarWindow = .primary
        XCTAssertEqual(QuotaEvaluator.selectedMenuBarWindows(account:a,balance:b).first?.remainingPercent,87)
        a.menuBarWindow = .secondary
        XCTAssertEqual(QuotaEvaluator.selectedMenuBarWindows(account:a,balance:b).first?.remainingPercent,15)
    }

    func testSelectedWindowMessage() async throws {
        let s = try makeState()
        defer { s.stop() }
        var a = APIAccount(name:"cx",provider:.codex)
        a.menuBarWindow = .primary
        s.setBalanceForTesting(sample(a,short:90,week:2),for:a.id)
        let message = MenuBarTextBuilder.accessibility(for:a,state:s)
        XCTAssertTrue(message.contains("90%"))
        XCTAssertFalse(message.contains("偏低"),message)
    }

    func testValidAheadOfStale() async throws {
        let s = try makeState()
        defer { s.stop() }
        var a = APIAccount(name:"old",provider:.codex)
        var b = APIAccount(name:"live",provider:.codex)
        a.sortOrder = 0
        b.sortOrder = 1
        var old = sample(a,short:60,week:70)
        old.errorMessage = "stale"
        s.replaceAccountsForTesting([a,b])
        s.setBalanceForTesting(old,for:a.id)
        s.setBalanceForTesting(sample(b,short:55,week:80),for:b.id)
        XCTAssertEqual(s.menuBarAccountForDisplay()?.name,"live")
    }

    func testOverviewIndependentFromMenu() async throws {
        let s = try makeState()
        defer { s.stop() }
        var a = APIAccount(name:"low short",provider:.codex)
        var b = APIAccount(name:"low weekly",provider:.codex)
        a.menuBarWindow = .primary
        b.menuBarWindow = .primary
        a.overviewWindow = .secondary
        b.overviewWindow = .secondary
        s.replaceAccountsForTesting([a,b])
        s.setBalanceForTesting(sample(a,short:12,week:80),for:a.id)
        s.setBalanceForTesting(sample(b,short:60,week:4),for:b.id)
        XCTAssertEqual(s.menuBarAccountForDisplay()?.name,"low short")
        XCTAssertEqual(s.representativeAccount(of:.codex)?.name,"low weekly")
    }

    func testPreserveUnreadableCredentials() async throws {
        let s = try makeState()
        defer { s.stop() }
        XCTAssertTrue(s.addAccount(APIAccount(name:"A",provider:.deepseek),apiKey:"fixture-a"))
        let url = s.environment.dataDirectory.appendingPathComponent("credentials.json")
        var broken = try Data(contentsOf:url)
        broken.removeLast()
        try broken.write(to:url)
        CredentialStore.shared.resetCacheForTesting()
        XCTAssertFalse(s.addAccount(APIAccount(name:"B",provider:.deepseek),apiKey:"fixture-b"))
        XCTAssertEqual(try Data(contentsOf:url),broken,"Do not overwrite a corrupted credential file")
    }
}
