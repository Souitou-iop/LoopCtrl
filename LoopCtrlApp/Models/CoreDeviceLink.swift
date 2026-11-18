import Foundation
import Network

/// The CoreDevice link as the runner sees it, for the app's screens.
///
/// The runner owns the link (its copy of `CoreDeviceInput`; Kit sources are
/// compiled into the app and the test bundle separately, so the app's copy
/// never holds a session). This asks it over the in-process bridge:
/// `coredevice{action}` for the state and for an explicit dial.
@MainActor
final class CoreDeviceLink: ObservableObject {
    struct Snapshot: Equatable {
        /// "active", "idle", "cooldown" or "unavailable".
        var state: String
        /// "coredevice" or "xctest": the engine this process started with.
        var engine: String
        var reason: String?
        /// The last dial was refused the way cellular data refuses it.
        var cellularBlocked: Bool
        /// Cellular data is the only network: a lost session can't be redialled.
        var cellularOnly: Bool

        var connected: Bool { state == "active" }
    }

    /// What the phone is on right now, read here rather than from the runner
    /// so the guide follows the cellular switch while the service is down.
    struct Network: Equatable {
        /// False until the first path report: no answer yet, not "no network".
        var known = false
        var cellular = false
        var wifi = false
        /// A tunnel interface is up: the loopback VPN (LocalDevVPN,
        /// Shadowrocket) is on. It has to be before cellular data goes off —
        /// Shadowrocket cannot start without a network.
        var vpn = false
    }

    /// nil while the service isn't running (nothing to ask).
    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var network = Network()
    /// A dial is in flight.
    @Published private(set) var connecting = false
    /// Why the last `establish` gave up, in the user's language.
    @Published private(set) var failure: String?

    private let client = RunnerClient()
    private let monitor = NWPathMonitor()
    private var pollTask: Task<Void, Never>?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let network = Network(known: true, cellular: path.usesInterfaceType(.cellular),
                                  wifi: path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet),
                                  vpn: path.availableInterfaces.contains { $0.type == .other })
            Task { @MainActor in
                guard let self, self.network != network else { return }
                self.network = network
                await self.refresh()
            }
        }
        monitor.start(queue: DispatchQueue(label: "top.ebato.loopctrl.link-path"))
    }

    deinit { monitor.cancel() }

    func startPolling(every seconds: TimeInterval = 3) {
        stopPolling()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refresh() async {
        let next = try? await Self.parse(client.call("coredevice", ["action": "status"], timeout: 2))
        if next != snapshot { snapshot = next }
    }

    /// One dial, ignoring the cooldown. True when a session is up afterwards.
    @discardableResult
    func connect() async -> Bool {
        connecting = true
        defer { connecting = false }
        let next = try? await Self.parse(client.call("coredevice", ["action": "connect"], timeout: 12))
        if next != snapshot { snapshot = next }
        return next?.connected == true
    }

    /// The "connect" step of the cellular sequence, start to finish: bring
    /// the service up if it isn't, then dial until a session is up or
    /// `patience` runs out. Meant for the window where cellular data is off.
    /// Shared by the guide and the Shortcuts action.
    func establish(patience: TimeInterval = 25) async -> Bool {
        failure = nil
        connecting = true
        defer { connecting = false }
        let deadline = Date().addingTimeInterval(patience)

        await refresh()
        if snapshot == nil {
            do {
                try InProcessRunner.start()
            } catch {
                failure = error.localizedDescription
                return false
            }
            // The test bundle answers once its server is up.
            while snapshot == nil, Date() < deadline, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 700_000_000)
                await refresh()
            }
            guard snapshot != nil else {
                failure = L10n.ui(.linkServiceNotStarted)
                return false
            }
        }
        while Date() < deadline, !Task.isCancelled {
            let next = try? await Self.parse(client.call("coredevice", ["action": "connect"], timeout: 12))
            if next != snapshot { snapshot = next }
            if next?.connected == true { return true }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        if !Task.isCancelled {
            // A tunnel that does not answer off cellular is a VPN that is off.
            let tunnelOff = snapshot?.reason?.hasPrefix("tunnel:") == true && snapshot?.cellularBlocked != true
            failure = tunnelOff ? L10n.ui(.linkTunnelOff) : snapshot?.reason ?? L10n.ui(.linkNoAnswer)
        }
        return false
    }

    private static func parse(_ result: [String: Any]) -> Snapshot? {
        guard let state = result["state"] as? String else { return nil }
        return Snapshot(state: state,
                        engine: result["engine"] as? String ?? "",
                        reason: result["reason"] as? String,
                        cellularBlocked: result["cellular_blocked"] as? Bool ?? false,
                        cellularOnly: result["cellular_only"] as? Bool ?? false)
    }
}
