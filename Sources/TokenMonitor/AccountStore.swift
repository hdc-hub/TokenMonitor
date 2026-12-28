import Foundation
import SwiftUI

/// 账号列表的本地持久化（不含任何密钥，密钥在 CredentialStore）。
///
/// 3.0 的规则：
/// - 逐条解码，未知或损坏的记录保留原 JSON 对象并写回，绝不因为空列表覆盖旧数据；
/// - 首次写入前备份旧账号、旧偏好和凭据文件到隔离目录，权限 700/600；
/// - 写入后回读校验，成功后才标记迁移完成。
final class AccountStore {
    struct LoadResult {
        var accounts: [APIAccount]
        var preservedUnknownCount: Int
        var hadCorruption: Bool
        var rawData: Data?
    }

    let fileURL: URL
    private let backupDirectory: URL
    private let backupURL: URL
    private let unknownURL: URL
    private var preserved: [Any] = []
    /// 只有成功读取过旧文件（或文件本来不存在）时才允许用空列表覆盖磁盘。
    private var canOverwriteEmpty = false
    private(set) var isBlockedForWrite = false

    init(fileURL: URL = AppPaths.file("accounts.json"),
         backupDirectory: URL? = nil) {
        self.fileURL = fileURL
        self.backupDirectory = backupDirectory ?? AppPaths.dataDirectory.appendingPathComponent("Backups", isDirectory: true)
        self.backupURL = self.fileURL.appendingPathExtension("broken")
        self.unknownURL = AppPaths.file("accounts.unknown.json")
    }

    func load() -> LoadResult {
        preserved = []
        canOverwriteEmpty = false
        isBlockedForWrite = false
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: fileURL.path)) != nil {
                isBlockedForWrite = true
                return LoadResult(accounts: [], preservedUnknownCount: 0, hadCorruption: true, rawData: nil)
            }
            canOverwriteEmpty = true
            return LoadResult(accounts: [], preservedUnknownCount: 0, hadCorruption: false, rawData: nil)
        }
        catch {
            isBlockedForWrite = true
            DebugLog.write(.accountsSaveFailed)
            return LoadResult(accounts: [], preservedUnknownCount: 0, hadCorruption: true, rawData: nil)
        }
        guard let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            isBlockedForWrite = true
            DebugLog.write(.accountsSaveFailed)
            backup(data)
            return LoadResult(accounts: [], preservedUnknownCount: 0, hadCorruption: true, rawData: data)
        }

        var accounts: [APIAccount] = []
        var unknown: [Any] = []
        let decoder = JSONDecoder()
        for raw in rawArray {
            guard JSONSerialization.isValidJSONObject(raw), let objectData = try? JSONSerialization.data(withJSONObject: raw) else {
                unknown.append(raw)
                continue
            }
            if let account = try? decoder.decode(APIAccount.self, from: objectData) {
                accounts.append(account)
            } else {
                unknown.append(raw)
            }
        }
        preserved = unknown
        canOverwriteEmpty = true
        if !unknown.isEmpty {
            DebugLog.write(.accountsSaveFailed)
            backup(data)
            persistUnknown()
        }
        return LoadResult(accounts: accounts,
                          preservedUnknownCount: unknown.count,
                          hadCorruption: !unknown.isEmpty,
                          rawData: data)
    }

    /// 只在用户确认且磁盘上仍为损坏的账号列表时重建。
    @discardableResult
    func recoverWithValidAccounts(_ accounts: [APIAccount]) -> Bool {
        guard isBlockedForWrite, let data = try? Data(contentsOf: fileURL),
              !((try? JSONSerialization.jsonObject(with: data)) is [Any]),
              AppPaths.backupForRecovery(fileURL, original: data) else { return false }
        isBlockedForWrite = false
        canOverwriteEmpty = true
        let saved = save(accounts)
        isBlockedForWrite = !saved
        return saved
    }

    @discardableResult
    func save(_ accounts: [APIAccount]) -> Bool {
        guard !isBlockedForWrite else { return false }
        // 保护：读不到旧文件却试图保存空列表时，不覆盖磁盘上的未知内容。
        if accounts.isEmpty, preserved.isEmpty, !canOverwriteEmpty,
           FileManager.default.fileExists(atPath: fileURL.path) {
            DebugLog.write(.accountsSaveFailed)
            return false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var objects: [Any] = []
        for account in accounts {
            guard let data = try? encoder.encode(account),
                  let object = try? JSONSerialization.jsonObject(with: data) else {
                DebugLog.write(.accountsSaveFailed)
                return false
            }
            objects.append(object)
        }
        objects.append(contentsOf: preserved)
        guard let data = try? JSONSerialization.data(withJSONObject: objects,
                                                     options: [.prettyPrinted, .sortedKeys]) else {
            DebugLog.write(.accountsSaveFailed)
            return false
        }
        let ok = AppPaths.write(data, to: fileURL)
        if ok {
            // 回读校验：至少数量一致，且第一遍能解码。
            if let readBack = try? Data(contentsOf: fileURL),
               let decoded = try? JSONSerialization.jsonObject(with: readBack) as? [Any],
               decoded.count == objects.count {
                return true
            }
            DebugLog.write(.accountsSaveFailed)
            return false
        }
        return false
    }

    /// 首次升级时备份旧数据。备份目录 700、文件 600，且不进入仓库/交付包。
    @discardableResult
    func backupBeforeMigration(defaults: UserDefaults, credentialFiles: [URL]) -> URL? {
        let fm = FileManager.default
        let dir = backupDirectory.appendingPathComponent("v2.0.1-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            for url in [fileURL, unknownURL] + credentialFiles where fm.fileExists(atPath: url.path) {
                let dst = dir.appendingPathComponent(url.lastPathComponent)
                try fm.copyItem(at: url, to: dst)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
                guard let copied = try? Data(contentsOf: dst), copied == (try? Data(contentsOf: url)) else {
                    DebugLog.write(.migrationBackupFailed)
                    return nil
                }
            }
            // 备份偏好：只备份本应用域中已知键，不打包整个 plist 的其他内容。
            let keys = defaults.dictionaryRepresentation().keys.filter {
                !$0.hasPrefix("NS") && !$0.hasPrefix("Apple") && !$0.hasPrefix("WebKit")
            }
            var dict: [String: Any] = [:]
            for key in keys {
                guard let value = defaults.object(forKey: key) else { continue }
                if JSONSerialization.isValidJSONObject(["v": value]) { dict[key] = value }
                else if let string = value as? String { dict[key] = string }
            }
            let prefData = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
            let prefURL = dir.appendingPathComponent("preferences.json")
            try prefData.write(to: prefURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: prefURL.path)
            guard (try? Data(contentsOf: prefURL)) == prefData else {
                DebugLog.write(.migrationBackupFailed)
                return nil
            }
            return dir
        } catch {
            DebugLog.write(.migrationBackupFailed)
            return nil
        }
    }

    private func persistUnknown() {
        guard let data = try? JSONSerialization.data(withJSONObject: preserved,
                                                     options: [.prettyPrinted, .sortedKeys]) else { return }
        AppPaths.write(data, to: unknownURL)
    }

    private func backup(_ data: Data) {
        AppPaths.write(data, to: backupURL)
    }
}
