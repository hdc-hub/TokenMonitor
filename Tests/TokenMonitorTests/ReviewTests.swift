import XCTest
import Foundation
@testable import TokenMonitor
@MainActor final class ReviewTests: XCTestCase {
 func testPinnedAfterRestart() async throws {
 let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
 try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
 let file = dir.appendingPathComponent("accounts.json")
 try Data(#"[{"id":"22222222-2222-2222-2222-222222222222","name":"Codex","provider":"codex"}]"#.utf8).write(to: file)
 let suite = "QuotaReview."+UUID().uuidString
 let defaults = UserDefaults(suiteName:suite)!
 defaults.set(0,forKey:"menuBarRotateSeconds")
 defaults.set("codex",forKey:"menuBarPinnedProvider")
 let env = AppEnvironment(isTest:false,isDemo:false,dataDirectory:dir,defaultsSuiteName:suite,disableNotifications:true,disableLoginItem:true,disableNetwork:true,skipLocalImport:true)
 AppPaths.overrideDirectoryForTesting(dir)
 let a = AppState(environment:env)
 XCTAssertEqual(a.menuBarMode,.fixed)
 a.stop()
 let b = AppState(environment:env)
 defer {b.stop()}
 XCTAssertEqual(b.menuBarMode,.fixed)
 XCTAssertEqual(b.menuBarFixedAccountID,a.menuBarFixedAccountID)
 }
 func testServerCooldown() async {
 let env = AppEnvironment(isTest:true,isDemo:false,dataDirectory:FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),defaultsSuiteName:"QuotaReview."+UUID().uuidString,disableNotifications:true,disableLoginItem:true,disableNetwork:true)
 let s = AppState(environment:env)
 defer {s.stop()}
 let a = APIAccount(name:"fake",provider:.deepseek)
 s.replaceAccountsForTesting([a])
 s.testOutcomeProvider = { _ in .failure(message:"429",retryAfter:120) }
 await s.refreshAll(source:.manual)
 await s.refreshAll(source:.automatic)
 XCTAssertEqual(s.requestCounter,1)
 await s.refreshAll(source:.manual)
 XCTAssertEqual(s.requestCounter,1)
 await s.refreshAll(source:.wake)
 XCTAssertEqual(s.requestCounter,1)
 }
 func testMalformedAmount() throws {
 let data = Data(#"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"12oops","granted_balance":"0","topped_up_balance":"12"}]}"#.utf8)
 XCTAssertThrowsError(try DeepSeekBalanceParser.parse(data:data))
 }
}

extension ReviewTests {
 func testDemoDoesNotLoadAuthFile() async throws {
 let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
 try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:true)
 let fake = dir.appendingPathComponent("synthetic.json")
 try Data(#"{"tokens":{"access_token":"synthetic-test-only"}}"#.utf8).write(to:fake)
 let env = AppEnvironment(isTest:false,isDemo:true,dataDirectory:dir,defaultsSuiteName:"QuotaReview."+UUID().uuidString,disableNotifications:true,disableLoginItem:true,disableNetwork:true)
 let s = AppState(environment:env)
 defer {s.stop()}
 var a = APIAccount(name:"fixture",provider:.codex)
 a.authFilePath = fake.path
 XCTAssertNotNil(CodexAuthStore.load(from:fake))
 XCTAssertTrue(s.codexAuthSummary(for:a) == nil, "Demo must ignore authentication files")
 }
}
