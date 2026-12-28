import XCTest
import Foundation
@testable import TokenMonitor

@MainActor final class IndependentTests: XCTestCase {
    private func makeState(timer: Bool = false) throws -> AppState {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaAcceptance-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AppPaths.overrideDirectoryForTesting(dir)
        let env = AppEnvironment(isTest: !timer, isDemo: false, dataDirectory: dir,
            defaultsSuiteName: "QuotaAcceptance." + UUID().uuidString,
            disableNotifications: true, disableLoginItem: true, disableNetwork: !timer, skipLocalImport: true)
        return AppState(environment: env)
    }

    private func sample(_ a: APIAccount, short: Double, week: Double, reverse: Bool = false) -> AccountBalance {
        let first = CodexRateWindow(usedPercent: 100-short, windowSeconds: 18000, resetsAt: Date().addingTimeInterval(600))
        let second = CodexRateWindow(usedPercent: 100-week, windowSeconds: 604800, resetsAt: Date().addingTimeInterval(86400))
        var b = AccountBalance(accountID: a.id, successAt: Date(), remainingPercent: min(short, week))
        b.codexUsage = CodexUsage(planType: "demo", primary: reverse ? second : first, secondary: reverse ? first : second, credits: nil, limitReached: false, fetchedAt: Date())
        return b
    }

    private func active(_ s: AppState) -> Bool {
        s.hasRefreshTimer
    }
    func testTimerLive() async throws {
        let s = try makeState(timer:true)
        defer { s.stop() }
        s.testOutcomeProvider = { _ in .failure(message:"mock timeout",temporary:true) }
        s.replaceAccountsForTesting([APIAccount(name:"fixture",provider:.deepseek)])
        await s.refreshAll(source:.manual)
        let delay = s.nextRefreshDelay(period:300)
        XCTAssertTrue(active(s))
        XCTAssertEqual(s.requestCounter,1)
        try await Task.sleep(for:.milliseconds(2250))
        XCTAssertTrue(active(s))
        XCTAssertEqual(s.requestCounter,1)
        XCTAssertGreaterThan(delay,28)
    }
    func testHidden() async throws {
        let s = try makeState(timer:true)
        defer { s.stop() }
        s.testOutcomeProvider = { _ in .failure(message:"mock timeout",temporary:true) }
        var a = APIAccount(name:"fixture",provider:.deepseek)
        a.showsInMenuBar=false
        a.showsInOverview=false
        s.replaceAccountsForTesting([a])
        await s.refreshAll(source:.manual)
        XCTAssertEqual(s.requestCounter,1)
        XCTAssertTrue(active(s),"Hidden enabled account lost timer")
    }
    func testReenable() async throws {
        let s = try makeState(timer:true)
        defer { s.stop() }
        s.testOutcomeProvider = { _ in .failure(message:"mock timeout",temporary:true) }
        var a = APIAccount(name:"fixture",provider:.deepseek)
        a.isEnabled=false
        s.replaceAccountsForTesting([a])
        s.restartTimer()
        XCTAssertFalse(active(s))
        s.setAccountEnabled(a,enabled:true)
        XCTAssertTrue(s.accounts.first?.isEnabled == true)
        XCTAssertTrue(active(s),"First re-enabled account has no timer")
    }
    func testSuccessResets() async throws {
        let s = try makeState()
        defer { s.stop() }
        s.replaceAccountsForTesting([APIAccount(name:"fixture",provider:.codex)])
        s.testOutcomeProvider = { _ in .failure(message:"mock timeout",temporary:true) }
        await s.refreshAll(source:.manual)
        let d = s.nextRefreshDelay(period:300)
        s.testOutcomeProvider = { _ in .percent(remaining:70,limitReached:false) }
        await s.refreshAll(source:.manual)
        s.testOutcomeProvider = { _ in .failure(message:"mock timeout",temporary:true) }
        await s.refreshAll(source:.manual)
        XCTAssertEqual(s.requestCounter,3)
        XCTAssertEqual(s.nextRefreshDelay(period:300),d,accuracy:1)
    }
    func testNormalPriority() async throws {
        let s = try makeState()
        defer { s.stop() }
        var a = APIAccount(name:"90",provider:.codex)
        var b = APIAccount(name:"35",provider:.codex)
        a.sortOrder=0
        b.sortOrder=1
        s.replaceAccountsForTesting([a,b])
        s.setBalanceForTesting(sample(a,short:90,week:94),for:a.id)
        s.setBalanceForTesting(sample(b,short:35,week:67),for:b.id)
        XCTAssertEqual(s.menuBarAccountForDisplay()?.name,"35")
    }
    func testMissingShort() async throws {
        var a = APIAccount(name:"fixture",provider:.codex)
        a.menuBarWindow = .primary
        let w=CodexRateWindow(usedPercent:98,windowSeconds:604800,resetsAt:nil)
        var b=AccountBalance(accountID:a.id,successAt:Date(),remainingPercent:2)
        b.codexUsage=CodexUsage(planType:"demo",primary:nil,secondary:w,credits:nil,limitReached:false,fetchedAt:Date())
        let sel=QuotaEvaluator.selectedMenuBarWindows(account:a,balance:b)
        XCTAssertTrue(sel.isEmpty)
        XCTAssertEqual(QuotaEvaluator.comparable(account:a,balance:b),.none)
        XCTAssertEqual(QuotaEvaluator.status(account:a,balance:b),.unknown)
    }
    func testOverviewRows() async throws {
        let state = try makeState()
        defer { state.stop() }
        var a = APIAccount(name:"fixture",provider:.codex)
        a.menuBarWindow = .primary
        a.overviewWindow = .secondary
        state.replaceAccountsForTesting([a])
        state.setBalanceForTesting(sample(a,short:90,week:2),for:a.id)
        let rep = try XCTUnwrap(state.representativeAccount(of:.codex))
        XCTAssertEqual(state.overviewWindows(for:rep).map(\.remainingPercent), [2])
        XCTAssertEqual(state.overviewStatus(for:rep),.warning)
        XCTAssertEqual(state.status(for:rep),.normal)
        XCTAssertGreaterThan(try XCTUnwrap(state.overviewReset(for:rep)), try XCTUnwrap(state.menuBarReset(for:rep)))
        a.menuBarWindow = .both
        XCTAssertEqual(state.overviewWindows(for:a).map(\.remainingPercent), [2])
        a.overviewWindow = nil
        XCTAssertEqual(state.overviewWindows(for:a).map(\.remainingPercent), [90,2])
        XCTAssertEqual(state.overviewReset(for:a),state.menuBarReset(for:a))
    }

    func testHiddenTimerActuallyFires() async throws {
        let s = try makeState(timer:true)
        defer { s.stop() }
        s.testOutcomeProvider = { _ in .percent(remaining:70,limitReached:false) }
        var a = APIAccount(name:"hidden",provider:.codex)
        a.showsInMenuBar = false
        a.showsInOverview = false
        a.isEnabled = false
        s.replaceAccountsForTesting([a])
        s.setAccountEnabled(a,enabled:true)
        for _ in 0..<40 where s.requestCounter == 0 { try await Task.sleep(for:.milliseconds(50)) }
        XCTAssertEqual(s.requestCounter,1)
        XCTAssertTrue(s.hasRefreshTimer)
        s.setAccountEnabled(a,enabled:false)
        XCTAssertFalse(s.hasRefreshTimer)
    }

    func testNotificationUsesLowestAcrossWindows() async throws {
        var sent: [String] = []
        let alerts = AlertEngine(notificationSink: { sent.append($0) })
        var a = APIAccount(name:"fixture",provider:.codex)
        a.menuBarWindow = .primary
        a.overviewWindow = .primary
        let b = sample(a,short:90,week:2)
        alerts.evaluate(account:a,balance:b,enabled:true)
        alerts.evaluate(account:a,balance:b,enabled:true)
        XCTAssertEqual(sent.count,1)
        XCTAssertTrue(sent.first?.contains("2%") == true)
    }
}

extension IndependentTests {
    func testOfflineReconnectWith429() async throws {
        let s = try makeState(timer:true)
        defer { s.stop() }
        s.testOutcomeProvider = { _ in
            let e = DeepSeekError.rateLimited(retryAfter:nil)
            return .failure(message:e.errorDescription ?? "err",temporary:e.isTemporary,retryAfter:e.retryAfter)
        }
        s.replaceAccountsForTesting([APIAccount(name:"fixture",provider:.deepseek)])
        await s.refreshAll(source:.manual)
        s.setOnline(false)
        XCTAssertFalse(active(s))
        s.setOnline(true)
        for src in [RefreshSource.manual,.automatic,.wake] {
            await s.refreshAll(source:src)
        }
        try await Task.sleep(for:.milliseconds(150))
        XCTAssertTrue(active(s))
        XCTAssertEqual(s.requestCounter,1)
        XCTAssertEqual(s.nextRefreshDelay(period:300),60,accuracy:1)
    }
    func testAccountStoreReload() async throws {
        let s = try makeState()
        defer { s.stop() }
        let url = s.environment.dataDirectory.appendingPathComponent("isolated-accounts.json")
        let store = AccountStore(fileURL:url)
        try Data("{broken".utf8).write(to:url)
        XCTAssertTrue(store.load().hadCorruption)
        XCTAssertFalse(store.save([APIAccount(name:"fixture",provider:.deepseek)]))
        XCTAssertEqual(try Data(contentsOf:url),Data("{broken".utf8))
        try Data("[]".utf8).write(to:url)
        XCTAssertFalse(store.load().hadCorruption)
        XCTAssertTrue(store.save([APIAccount(name:"fixture",provider:.deepseek)]),"Valid reload on same instance still blocks writes")
    }
}

extension IndependentTests {
    func testRepairAfterExternalRestorePreservesData() async throws {
        let first = try makeState()
        let env = first.environment
        first.stop()
        let url = env.dataDirectory.appendingPathComponent("accounts.json")
        let broken = Data("broken".utf8)
        try broken.write(to:url)
        let state = AppState(environment:env)
        defer { state.stop() }
        XCTAssertEqual(state.storageIssue,.accounts)
        XCTAssertFalse(state.addAccount(APIAccount(name:"blocked",provider:.codex)))
        XCTAssertEqual(try Data(contentsOf:url),broken)
        let restored = APIAccount(name:"restored",provider:.codex)
        let updated = try JSONEncoder().encode([restored])
        try updated.write(to:url)
        state.repairStorage(.accounts,rebuild:true)
        XCTAssertEqual(try Data(contentsOf:url),updated)
        XCTAssertEqual(state.storageIssue,.accounts)
        state.repairStorage(.accounts)
        XCTAssertNil(state.storageIssue)
        XCTAssertEqual(state.accounts.first?.id,restored.id)
        XCTAssertTrue(state.saveAccounts())
    }

    func testUnreadableStoreRemainsBlocked() async throws {
        let first = try makeState()
        let env = first.environment
        first.stop()
        let url = env.dataDirectory.appendingPathComponent("accounts.json")
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
        let state = AppState(environment:env)
        defer { state.stop() }
        XCTAssertEqual(state.storageIssue,.accounts)
        state.repairStorage(.accounts,rebuild:true)
        XCTAssertEqual(state.storageIssue,.accounts)
        XCTAssertTrue(try url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true)
        XCTAssertFalse(state.saveAccounts())
    }

    func testRestoredCredentialsRequireNoReset() async throws {
        let first = try makeState()
        let env = first.environment
        XCTAssertTrue(first.addAccount(APIAccount(name:"fixture",provider:.deepseek),apiKey:"fixture-only"))
        let id = try XCTUnwrap(first.accounts.first?.id)
        first.stop()
        let url = env.dataDirectory.appendingPathComponent("credentials.json")
        let original = try Data(contentsOf:url)
        try Data("{".utf8).write(to:url)
        CredentialStore.shared.resetCacheForTesting()
        let state = AppState(environment:env)
        defer { state.stop() }
        XCTAssertEqual(state.storageIssue,.credentials)
        try original.write(to:url)
        state.repairStorage(.credentials,rebuild:true)
        XCTAssertEqual(try Data(contentsOf:url),original)
        state.repairStorage(.credentials)
        XCTAssertNil(state.storageIssue)
        XCTAssertEqual(state.lookupCredential(id).value,"fixture-only")
    }

    func testNormalAmountsKeepOrderAfterPercentages() async throws {
        let a = APIAccount(name:"a",provider:.deepseek)
        let b = APIAccount(name:"b",provider:.deepseek)
        let c = APIAccount(name:"c",provider:.codex)
        func amount(_ account: APIAccount, _ n: Decimal) -> AccountBalance {
            var value = AccountBalance(accountID:account.id,successAt:Date())
            value.deepSeek = DeepSeekBalancePayload(isAvailable:true,balanceInfos:[
                DeepSeekBalanceInfo(currency:"CNY",totalBalance:n,grantedBalance:0,toppedUpBalance:n)])
            return value
        }
        let order = QuotaEvaluator.smartOrder([a,c,b],balances:[
            a.id:amount(a,100),b.id:amount(b,30),c.id:sample(c,short:70,week:90)])
        XCTAssertEqual(order.map(\.id),[c.id,a.id,b.id])
    }
}
