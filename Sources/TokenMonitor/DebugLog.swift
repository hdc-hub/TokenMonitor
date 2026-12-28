import Foundation
import os

/// 轻量诊断日志。
///
/// 默认关闭文件诊断（默认仅系统 Logger，且发布版不输出详细内容）；用户可在「关于」
/// 中启用文件日志。绝不写入账号名称、凭据、请求头、账号 UUID 或未经清洗的错误文本。
enum DebugLog {
    private static let logger = Logger(subsystem: "com.hdc.tokenmonitor", category: "diagnostics")
    private static let lock = NSLock()
    private static let maxBytes = 128 * 1024
    private static let fileLogEnabledKey = "diagnosticFileLogEnabled"

    private static var url: URL { AppPaths.file("debug.log") }

    static var isEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["QUOTA_DISABLE_FILE_LOG"] == "1" { return false }
        if env["QUOTA_TEST_MODE"] == "1" || env["QUOTA_DEMO"] == "1" { return false }
        let defaults = AppEnvironment.current.defaults
        return defaults.object(forKey: fileLogEnabledKey) as? Bool == true
    }

    static func setFileLogEnabled(_ enabled: Bool) {
        AppEnvironment.current.defaults.set(enabled, forKey: fileLogEnabledKey)
        if !enabled { clear() }
    }

    /// 记录纯类别化事件；不接收用户账户名、错误详情或原始服务响应。
    static func write(_ category: DebugCategory) {
        #if DEBUG
        logger.debug("\(category.rawValue, privacy: .public)")
        #endif
        guard isEnabled else { return }
        lock.lock()
        defer { lock.unlock() }
        rotateIfNeeded()
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(category.rawValue)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// 超过上限就截断到最近一半，避免日志无限增长。
    private static func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber, size.intValue > maxBytes,
              let data = try? Data(contentsOf: url) else { return }
        let tail = data.suffix(maxBytes / 2)
        try? tail.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url)
    }

    static var location: String { url.path }
}

/// 允许写入文件日志的固定事件类别。没有自由文本参数，避免隐私泄漏。
enum DebugCategory: String {
    case startup = "startup"
    case migrationBackupCreated = "migration.backup_created"
    case migrationBackupFailed = "migration.backup_failed"
    case migrationCompleted = "migration.completed"
    case migrationWriteFailed = "migration.write_failed"
    case accountsSaved = "accounts.saved"
    case accountsSaveFailed = "accounts.save_failed"
    case credentialsSaved = "credentials.saved"
    case credentialsSaveFailed = "credentials.save_failed"
    case refreshStarted = "refresh.started"
    case refreshSucceeded = "refresh.succeeded"
    case refreshFailed = "refresh.failed"
    case rateLimited = "refresh.rate_limited"
    case credentialReentryRequired = "credentials.reentry_required"
    case grokTokenRefreshed = "grok.token_refreshed"
}
