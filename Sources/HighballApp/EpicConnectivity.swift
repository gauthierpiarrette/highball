import Foundation
import Network

/// A known missing network path skips Epic's preflight. Until the first path arrives,
/// the bounded check still runs; reachability alone cannot say whether Epic will answer.
final class EpicConnectivity: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var offline = false

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.withLock { self.offline = path.status == .unsatisfied }
        }
        monitor.start(queue: DispatchQueue(label: "app.highball.epic-connectivity"))
    }

    var isOffline: Bool { lock.withLock { offline } }
    deinit { monitor.cancel() }
}
