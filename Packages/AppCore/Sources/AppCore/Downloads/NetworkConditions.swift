import Foundation
import Network

/// Whether downloads can run now, and over what kind of link.
struct NetworkState: Equatable, Sendable {
    var isReachable: Bool
    /// Cellular, a personal hotspot, or Low Data Mode: downloads wait for Wi-Fi unless allowed.
    var isExpensive: Bool

    static let wifi = NetworkState(isReachable: true, isExpensive: false)
    static let cellular = NetworkState(isReachable: true, isExpensive: true)
    static let offline = NetworkState(isReachable: false, isExpensive: false)
}

/// The device's network, as the download manager sees it. Tests drive a fake.
@MainActor
protocol NetworkConditions: AnyObject {
    var state: NetworkState { get }
    var onChange: (@MainActor (NetworkState) -> Void)? { get set }
}

/// `NWPathMonitor`, delivered on the main actor.
@MainActor
final class LiveNetworkConditions: NetworkConditions {
    private(set) var state = NetworkState.wifi
    var onChange: (@MainActor (NetworkState) -> Void)?
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let state = NetworkState(isReachable: path.status == .satisfied, isExpensive: path.isExpensive || path.isConstrained)
            Task { @MainActor in
                guard let self, self.state != state else { return }
                self.state = state
                self.onChange?(state)
            }
        }
        monitor.start(queue: DispatchQueue(label: "Downloads.network"))
    }

    deinit { monitor.cancel() }
}
