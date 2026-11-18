import Foundation
import IDevice
import os

/// One element from `remoteAXService`, the accessibility tree Xcode's Device
/// Hub reads. Frames are in points, the same space as the RPC API.
struct AXElement {
    let pid: Int32
    let objectID: UInt64
    let isApp: Bool
    let parent: Int
    let depth: Int
    let type: Int
    let role: Int
    let traits: UInt64
    let label: String
    let value: String
    let identifier: String
    let placeholder: String
    let valueDescription: String
    let frame: CGRect
    let hasFrame: Bool
    let isElement: Bool
    let enabled: Bool
    let selected: Bool
    let focused: Bool
    let visible: Bool
    let remote: Bool
    let remotePID: Int32
    let children: Int
}

/// What one walk returned. `truncated` carries why it stopped early
/// ("max_elements", "deadline", "max_depth", "request_failed: …"); the
/// elements are whatever was read before that.
struct AXWalkResult {
    let elements: [AXElement]
    let truncated: Bool
    let reason: String?
    /// A foreground change was asked for a moment ago and this answer may still
    /// be the previous screen (or half of the new one): read again shortly.
    var settling = false
}

extension AXElement {
    /// The element without a frame: its own coordinates are not the screen's.
    func withoutFrame() -> AXElement {
        AXElement(pid: pid, objectID: objectID, isApp: isApp, parent: parent, depth: depth, type: type,
                  role: role, traits: traits, label: label, value: value, identifier: identifier,
                  placeholder: placeholder, valueDescription: valueDescription, frame: .zero,
                  hasFrame: false, isElement: isElement, enabled: enabled, selected: selected,
                  focused: focused, visible: visible, remote: true, remotePID: remotePID, children: children)
    }
}

/// Reads the on-device accessibility tree through the same RSD tunnel the
/// Indigo/display path already uses. No XCTest, no testmanagerd, no
/// Automation Mode.
final class CoreDeviceAX {
    static let shared = CoreDeviceAX()

    private static let log = Logger(subsystem: "top.ebato.loopctrl", category: "coredevice-ax")
    /// How long a failed connect on a cellular-only link keeps the next calls
    /// from dialling again. The service does not answer on that link (measured:
    /// the connect runs into its 3 s timeout), so each call would burn 3 s for
    /// nothing. A network change ends it early, and after this a call tries
    /// again.
    private static let cellularRetry: TimeInterval = 60
    private let queue = DispatchQueue(label: "loopctrl.coredevice-ax", qos: .userInitiated)
    private let stateLock = NSLock()
    private var handle: OpaquePointer?
    private var connected = false
    private var failure: String?
    private var connectMiss: (at: Date, epoch: Int, reason: String)?
    private var walkOK: Bool?
    private var walkTruncation: String?
    private var rootOnly: (pid: Int32, at: Date)?
    private var lastRoot: Int32?
    private var foregroundChange: (at: Date, rootBefore: Int32?)?
    private static let settleWindow: TimeInterval = 2.5

    var lastFailure: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return failure
    }

    private init() {}

    var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connected
    }

    /// Whether the tree can be expected to answer right now, and if not why.
    /// Optimistic by default; false only while a connect has failed on a
    /// cellular-only link and nothing has changed since.
    var availability: (available: Bool, reason: String?) {
        stateLock.lock()
        let miss = connectMiss
        let up = connected
        stateLock.unlock()
        guard !up, let miss, blocksRetry(miss) else { return (true, nil) }
        return (false, Self.cellularMessage(miss.reason))
    }

    /// The `ax_*` fields `device_info.coredevice` and the `coredevice` RPC carry.
    var statusJSON: [String: JSONValue] {
        let state = availability
        stateLock.lock()
        let up = connected
        let failure = failure
        let ok = walkOK
        let truncation = walkTruncation
        stateLock.unlock()
        // `tree_available` is false only while a retry is held off (a cellular-only
        // link); after a failed connect anywhere else the next call dials again,
        // which is "retrying", not "idle".
        stateLock.lock()
        let missed = connectMiss != nil
        stateLock.unlock()
        var out: [String: JSONValue] = [
            "ax_state": .string(up ? "connected" : (!state.available ? "unavailable" : (missed ? "retrying" : "idle"))),
            "tree_available": .bool(state.available),
        ]
        if let failure { out["ax_failure"] = .string(failure) }
        if let ok { out["ax_walk_ok"] = .bool(ok) }
        if let truncation { out["ax_truncated"] = .string(truncation) }
        return out
    }

    /// Walk the frontmost app. Returns nil when the tunnel or AX service is
    /// unavailable; callers keep their existing OCR/XCTest fallback.
    func walk(maxElements: Int = 600, budget: TimeInterval = 4,
              retryRootOnly: Bool = true) -> [AXElement]? {
        walkDetailed(maxElements: maxElements, budget: budget, retryRootOnly: retryRootOnly)?.elements
    }

    /// `walk`, with whether and why the walk stopped early. A walk that ran
    /// into its deadline or a failing request still returns what it read.
    func walkDetailed(maxElements: Int = 600, budget: TimeInterval = 4,
                      retryRootOnly: Bool = true, settle: Bool = true) -> AXWalkResult? {
        guard var result = walkOnce(maxElements: maxElements, budget: budget, retryRootOnly: retryRootOnly) else {
            return nil
        }
        // Right after a foreground change the service's "frontmost app" lags:
        // it can still name the previous app, or answer with a part of the new
        // screen. Read again briefly until the root has changed and two reads
        // agree; otherwise say so instead of passing it off as current.
        if settle, let change = pendingChange() {
            func stale(_ r: AXWalkResult) -> Bool {
                rootPID(r) == change.rootBefore && Date().timeIntervalSince(change.at) < Self.settleWindow
            }
            var settled = false
            for _ in 0..<4 {
                usleep(250_000)
                guard let next = walkOnce(maxElements: maxElements, budget: min(budget, 1.5),
                                          retryRootOnly: false) else { break }
                settled = !stale(next) && rootPID(next) == rootPID(result)
                    && next.elements.count == result.elements.count
                result = next
                if settled { break }
            }
            if settled { clearChange() } else { result.settling = true }
        }
        result = droppingLocalFrames(result)
        noteRoot(rootPID(result))
        return result
    }

    /// A widget on the Home Screen is drawn by its own process, and that process
    /// answers with frames in the widget's coordinates (origin at the widget's
    /// top-left), not the screen's. Nothing in the node says so (`remote` is
    /// false) and the host element is not in the tree: every node of another
    /// process hangs directly under the app root (measured on iOS 27.3, Home
    /// Screen: parent 0 for all of them), so "inside the host's frame" is
    /// always true and cannot tell the two apart. What does tell them apart is
    /// the group itself. Local frames start at the widget's padding, so the
    /// group's bounding box begins within a few points of (0, 0), and it is
    /// small, like a widget. Screen-space content (WebKit's content process in
    /// Safari, a keyboard) starts below the status bar or the toolbar and, for a
    /// web page, runs across the screen's width. A process whose nodes look
    /// local loses its frames and reads as `remote`, so nothing is drawn or
    /// tapped at a wrong place; the host's origin is unknown, so there is
    /// nothing to translate them by.
    private func droppingLocalFrames(_ result: AXWalkResult) -> AXWalkResult {
        guard let root = rootPID(result),
              let screen = result.elements.first(where: { $0.isApp && $0.hasFrame })?.frame,
              screen.width > 0, screen.height > 0 else { return result }
        var boxes: [Int32: CGRect] = [:]
        for e in result.elements where e.pid != root && e.pid != 0 && e.hasFrame && !e.remote {
            boxes[e.pid] = boxes[e.pid].map { $0.union(e.frame) } ?? e.frame
        }
        let margin: CGFloat = 24
        let local = Set(boxes.compactMap { pid, box -> Int32? in
            box.minX >= 0 && box.minY >= 0 && box.minX <= margin && box.minY <= margin
                && box.maxX <= screen.width - margin && box.maxY <= screen.height / 2 ? pid : nil
        })
        guard !local.isEmpty else { return result }
        return AXWalkResult(
            elements: result.elements.map { local.contains($0.pid) && $0.hasFrame ? $0.withoutFrame() : $0 },
            truncated: result.truncated, reason: result.reason, settling: result.settling)
    }

    private func rootPID(_ result: AXWalkResult) -> Int32? {
        (result.elements.first(where: { $0.isApp }) ?? result.elements.first)?.pid
    }

    private func noteRoot(_ pid: Int32?) {
        stateLock.lock()
        lastRoot = pid
        stateLock.unlock()
    }

    /// The walk is about to follow something that changes the foreground app
    /// (home, launch, switcher, URL): remember which app the tree named before.
    func noteForegroundChange() {
        stateLock.lock()
        foregroundChange = (Date(), lastRoot)
        stateLock.unlock()
    }

    private func pendingChange() -> (at: Date, rootBefore: Int32?)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let change = foregroundChange else { return nil }
        if Date().timeIntervalSince(change.at) > Self.settleWindow + 0.5 {
            foregroundChange = nil
            return nil
        }
        return change
    }

    private func clearChange() {
        stateLock.lock()
        foregroundChange = nil
        stateLock.unlock()
    }

    private func walkOnce(maxElements: Int, budget: TimeInterval, retryRootOnly: Bool) -> AXWalkResult? {
        queue.sync { () -> AXWalkResult? in
            // Up to three passes: a failed or root-only first answer is
            // retried on a fresh session, with short budgets so the whole call
            // stays within roughly the caller's budget plus a few seconds.
            for attempt in 0..<3 {
                if handle == nil, !connect() { return nil }
                var json: UnsafeMutablePointer<CChar>?
                let passBudget = attempt == 0 ? budget : min(budget, 1.5)
                let error = ax_walk_rsd(handle, UInt(maxElements),
                                        UInt64(max(0.1, passBudget) * 1000), &json)
                if let error {
                    let reason = self.message(error)
                    setFailure(reason)
                    setWalk(ok: false, truncation: nil)
                    Self.log.info("AX walk failed: \(reason, privacy: .public)")
                    ax_free_string(json)
                    closeLocked()
                    if attempt >= 1 { return nil }
                    continue
                }
                guard let json else { return nil }
                defer { ax_free_string(json) }
                let data = Data(bytes: json, count: strlen(json))
                do {
                    let result = try Self.parse(data)
                    // A request that failed mid-walk may leave a late answer in
                    // the session; the next walk starts on a fresh one.
                    let brokeSession = result.reason?.hasPrefix("request_failed") == true
                    // The AX service can return only the app root right after a
                    // foreground or orientation change; a fresh handshake asks
                    // it for the full tree. A screen that really is just the
                    // root is remembered for a few seconds so it is not
                    // retried on every call.
                    if retryRootOnly, result.elements.count <= 1, !result.truncated, attempt < 2,
                       !knownRootOnly(result.elements.first?.pid) {
                        closeLocked()
                        usleep(attempt == 0 ? 300_000 : 700_000)
                        continue
                    }
                    if result.elements.count <= 1, !result.truncated {
                        noteRootOnly(result.elements.first?.pid)
                    }
                    if brokeSession { closeLocked() }
                    setFailure(brokeSession ? result.reason : nil)
                    setWalk(ok: true, truncation: result.reason)
                    return result
                } catch {
                    setFailure("decode: \(error.localizedDescription)")
                    setWalk(ok: false, truncation: nil)
                    Self.log.info("AX decode failed: \(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }
            return nil
        }
    }

    /// Drop the DTX client; the next walk reconnects on the current tunnel.
    func close() {
        queue.sync { closeLocked() }
    }

    private func closeLocked() {
        if let handle { ax_free(handle) }
        self.handle = nil
        setConnected(false)
    }

    private func connect() -> Bool {
        guard handle == nil else { return true }
        let input = CoreDeviceInput.shared
        let epoch = input.networkEpoch
        stateLock.lock()
        let miss = connectMiss
        stateLock.unlock()
        if let miss, blocksRetry(miss) {
            setFailure(Self.cellularMessage(miss.reason))
            return false
        }
        var dialError: String?
        let connected = input.withRSD { adapter, handshake in
            var newHandle: OpaquePointer?
            let error = ax_connect_rsd(adapter, handshake, &newHandle)
            if let error {
                let reason = self.message(error)
                Self.log.info("AX connect failed: \(reason, privacy: .public)")
                dialError = reason
                return false
            }
            guard let newHandle else { dialError = "no AX handle"; return false }
            self.handle = newHandle
            self.setConnected(true)
            return true
        } ?? false
        stateLock.lock()
        if connected {
            connectMiss = nil
            failure = nil
        } else if let dialError {
            connectMiss = (Date(), epoch, dialError)
            failure = dialError
        } else {
            // No tunnel to dial on: the input path's own reason, not an AX one.
            failure = "tunnel: " + (input.status().reason ?? "unavailable")
        }
        stateLock.unlock()
        if connected { Self.log.info("AX session up (tunnel → RSD → remoteAXService)") }
        return connected
    }

    /// A connect failure holds off new attempts only while the link is still
    /// cellular-only, the network has not changed since, and it is recent.
    private func blocksRetry(_ miss: (at: Date, epoch: Int, reason: String)) -> Bool {
        let input = CoreDeviceInput.shared
        return miss.epoch == input.networkEpoch
            && Date().timeIntervalSince(miss.at) < Self.cellularRetry
            && input.status().cellularOnly
    }

    private static func cellularMessage(_ reason: String) -> String {
        "remoteAXService does not answer on a cellular-only link (\(reason)); retried after a network change or within a minute"
    }

    private func knownRootOnly(_ pid: Int32?) -> Bool {
        guard let pid else { return false }
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let rootOnly else { return false }
        return rootOnly.pid == pid && Date().timeIntervalSince(rootOnly.at) < 10
    }

    private func noteRootOnly(_ pid: Int32?) {
        guard let pid else { return }
        stateLock.lock()
        rootOnly = (pid, Date())
        stateLock.unlock()
    }

    private func setWalk(ok: Bool, truncation: String?) {
        stateLock.lock()
        walkOK = ok
        walkTruncation = truncation
        stateLock.unlock()
    }

    private func setConnected(_ value: Bool) {
        stateLock.lock()
        connected = value
        stateLock.unlock()
    }

    private func setFailure(_ value: String?) {
        stateLock.lock()
        failure = value
        stateLock.unlock()
    }

    private func message(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let text = error.pointee.message.map { String(cString: $0) } ?? "code \(error.pointee.code)"
        idevice_error_free(error)
        return text
    }

    private static func parse(_ data: Data) throws -> AXWalkResult {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["elements"] as? [[String: Any]] else {
            throw NSError(domain: "LoopCtrlAX", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "missing elements"])
        }
        let elements = items.map { item -> AXElement in
            let x = item["x"] as? Double ?? 0
            let y = item["y"] as? Double ?? 0
            let w = item["width"] as? Double ?? 0
            let h = item["height"] as? Double ?? 0
            return AXElement(
                pid: (item["pid"] as? NSNumber)?.int32Value ?? 0,
                objectID: objectID(item["object_id"]),
                isApp: item["is_app"] as? Bool ?? false,
                parent: item["parent"] as? Int ?? -1,
                depth: item["depth"] as? Int ?? 0,
                type: item["type"] as? Int ?? 0,
                role: item["role"] as? Int ?? 0,
                traits: (item["traits"] as? NSNumber)?.uint64Value ?? 0,
                label: item["label"] as? String ?? "",
                value: item["value"] as? String ?? "",
                identifier: item["identifier"] as? String ?? "",
                placeholder: item["placeholder"] as? String ?? "",
                valueDescription: item["value_description"] as? String ?? "",
                frame: CGRect(x: x, y: y, width: w, height: h),
                hasFrame: item["has_frame"] as? Bool ?? false,
                isElement: item["is_element"] as? Bool ?? false,
                enabled: item["enabled"] as? Bool ?? true,
                selected: item["selected"] as? Bool ?? false,
                focused: item["focused"] as? Bool ?? false,
                visible: item["visible"] as? Bool ?? true,
                remote: item["remote"] as? Bool ?? false,
                remotePID: (item["remote_pid"] as? NSNumber)?.int32Value ?? 0,
                children: item["children"] as? Int ?? 0
            )
        }
        let reason = root["reason"] as? String
        return AXWalkResult(elements: elements, truncated: root["truncated"] as? Bool ?? false, reason: reason)
    }

    /// Ids use all 64 bits, so the walk sends them as decimal strings; a plain
    /// number is still accepted.
    private static func objectID(_ raw: Any?) -> UInt64 {
        if let text = raw as? String { return UInt64(text) ?? 0 }
        return (raw as? NSNumber)?.uint64Value ?? 0
    }

    static func jsonElements(_ elements: [AXElement]) -> [JSONValue] {
        elements.map { e in
            .object([
                "pid": .int(Int(e.pid)),
                "object_id": .string(String(e.objectID)),
                "is_app": .bool(e.isApp),
                "parent": .int(e.parent),
                "depth": .int(e.depth),
                "type": .int(e.type),
                "role": .int(e.role),
                "traits": .int(Int(truncatingIfNeeded: e.traits)),
                "label": .string(e.label),
                "value": .string(e.value),
                "identifier": .string(e.identifier),
                "placeholder": .string(e.placeholder),
                "value_description": .string(e.valueDescription),
                "x": .double(e.frame.origin.x),
                "y": .double(e.frame.origin.y),
                "width": .double(e.frame.width),
                "height": .double(e.frame.height),
                "has_frame": .bool(e.hasFrame),
                "is_element": .bool(e.isElement),
                "enabled": .bool(e.enabled),
                "selected": .bool(e.selected),
                "focused": .bool(e.focused),
                "visible": .bool(e.visible),
                "remote": .bool(e.remote),
                "remote_pid": .int(Int(e.remotePID)),
                "children": .int(e.children),
            ])
        }
    }
}
