import XCTest
import Foundation
@testable import TokenMonitor

@MainActor
final class RepairRegressionTests: XCTestCase {
    private func tempDir(_ tag: String) -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaRepair-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testDemoModeHasNoSideEffectsAndForcesFakeService() async throws {
        let dir = tempDir("demo")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "QuotaRepair.demo.\(UUID().uuidString)"
        let env = AppEnvironment(isTest: false, isDemo: true, dataDirectory: dir, defaultsSuiteName: suite,
                                 disableNotifications: true, disableLoginItem: true, disableNetwork: true)
        AppPaths.overrideDirectoryForTesting(dir)
        let fake = dir.appendingPathComponent("synthetic.json")
        try Data(#"{"tokens":{"access_token":"synthetic-test-only"}}"#.utf8).write(to: fake)
        let state = AppState(environment: env)
        defer { state.stop() }
        var account = APIAccount(name: "fixture", provider: .codex)
        account.authFilePath = fake.path
        XCTAssertNil(state.codexAuthSummary(for: account))
        XCTAssertEqual(UserDefaults(suiteName: suite)!.object(forKey: "quotaMigrationVersion") as? Int, nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: DebugLog.location))
        let outcome = await state.fetchOutcomeForTesting(account)
        if case .failure(let message, _, _, _, _, _) = outcome {
            XCTAssertTrue(message.contains("模拟"))
        } else {
            XCTFail("demo mode must never call real services")
        }
    }

    func testNewlyAddedDisabledAccountPersistsAndMakesZeroRequests() async {
        let dir = tempDir("disabled")
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = AppEnvironment(isTest: false, isDemo: false, dataDirectory: dir,
                                 defaultsSuiteName: "QuotaRepair.disabled.\(UUID().uuidString)",
                                 disableNotifications: true, disableLoginItem: true, disableNetwork: true,
                                 skipLocalImport: true)
        AppPaths.overrideDirectoryForTesting(dir)
        let state = AppState(environment: env)
        defer { state.stop() }
        var account = APIAccount(name: "DS", provider: .deepseek, alertThreshold: 5)
        account.isEnabled = false
        account.alertEnabled = false
        account.showsInOverview = false
        account.showsInMenuBar = false
        account.shortName = "D"
        account.deepSeekThresholds = ["CNY": 3]
        XCTAssertTrue(state.addAccount(account, apiKey: "sk-fake-1234"))
        let loaded = state.accounts.first { $0.shortName == "D" }
        XCTAssertNotNil(loaded)
        XCTAssertFalse(loaded?.isEnabled ?? true)
        XCTAssertFalse(loaded?.alertEnabled ?? true)
        XCTAssertFalse(loaded?.showsInOverview ?? true)
        XCTAssertFalse(loaded?.showsInMenuBar ?? true)
        XCTAssertEqual(loaded?.deepSeekThresholds?["CNY"], 3)
        XCTAssertEqual(loaded?.alertThreshold, 5)
        XCTAssertEqual(state.requestCounter, 0)
        // Restart keeps all preferences.
        let restarted = AppState(environment: env)
        defer { restarted.stop() }
        let persisted = restarted.accounts.first { $0.shortName == "D" }
        XCTAssertEqual(persisted?.isEnabled, false)
        XCTAssertEqual(persisted?.showsInOverview, false)
        XCTAssertEqual(persisted?.deepSeekThresholds?["CNY"], 3)
    }

    func testDefaultOverviewShowsFourProvidersWithoutExpanding() {
        let dir = tempDir("four")
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = AppEnvironment(isTest: false, isDemo: true, dataDirectory: dir,
                                 defaultsSuiteName: "QuotaRepair.four.\(UUID().uuidString)",
                                 disableNotifications: true, disableLoginItem: true, disableNetwork: true)
        AppPaths.overrideDirectoryForTesting(dir)
        let state = AppState(environment: env)
        defer { state.stop() }
        let providers = state.orderedProviders()
        XCTAssertEqual(providers.count, 4)
        for provider in Provider.allCases {
            let representative = state.representativeAccount(of: provider)
            XCTAssertNotNil(representative, "\(provider.displayName) must have a representative account")
            let balance = state.balances[representative!.id]
            XCTAssertNotNil(balance)
            if provider == .deepseek {
                XCTAssertFalse(balance?.deepSeek?.balanceInfos.isEmpty ?? true)
            } else {
                // 4 services, 5 percentage windows + one DeepSeek balance line.
                XCTAssertFalse(balance?.quotaWindows.isEmpty ?? true)
            }
        }
        var totalWindows = 0
        for account in state.overviewAccounts where account.provider != .deepseek {
            totalWindows += state.balances[account.id]?.quotaWindows.count ?? 0
        }
        XCTAssertEqual(totalWindows, 5)
    }

    func testServerRateLimitExpiryAndNetworkRecovery() async {
        let env = AppEnvironment(isTest: true, isDemo: false,
                                 dataDirectory: tempDir("ratelimit"),
                                 defaultsSuiteName: "QuotaRepair.ratelimit.\(UUID().uuidString)",
                                 disableNotifications: true, disableLoginItem: true, disableNetwork: true)
        AppPaths.overrideDirectoryForTesting(env.dataDirectory)
        let state = AppState(environment: env)
        defer { state.stop() }
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        state.currentDateProvider = { clock }
        let account = APIAccount(name: "DS", provider: .deepseek)
        state.replaceAccountsForTesting([account])
        state.testOutcomeProvider = { _ in .failure(message: "429", retryAfter: 120) }
        await state.refreshAll(source: .manual)
        XCTAssertEqual(state.requestCounter, 1)
        // Simulated network recovery must not clear server-side Retry-After.
        state.setOfflineForTesting(true)
        state.setOfflineForTesting(false)
        await state.refreshAll(source: .manual)
        await state.refreshAll(source: .wake)
        await state.refreshAll(source: .automatic)
        XCTAssertEqual(state.requestCounter, 1)
        clock += 120
        state.testOutcomeProvider = { _ in .deepSeek(DeepSeekBalancePayload(isAvailable: true, balanceInfos: [
            DeepSeekBalanceInfo(currency: "CNY", totalBalance: 42, grantedBalance: 2, toppedUpBalance: 40)
        ])) }
        await state.refreshAll(source: .automatic)
        XCTAssertEqual(state.requestCounter, 2)
        XCTAssertEqual(state.balances[account.id]?.deepSeek?.balanceInfos.first?.totalBalance, 42)
    }

    func testFixedIntervalScheduleDoesNotSkipDueAccount() async {
        let env = AppEnvironment(isTest: true, isDemo: false,
                                 dataDirectory: tempDir("clock"),
                                 defaultsSuiteName: "QuotaRepair.clock.\(UUID().uuidString)",
                                 disableNotifications: true, disableLoginItem: true, disableNetwork: true)
        AppPaths.overrideDirectoryForTesting(env.dataDirectory)
        let state = AppState(environment: env)
        defer { state.stop() }
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        state.currentDateProvider = { clock }
        state.refreshIntervalMinutes = 5
        let account = APIAccount(name: "CX", provider: .codex)
        state.replaceAccountsForTesting([account])
        state.testOutcomeProvider = { _ in .percent(remaining: 60, limitReached: false) }
        await state.refreshAll(source: .manual)
        XCTAssertEqual(state.requestCounter, 1)
        let baseline = state.requestCounter
        clock += 299 // just before interval -> not due
        await state.refreshAll(source: .automatic)
        XCTAssertEqual(state.requestCounter, baseline)
        clock += 2 // past interval -> due even though tick is slightly early/late
        await state.refreshAll(source: .automatic)
        XCTAssertEqual(state.requestCounter, baseline + 1)
    }

    func testDiagnosticLogDisabledByDefaultAndCategoryOnly() throws {
        let dir = tempDir("log")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dirEnv = AppEnvironment(isTest: true, isDemo: false, dataDirectory: dir,
                                    defaultsSuiteName: "QuotaRepair.log.\(UUID().uuidString)",
                                    disableNotifications: true, disableLoginItem: true, disableNetwork: true)
        AppPaths.overrideDirectoryForTesting(dirEnv.dataDirectory)
        XCTAssertFalse(DebugLog.isEnabled)
        DebugLog.write(.refreshFailed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("debug.log").path))
    }
}
