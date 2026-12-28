import Foundation

/// 应用数据目录。
///
/// 3.0 继续使用 `~/Library/Application Support/Token查询/`，这样旧账号、凭据和日志
/// 在升级后仍能被找到。测试/演示模式可用 `QUOTA_DATA_DIR` 指向独立临时目录。
enum AppPaths {

    private static let lock = NSLock()
    private static var overrideDirectory: URL?

    private static let defaultDirectory: URL = {
        let env = ProcessInfo.processInfo.environment
        if let override = env["QUOTA_DATA_DIR"], !override.isEmpty {
            let dir = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("Token查询", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static var dataDirectory: URL {
        lock.lock(); defer { lock.unlock() }
        return overrideDirectory ?? defaultDirectory
    }

    /// 测试/演示专用：把后续 AppPaths.file 调用定向到临时目录。生产不调用。
    static func overrideDirectoryForTesting(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        overrideDirectory = url
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func clearOverrideForTesting() {
        lock.lock(); defer { lock.unlock() }
        overrideDirectory = nil
    }

    static func file(_ name: String) -> URL {
        dataDirectory.appendingPathComponent(name)
    }

    /// 给用户看的路径写法（真实路径里带用户名，没必要暴露）。
    static let displayPath = "~/Library/Application Support/Token查询"

    /// 重建前保留不可覆盖的副本。原件变化或备份无法回读时停止。
    static func backupForRecovery(_ url: URL, original: Data) -> Bool {
        let copy = url.appendingPathExtension("corrupted-\(UUID().uuidString)")
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              write(original, to: copy), (try? Data(contentsOf: copy)) == original,
              (try? Data(contentsOf: url)) == original else { return false }
        return true
    }

    /// 写入并收紧到 0600。`.atomic` 是「写临时文件再改名」，新文件权限跟 umask 走，
    /// 所以必须在写完后再设置一次权限。
    @discardableResult
    static func write(_ data: Data, to url: URL) -> Bool {
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: url.path)
            return true
        } catch {
            DebugLog.write(.accountsSaveFailed)
            return false
        }
    }
}

/// 运行时环境。必须在创建 AppState 和自动导入之前解析，测试模式不能探测真实凭据。
struct AppEnvironment {
    let isTest: Bool
    let isDemo: Bool
    let dataDirectory: URL
    let defaultsSuiteName: String?
    let disableNotifications: Bool
    let disableLoginItem: Bool
    let disableNetwork: Bool
    /// 仅测试：跳过本机凭据导入与启动刷新，但允许执行迁移逻辑。
    var skipLocalImport: Bool = false

    static var current: AppEnvironment {
        let env = ProcessInfo.processInfo.environment
        let test = env["QUOTA_TEST_MODE"] == "1"
        let bundleDemo = (Bundle.main.object(forInfoDictionaryKey: "QuotaDemo") as? Bool) == true
        let demo = env["QUOTA_DEMO"] == "1" || bundleDemo
        let isolated = test || demo
        // A direct SwiftPM binary (not inside a .app bundle) is a development diagnostic run.
        // It must never auto-import real local credentials; only the packaged app may do that.
        let bareExecutable = Bundle.main.bundlePath.hasSuffix(".app") == false
        let safeDirect = bareExecutable && !isolated
        let dataDirectory: URL
        if isolated {
            if let override = env["QUOTA_DATA_DIR"], !override.isEmpty {
                dataDirectory = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
            } else if demo {
                dataDirectory = URL(fileURLWithPath: "/tmp/quota-demo-data", isDirectory: true)
            } else {
                dataDirectory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Quota-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
            }
            try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            // 测试/演示绝不能触碰真实数据目录：在任何 AppPaths 访问之前设置进程级覆盖。
            AppPaths.overrideDirectoryForTesting(dataDirectory)
        } else {
            dataDirectory = AppPaths.dataDirectory
        }
        let suite = isolated ? (env["QUOTA_DEFAULTS_SUITE"] ?? (demo ? "Quota.demo.run" : "Quota.test.\(UUID().uuidString)")) : nil
        return AppEnvironment(isTest: test,
                              isDemo: demo,
                              dataDirectory: dataDirectory,
                              defaultsSuiteName: suite,
                              disableNotifications: isolated || safeDirect,
                              disableLoginItem: isolated || safeDirect,
                              disableNetwork: test || safeDirect,
                              skipLocalImport: safeDirect)
    }

    var defaults: UserDefaults {
        if let defaultsSuiteName, let suite = UserDefaults(suiteName: defaultsSuiteName) {
            return suite
        }
        return .standard
    }
}
