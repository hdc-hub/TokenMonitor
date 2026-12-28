import Foundation

/// DeepSeek 官方余额查询。
///
/// 只访问 `https://api.deepseek.com/user/balance`，不会发送模型请求，也不会把 Key
/// 放进错误消息或日志。金额使用 `Decimal` 解析与比较，按币种独立保存。
enum DeepSeekBalanceParser {
    static func parse(data: Data) throws -> DeepSeekBalancePayload {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw DeepSeekError.decoding
        }
        guard let object = root as? [String: Any],
              let available = object["is_available"] as? Bool else {
            throw DeepSeekError.decoding
        }
        guard let rawInfos = object["balance_infos"] as? [Any] else {
            throw DeepSeekError.decoding
        }
        var infos: [DeepSeekBalanceInfo] = []
        for raw in rawInfos {
            guard let dict = raw as? [String: Any],
                  let currency = dict["currency"] as? String,
                  !currency.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DeepSeekError.decoding
            }
            let total = try decimal(dict["total_balance"], field: "total_balance")
            let granted = try decimal(dict["granted_balance"], field: "granted_balance")
            let toppedUp = try decimal(dict["topped_up_balance"], field: "topped_up_balance")
            infos.append(DeepSeekBalanceInfo(currency: currency.uppercased(),
                                             totalBalance: total,
                                             grantedBalance: granted,
                                             toppedUpBalance: toppedUp))
        }
        // 账号不可用时允许余额条目为空；可用账号没有任何条目才是明确的「无余额条目」。
        if infos.isEmpty, available { throw DeepSeekError.noBalanceEntries }
        return DeepSeekBalancePayload(isAvailable: available, balanceInfos: infos)
    }

    /// JSON 里金额通常是字符串。先整串校验，再用 `Decimal(string:locale:)` 避免二进制浮点误差。
    private static func decimal(_ value: Any?, field: String) throws -> Decimal {
        if value is Bool { throw DeepSeekError.invalidNumber(field) }
        let text: String
        if let string = value as? String {
            text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let number = value as? NSNumber {
            text = number.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            throw DeepSeekError.invalidNumber(field)
        }
        // 仅允许可选正负号、整数、可选小数部分；拒绝 12oops、NaN、Inf、空串等畸形值。
        guard Self.wholeNumberPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil,
              let parsed = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
              parsed.isFinite else {
            throw DeepSeekError.invalidNumber(field)
        }
        return parsed
    }

    private static let wholeNumberPattern = try! NSRegularExpression(pattern: #"^[+-]?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)$"#)
}

struct DeepSeekHTTPResponse: Equatable {
    var statusCode: Int
    var data: Data
    var retryAfter: TimeInterval?
}

protocol DeepSeekTransport {
    func get(url: URL, apiKey: String, timeout: TimeInterval) async throws -> DeepSeekHTTPResponse
}

/// 真实网络传输。只接受预期服务端，不跟随任意重定向，不让中间缓存保留余额。
final class URLSessionDeepSeekTransport: DeepSeekTransport {
    static let expectedHost = "api.deepseek.com"
    static let endpoint = URL(string: "https://api.deepseek.com/user/balance")!

    private let session: URLSession

    init(timeout: TimeInterval = 15) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 5
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        session = URLSession(configuration: config)
    }

    func get(url: URL, apiKey: String, timeout: TimeInterval) async throws -> DeepSeekHTTPResponse {
        guard url.scheme == "https", url.host == Self.expectedHost else {
            throw DeepSeekError.network("目标地址不是 DeepSeek 官方服务端")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DeepSeekError.network("无效响应")
            }
            var retryAfter: TimeInterval?
            if let raw = http.value(forHTTPHeaderField: "Retry-After") {
                if let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)) {
                    retryAfter = max(0, seconds)
                } else {
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.timeZone = TimeZone(secondsFromGMT: 0)
                    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                    if let date = formatter.date(from: raw) {
                        retryAfter = max(0, date.timeIntervalSinceNow)
                    }
                }
            }
            return DeepSeekHTTPResponse(statusCode: http.statusCode, data: data, retryAfter: retryAfter)
        } catch let error as DeepSeekError {
            throw error
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                throw DeepSeekError.offline
            case .timedOut:
                throw DeepSeekError.timeout
            default:
                throw DeepSeekError.network(error.localizedDescription)
            }
        } catch {
            throw DeepSeekError.network(error.localizedDescription)
        }
    }
}

final class DeepSeekBalanceService {
    static let shared = DeepSeekBalanceService()

    let endpoint: URL
    private let transport: DeepSeekTransport
    private let timeout: TimeInterval

    init(endpoint: URL = URLSessionDeepSeekTransport.endpoint,
         transport: DeepSeekTransport = URLSessionDeepSeekTransport(),
         timeout: TimeInterval = 15) {
        self.endpoint = endpoint
        self.transport = transport
        self.timeout = timeout
    }

    func fetch(apiKey: String) async throws -> DeepSeekBalancePayload {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw DeepSeekError.invalidKey }

        let response: DeepSeekHTTPResponse
        do {
            response = try await transport.get(url: endpoint, apiKey: key, timeout: timeout)
        } catch let error as DeepSeekError {
            throw error
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                throw DeepSeekError.offline
            case .timedOut:
                throw DeepSeekError.timeout
            default:
                throw DeepSeekError.network(error.localizedDescription)
            }
        } catch {
            throw DeepSeekError.network(error.localizedDescription)
        }
        switch response.statusCode {
        case 200...299:
            return try DeepSeekBalanceParser.parse(data: response.data)
        case 401, 403:
            throw DeepSeekError.invalidKey
        case 429:
            throw DeepSeekError.rateLimited(retryAfter: response.retryAfter)
        case 500...599:
            throw DeepSeekError.server(response.statusCode)
        default:
            throw DeepSeekError.server(response.statusCode)
        }
    }

    /// 「测试连接」只返回是否可用，不写状态。
    func validate(apiKey: String) async -> String? {
        do {
            _ = try await fetch(apiKey: apiKey)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
