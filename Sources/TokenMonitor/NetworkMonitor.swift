import Foundation
import Network

/// 轻量网络可达性监测。只在真实运行环境启用；测试/演示不创建。
final class NetworkMonitor {
    static let shared = NetworkMonitor()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.hdc.tokenmonitor.network")
    private var started = false
    private var callback: ((Bool) -> Void)?
    private var lastSatisfied: Bool?

    func start(callback: @escaping (Bool) -> Void) {
        self.callback = callback
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            guard let self, self.lastSatisfied != online else { return }
            self.lastSatisfied = online
            DispatchQueue.main.async { self.callback?(online) }
        }
        monitor.start(queue: queue)
    }

    func stop() {
        monitor.cancel()
        started = false
    }
}
