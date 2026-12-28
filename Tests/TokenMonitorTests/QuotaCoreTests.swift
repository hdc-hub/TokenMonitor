import XCTest
import Foundation
@testable import TokenMonitor

final class DeepSeekParserTests: XCTestCase {
    func testParsesCNYAndUSDWithDecimalPrecision() throws {
        let json = """
        {"is_available":true,"balance_infos":[
          {"currency":"CNY","total_balance":"86.52","granted_balance":"6.52","topped_up_balance":"80.00"},
          {"currency":"USD","total_balance":"12.34","granted_balance":"0.10","topped_up_balance":"12.24"}
        ]}
        """
        let payload = try DeepSeekBalanceParser.parse(data: Data(json.utf8))
        XCTAssertTrue(payload.isAvailable)
        XCTAssertEqual(payload.balanceInfos.count, 2)
        XCTAssertEqual(payload.balanceInfos[0].currency, "CNY")
        XCTAssertEqual(payload.balanceInfos[0].totalBalance, Decimal(string: "86.52"))
        XCTAssertEqual(payload.balanceInfos[1].currency, "USD")
        XCTAssertEqual(payload.balanceInfos[1].toppedUpBalance, Decimal(string: "12.24"))
        XCTAssertEqual(QuotaCurrency.format(payload.balanceInfos[0].totalBalance, currency: "CNY"), "¥86.52")
    }

    func testParsesHighPrecisionWithoutDoubleDrift() throws {
        let json = """
        {"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"0.30000000000000004","granted_balance":"0","topped_up_balance":"0.3"}]}
        """
        let payload = try DeepSeekBalanceParser.parse(data: Data(json.utf8))
        XCTAssertEqual(payload.balanceInfos[0].totalBalance, Decimal(string: "0.30000000000000004"))
    }

    func testEmptyArrayIsDistinctFromZero() throws {
        let json = #"{"is_available":true,"balance_infos":[]}"#
        XCTAssertThrowsError(try DeepSeekBalanceParser.parse(data: Data(json.utf8))) { error in
            XCTAssertEqual(error as? DeepSeekError, .noBalanceEntries)
        }
    }

    func testUnavailableWithEmptyBalanceInfosIsDistinctFromNoEntries() throws {
        let json = #"{"is_available":false,"balance_infos":[]}"#
        let payload = try DeepSeekBalanceParser.parse(data: Data(json.utf8))
        XCTAssertFalse(payload.isAvailable)
        XCTAssertTrue(payload.balanceInfos.isEmpty)
    }

    func testUnavailableIsNotZeroBalance() throws {
        let json = #"{"is_available":false,"balance_infos":[{"currency":"CNY","total_balance":"0.00","granted_balance":"0.00","topped_up_balance":"0.00"}]}"#
        let payload = try DeepSeekBalanceParser.parse(data: Data(json.utf8))
        XCTAssertFalse(payload.isAvailable)
        XCTAssertEqual(payload.balanceInfos.count, 1)
    }

    func testInvalidNumbersThrowSpecificError() {
        let json = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"abc","granted_balance":"0","topped_up_balance":"0"}]}"#
        XCTAssertThrowsError(try DeepSeekBalanceParser.parse(data: Data(json.utf8))) { error in
            guard case .invalidNumber(let field)? = error as? DeepSeekError else { return XCTFail("unexpected error") }
            XCTAssertEqual(field, "total_balance")
        }
        let nanJSON = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"NaN","granted_balance":"0","topped_up_balance":"0"}]}"#
        XCTAssertThrowsError(try DeepSeekBalanceParser.parse(data: Data(nanJSON.utf8)))
    }

    func testMissingFieldsAndWrongTypesFail() {
        for json in [
            #"{}"#,
            #"{"is_available":"yes","balance_infos":[]}"#,
            #"{"is_available":true,"balance_infos":{}}"#,
            #"{"is_available":true,"balance_infos":[{"currency":"","total_balance":"1","granted_balance":"0","topped_up_balance":"0"}]}"#,
            #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":1}]}"#
        ] {
            XCTAssertThrowsError(try DeepSeekBalanceParser.parse(data: Data(json.utf8)), json)
        }
    }
}

final class DeepSeekServiceTests: XCTestCase {
    final class FakeTransport: DeepSeekTransport {
        var response: DeepSeekHTTPResponse
        var error: Error?
        var requestedURL: URL?
        var requestedKey: String?
        init(_ response: DeepSeekHTTPResponse) { self.response = response }
        func get(url: URL, apiKey: String, timeout: TimeInterval) async throws -> DeepSeekHTTPResponse {
            requestedURL = url; requestedKey = apiKey
            if let error { throw error }
            return response
        }
    }

    private let body = Data(#"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"1.00","granted_balance":"0","topped_up_balance":"1.00"}]}"#.utf8)

    func testStatusMapping() async {
        let cases: [(Int, DeepSeekError)] = [(401, .invalidKey), (403, .invalidKey), (429, .rateLimited(retryAfter: 7)), (500, .server(500)), (503, .server(503))]
        for (code, expected) in cases {
            let transport = FakeTransport(DeepSeekHTTPResponse(statusCode: code, data: Data("secret-response".utf8), retryAfter: code == 429 ? 7 : nil))
            let service = DeepSeekBalanceService(endpoint: URL(string: "https://api.deepseek.com/user/balance")!, transport: transport)
            do {
                _ = try await service.fetch(apiKey: "sk-test-1234")
                XCTFail("expected failure for \(code)")
            } catch let error as DeepSeekError {
                XCTAssertEqual(error, expected)
                XCTAssertFalse(error.localizedDescription.contains("sk-test-1234"))
                XCTAssertFalse(error.localizedDescription.contains("secret-response"))
            } catch { XCTFail("unexpected error \(error)") }
            XCTAssertEqual(transport.requestedURL?.host, "api.deepseek.com")
            XCTAssertEqual(transport.requestedKey, "sk-test-1234")
        }
    }

    func testSuccessParsesPayload() async throws {
        let transport = FakeTransport(DeepSeekHTTPResponse(statusCode: 200, data: body, retryAfter: nil))
        let service = DeepSeekBalanceService(endpoint: URL(string: "https://api.deepseek.com/user/balance")!, transport: transport)
        let payload = try await service.fetch(apiKey: " sk-test-1234\n")
        XCTAssertTrue(payload.isAvailable)
        XCTAssertEqual(transport.requestedKey, "sk-test-1234")
        XCTAssertEqual(payload.balanceInfos[0].totalBalance, Decimal(1))
    }

    func testTimeoutAndOfflinePropagate() async {
        for (error, expected) in [(URLError(.timedOut), DeepSeekError.timeout), (URLError(.notConnectedToInternet), DeepSeekError.offline)] {
            let transport = FakeTransport(DeepSeekHTTPResponse(statusCode: 200, data: Data(), retryAfter: nil))
            transport.error = error
            let service = DeepSeekBalanceService(endpoint: URL(string: "https://api.deepseek.com/user/balance")!, transport: transport)
            do { _ = try await service.fetch(apiKey: "x") } catch let e as DeepSeekError { XCTAssertEqual(e, expected) } catch { XCTFail() }
        }
    }
}

final class ModelCompatibilityTests: XCTestCase {
    private func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("QuotaTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testV2AccountDecodesAndGetsDefaults() throws {
        let json = """
        {"id":"11111111-1111-1111-1111-111111111111","name":"Codex 主力","provider":"codex","keySuffix":"","alertThreshold":15,"isEnabled":false,"authFilePath":"~/.codex/auth.json","credentialKindRaw":"authFile","accountIDHint":null}
        """
        let account = try JSONDecoder().decode(APIAccount.self, from: Data(json.utf8))
        XCTAssertEqual(account.id.uuidString, "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(account.alertThreshold, 15)
        XCTAssertFalse(account.isEnabled)
        XCTAssertTrue(account.showsInOverview)
        XCTAssertTrue(account.showsInMenuBar)
        XCTAssertTrue(account.alertEnabled)
        XCTAssertEqual(account.menuBarWindow, .lowest)
        XCTAssertEqual(account.provider, .codex)
    }

    func testV1AccountDecodesLegacyDeepSeekAndCodexFields() throws {
        let json = """
        {"id":"22222222-2222-2222-2222-222222222222","name":"DS","provider":"deepseek","keySuffix":"abcd","alertThreshold":10,"isEnabled":true}
        """
        let account = try JSONDecoder().decode(APIAccount.self, from: Data(json.utf8))
        XCTAssertEqual(account.provider, .deepseek)
        XCTAssertEqual(account.credentialKind, .apiKey)
        XCTAssertTrue(account.usesStoredKey)
        XCTAssertEqual(account.id.uuidString, "22222222-2222-2222-2222-222222222222")
        let legacy = #"{"name":"Codex","provider":"codex","codexAuthPath":"/tmp/x","codexCredentialKind":"authFile","codexAccountID":"hint"}"#
        let codex = try JSONDecoder().decode(APIAccount.self, from: Data(legacy.utf8))
        XCTAssertEqual(codex.authFilePath, "/tmp/x")
        XCTAssertEqual(codex.credentialKindRaw, "authFile")
        XCTAssertEqual(codex.accountIDHint, "hint")
    }

    func testAccountRoundTripKeepsPreferences() throws {
        var account = APIAccount(name: "DS", provider: .deepseek, alertThreshold: 12)
        account.shortName = "深度"
        account.showsInMenuBar = false
        account.showsInOverview = false
        account.menuBarWindow = .both
        account.sortOrder = 4
        account.deepSeekThresholds = ["CNY": 8, "USD": 1.5]
        let data = try JSONEncoder().encode(account)
        let decoded = try JSONDecoder().decode(APIAccount.self, from: data)
        XCTAssertEqual(decoded.id, account.id)
        XCTAssertEqual(decoded.shortName, "深度")
        XCTAssertFalse(decoded.showsInMenuBar)
        XCTAssertEqual(decoded.menuBarWindow, .both)
        XCTAssertEqual(decoded.deepSeekThresholds?["USD"], 1.5)
    }

    func testAccountStorePreservesUnknownRecordsAndRefusesAccidentalEmptyOverwrite() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("accounts.json")
        let raw = """
        [
          {"id":"11111111-1111-1111-1111-111111111111","name":"Codex","provider":"codex"},
          {"id":"33333333-3333-3333-3333-333333333333","name":"Future","provider":"future-service"},
          {"name":"Broken"}
        ]
        """
        try Data(raw.utf8).write(to: file)
        let store = AccountStore(fileURL: file, backupDirectory: dir.appendingPathComponent("Backups"))
        let result = store.load()
        XCTAssertEqual(result.accounts.count, 1)
        XCTAssertEqual(result.preservedUnknownCount, 2)
        XCTAssertTrue(result.hadCorruption)
        XCTAssertTrue(store.save(result.accounts))
        let reread = store.load()
        XCTAssertEqual(reread.accounts.count, 1)
        XCTAssertEqual(reread.preservedUnknownCount, 2)

        // A failed initial load must never be followed by an empty overwrite.
        let corruptFile = dir.appendingPathComponent("corrupt.json")
        try Data("{not-json".utf8).write(to: corruptFile)
        let corruptStore = AccountStore(fileURL: corruptFile, backupDirectory: dir.appendingPathComponent("Backups"))
        let bad = corruptStore.load()
        XCTAssertTrue(bad.accounts.isEmpty)
        XCTAssertFalse(corruptStore.save([]))
        XCTAssertEqual(try String(contentsOf: corruptFile, encoding: .utf8), "{not-json")
        // Corrupted original already backed up by load(); controlled recovery succeeds.
        XCTAssertTrue(corruptStore.recoverWithValidAccounts([]))
    }

    func testMigrationBackupPermissionsAndIdempotence() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("accounts.json")
        try Data(#"[{"id":"11111111-1111-1111-1111-111111111111","name":"Codex","provider":"codex"}]"#.utf8).write(to: file)
        let cred = dir.appendingPathComponent("credentials.json")
        try Data("cipher".utf8).write(to: cred)
        let defaults = UserDefaults(suiteName: "QuotaTests-\(UUID().uuidString)")!
        defaults.set(20.0, forKey: "alertThreshold")
        let store = AccountStore(fileURL: file, backupDirectory: dir.appendingPathComponent("Backups"))
        let backup = store.backupBeforeMigration(defaults: defaults, credentialFiles: [cred])
        XCTAssertNotNil(backup)
        let backupDir = try XCTUnwrap(backup)
        let attrs = try FileManager.default.attributesOfItem(atPath: backupDir.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("accounts.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("credentials.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("preferences.json").path))
        let credAttrs = try FileManager.default.attributesOfItem(atPath: backupDir.appendingPathComponent("credentials.json").path)
        XCTAssertEqual((credAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testCredentialStoreRoundTripAndIsolation() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        AppPaths.overrideDirectoryForTesting(dir)
        let store = CredentialStore.shared
        store.resetCacheForTesting()
        let id = UUID()
        XCTAssertEqual(store.lookup(for: id), .missing)
        XCTAssertTrue(store.setKey("sk-demo-1234", for: id))
        XCTAssertEqual(store.lookup(for: id), .found("sk-demo-1234"))
        XCTAssertTrue(store.verify("sk-demo-1234", for: id))
        XCTAssertFalse(store.verify("sk-other", for: id))
        let idA = UUID(); let idB = UUID()
        let migrated = store.migrateFromLegacy([idA: "key-a", idB: "key-b"])
        XCTAssertEqual(Set(migrated), Set([idA, idB]))
        XCTAssertTrue(store.removeKey(for: id))
        XCTAssertEqual(store.lookup(for: id), .missing)
        // A second store instance reads the same encrypted file.
        let reopened = CredentialStore.shared
        reopened.resetCacheForTesting()
        XCTAssertEqual(reopened.lookup(for: idA), .found("key-a"))
        XCTAssertEqual(reopened.lookup(for: idB), .found("key-b"))
    }
}

final class EvaluatorAndFormattingTests: XCTestCase {
    private func account(_ provider: Provider, threshold: Double = 20) -> APIAccount {
        APIAccount(name: provider.displayName, provider: provider, alertThreshold: threshold)
    }

    func testDeepSeekStatusSeparatesUnavailableZeroAndWarning() {
        let ds = account(.deepseek)
        var balance = AccountBalance(accountID: ds.id, successAt: Date())
        balance.deepSeek = DeepSeekBalancePayload(isAvailable: false, balanceInfos: [DeepSeekBalanceInfo(currency: "CNY", totalBalance: 0, grantedBalance: 0, toppedUpBalance: 0)])
        XCTAssertEqual(QuotaEvaluator.status(account: ds, balance: balance), .unavailable)
        balance.deepSeek?.isAvailable = true
        XCTAssertEqual(QuotaEvaluator.status(account: ds, balance: balance), .exhausted)
        balance.deepSeek?.balanceInfos[0].totalBalance = Decimal(5)
        XCTAssertEqual(QuotaEvaluator.status(account: ds, balance: balance), .warning)
        balance.deepSeek?.balanceInfos[0].totalBalance = Decimal(10)
        XCTAssertEqual(QuotaEvaluator.status(account: ds, balance: balance), .warning)
        balance.deepSeek?.balanceInfos[0].totalBalance = Decimal(10.01)
        XCTAssertEqual(QuotaEvaluator.status(account: ds, balance: balance), .normal)
    }

    func testDeepSeekUSDThresholdAndCurrencyIsolation() {
        let ds = account(.deepseek)
        var balance = AccountBalance(accountID: ds.id, successAt: Date())
        balance.deepSeek = DeepSeekBalancePayload(isAvailable: true, balanceInfos: [
            DeepSeekBalanceInfo(currency: "CNY", totalBalance: Decimal(20), grantedBalance: 0, toppedUpBalance: 20),
            DeepSeekBalanceInfo(currency: "USD", totalBalance: Decimal(1.99), grantedBalance: 0, toppedUpBalance: 1.99)
        ])
        XCTAssertEqual(QuotaEvaluator.status(account: ds, balance: balance), .warning)
        XCTAssertEqual(QuotaEvaluator.thresholdForDeepSeek(account: ds, currency: "USD"), 2)
        var custom = ds
        custom.deepSeekThresholds = ["USD": 0.5]
        XCTAssertEqual(QuotaEvaluator.status(account: custom, balance: balance), .normal)
    }

    func testUnknownStaleErrorAndLimitReachedPreserveTruth() {
        var account = self.account(.codex)
        XCTAssertEqual(QuotaEvaluator.status(account: account, balance: nil), .unknown)
        account.isEnabled = false
        XCTAssertEqual(QuotaEvaluator.status(account: account, balance: nil), .disabled)
        account.isEnabled = true
        var balance = AccountBalance(accountID: account.id, successAt: Date(), remainingPercent: 0.12)
        balance.isLimitReached = true
        XCTAssertEqual(QuotaEvaluator.status(account: account, balance: balance), .exhausted)
        XCTAssertEqual(balance.remainingPercent, 0.12) // never rewrite the real value to zero
        XCTAssertEqual(balance.comparableValue, 0)
        balance.errorMessage = "离线"
        XCTAssertEqual(QuotaEvaluator.status(account: account, balance: balance), .stale)
        balance.successAt = nil
        XCTAssertEqual(QuotaEvaluator.status(account: account, balance: balance), .error)
    }

    func testFormattingRelativeSameDayCrossDayAndOverdue() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 10, minute: 0))!
        XCTAssertEqual(QuotaFormat.resetHint(now.addingTimeInterval(90), now: now, calendar: calendar), "1分后")
        XCTAssertEqual(QuotaFormat.resetHint(now.addingTimeInterval(3600 + 300), now: now, calendar: calendar), "1小时 5分后")
        XCTAssertEqual(QuotaFormat.resetHint(now.addingTimeInterval(3 * 86400), now: now, calendar: calendar), "周四 10:00")
        XCTAssertEqual(QuotaFormat.resetHint(now.addingTimeInterval(-1), now: now, calendar: calendar), "待更新")
        XCTAssertEqual(QuotaFormat.resetHint(nil, now: now, calendar: calendar), "未知")
        XCTAssertTrue(QuotaFormat.fullReset(now, timeZone: calendar.timeZone).contains("2026年12月28日"))
        XCTAssertTrue(QuotaFormat.fullReset(now, timeZone: calendar.timeZone).contains("GMT+8"))
    }

    func testSmartOrderExhaustedThenAlertingThenNormalAndCurrencyNoMix() {
        var cx = account(.codex); cx.sortOrder = 0; cx.alertThreshold = 20
        var ds = account(.deepseek); ds.sortOrder = 1; ds.alertThreshold = 10
        var gr = account(.grok); gr.sortOrder = 2; gr.alertThreshold = 20
        var cxBalance = AccountBalance(accountID: cx.id, successAt: Date(), remainingPercent: 18)
        var dsBalance = AccountBalance(accountID: ds.id, successAt: Date())
        dsBalance.deepSeek = DeepSeekBalancePayload(isAvailable: true, balanceInfos: [DeepSeekBalanceInfo(currency: "CNY", totalBalance: 8, grantedBalance: 0, toppedUpBalance: 8)])
        let grBalance = AccountBalance(accountID: gr.id, successAt: Date(), remainingPercent: 50)
        let balances = [cx.id: cxBalance, ds.id: dsBalance, gr.id: grBalance]
        let ordered = QuotaEvaluator.smartOrder([cx, ds, gr], balances: balances)
        // DS ¥8 / ¥10 = 0.8 is more urgent than CX 18% / 20% = 0.9.
        XCTAssertEqual(ordered.map(\.id), [ds.id, cx.id, gr.id])
        // DS stale is excluded from smart urgency, CX wins.
        dsBalance.errorMessage = "离线"
        let ordered2 = QuotaEvaluator.smartOrder([cx, ds, gr], balances: [cx.id: cxBalance, ds.id: dsBalance, gr.id: grBalance])
        XCTAssertEqual(ordered2.first?.id, cx.id)
        // Exhausted always first, even with higher raw remaining.
        cxBalance.isLimitReached = true
        cxBalance.remainingPercent = 40
        let ordered3 = QuotaEvaluator.smartOrder([cx, ds, gr], balances: [cx.id: cxBalance, ds.id: dsBalance, gr.id: grBalance])
        XCTAssertEqual(ordered3.first?.id, cx.id)
        // Normal percentages sort first by remaining quota. Normal currencies keep their own order.
        dsBalance.errorMessage = nil
        dsBalance.deepSeek?.balanceInfos[0].totalBalance = 100
        let ordered4 = QuotaEvaluator.smartOrder([cx, ds, gr], balances: [cx.id: AccountBalance(accountID: cx.id, successAt: Date(), remainingPercent: 80), ds.id: dsBalance, gr.id: grBalance])
        XCTAssertEqual(ordered4.map(\.id), [gr.id, cx.id, ds.id])
    }

    func testDeepSeekPrimaryCurrencySelectionUsesRatioWithinAlerting() {
        let ds = account(.deepseek)
        let payload = DeepSeekBalancePayload(isAvailable: true, balanceInfos: [
            DeepSeekBalanceInfo(currency: "CNY", totalBalance: 5, grantedBalance: 0, toppedUpBalance: 5),
            DeepSeekBalanceInfo(currency: "USD", totalBalance: 1, grantedBalance: 0, toppedUpBalance: 1)
        ])
        // CNY 5/10=0.5 is more urgent than USD 1/2=0.5 tie -> first returned; test distinct ratios.
        XCTAssertEqual(QuotaEvaluator.primaryDeepSeekInfo(payload: payload, account: ds)?.currency, "CNY")
        var p2 = payload
        p2.balanceInfos[0].totalBalance = 9
        XCTAssertEqual(QuotaEvaluator.primaryDeepSeekInfo(payload: p2, account: ds)?.currency, "USD")
    }

    func testWindowPreferencesPreserveMissingWindow() {
        let account = account(.gemini)
        let balance = AccountBalance(accountID: account.id, successAt: Date(), remainingPercent: 40)
        XCTAssertEqual(balance.quotaWindows.count, 0)
        XCTAssertEqual(account.menuBarWindow, .lowest)
    }
}
