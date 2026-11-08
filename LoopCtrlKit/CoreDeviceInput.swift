import Foundation
import Network
import os
import QuartzCore

#if canImport(IDevice)
import IDevice

/// Sends input through this device's own CoreDevice HID services — the Indigo
/// surface dtuhidd serves — the same path Xcode's DeviceHub uses. Events land
/// as real system input: no XCTest runner quirks, no main-thread stalls, and
/// the power button replies in tens of milliseconds instead of seconds.
///
/// The path needs two things, the same two the DDI mount needs:
///  * a RemotePairing record at Application Support/Pairing/pairingFile.plist
///    (on-device pairing writes it there), and
///  * the LocalDevVPN/StosVPN tunnel that makes this device's `remoted`
///    routable at 10.7.0.1:49152 (DDIMounter.tunnelAddress).
///
/// Every Indigo event lands only while a displayservice media stream is open
/// (the "authentication gate"), and its RTP payload can be discarded — so the
/// backend holds one open while input is flowing and lets it go after a short
/// idle. The digitizer takes 0.0–1.0 normalized coordinates (observed; see
/// Patches/idevice/0003).
///
/// Every entry point is synchronous and returns false when the path is
/// unavailable or fails — the caller then falls back to the XCTest route, so
/// behavior never gets worse than it was.
final class CoreDeviceInput {
    static let shared = CoreDeviceInput()

    private static let log = Logger(subsystem: "top.ebato.loopctrl", category: "coredevice-input")

    /// Where LocalDevVPN/StosVPN publishes this device (DDIMounter.tunnelAddress).
    private static let tunnelAddress = "10.7.0.1"
    /// `remoted` (DDIMounter.tunnelPort).
    private static let tunnelPort: UInt16 = 49152

    /// How long the media-stream gate stays open after the last event.
    private static let gateIdle: TimeInterval = 30
    /// How long to shun the whole path after a failure, so a dead tunnel or a
    /// revoked record doesn't cost a round-trip on every action.
    private static let cooldown: TimeInterval = 60
    /// After this long without a session, a network change no longer dials
    /// one on its own — only an actual use does.
    private static let recentUse: TimeInterval = 600

    private let queue = DispatchQueue(label: "loopctrl.coredevice-input", qos: .userInteractive)

    // Session state, only touched on `queue`.
    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    private var hid: OpaquePointer?
    private var gate: OpaquePointer?
    private var cooldownUntil = Date.distantPast
    private var gateWorkItem: DispatchWorkItem?
    /// Why the last attempt failed, so status surfaces can say it.
    private var lastFailure: String?
    /// Latest interface situation, from the path monitor: drives the
    /// cellular-loopback hint.
    private var lastPath: NWPath?
    /// When a session last came up or a live one tore down: gates the
    /// path-change auto-dial to paths actually in use.
    private var lastSessionActivity = Date.distantPast
    /// Somebody is watching: keep the gate open past the idle timer.
    private var displayWanted = false
    private var readerThread: Thread?
    private var readerDone: DispatchSemaphore?
    private let readerLock = NSLock()
    private var readerStop = false
    private var sentConfig = false

    private init() {
        // Interface changes clear a failure cooldown: the LocalDevVPN loopback
        // only becomes dialable while the user walks through a "turn cellular
        // data off, wait for the pairing, turn it back on" dance (WrapPin's
        // documented cellular sequence), and every step fires a path change.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.queue.async {
                self.lastPath = path
                guard self.hid == nil else { return }
                // The network just moved under us: a cooling-down path gets
                // re-probed on the next use instead of shunned for a minute.
                if self.cooldownUntil > Date() {
                    self.cooldownUntil = .distantPast
                    Self.onDebug?("network path changed — cooldown cleared, tunnel probe on next use")
                }
                // The dance window: the loopback only answers while cellular
                // data is off, and with cellular off the relay is down too —
                // no viewer is attached to trigger the probe. If the path was
                // in use recently, dial here so the session already exists
                // when the viewer rejoins.
                guard Date().timeIntervalSince(self.lastSessionActivity) < Self.recentUse else { return }
                _ = self.ensureSession()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "loopctrl.coredevice-path"))
    }

    /// Watch interface changes for the lifetime of the singleton.
    private let pathMonitor = NWPathMonitor()

    // MARK: - Entry points (called from the runner's dispatch thread)

    /// A single tap, at point coordinates on a `width` × `height` screen.
    ///
    /// A finger never lands perfectly still, and a down/up pair at the same
    /// normalized point is dropped by some SwiftUI controls — so carry one
    /// sample a point toward the screen centre between down and up. That's far
    /// inside the ~10 pt touch slop, so it still reads as a tap.
    func tap(x: Double, y: Double, width: Double, height: Double) -> Bool {
        guard width > 0, height > 0 else { return false }
        let jx = x + (x < width / 2 ? 1 : -1)
        let jy = y + (y < height / 2 ? 1 : -1)
        guard sendDigitizer(x: x, y: y, width: width, height: height, event: .start) else {
            return false
        }
        guard sendDigitizer(x: jx, y: jy, width: width, height: height,
                            event: .position, delay: 0.012) else { return false }
        return sendDigitizer(x: jx, y: jy, width: width, height: height, event: .end)
    }

    /// A drag from one point to another over `duration` seconds.
    func drag(fromX: Double, fromY: Double, toX: Double, toY: Double,
              width: Double, height: Double, duration: Double) -> Bool {
        let steps = max(6, min(40, Int(duration * 60)))
        let dt = duration / Double(steps + 1)
        guard sendDigitizer(x: fromX, y: fromY, width: width, height: height, event: .start) else {
            return false
        }
        for i in 1...steps {
            let t = Double(i) / Double(steps + 1)
            let px = fromX + (toX - fromX) * t
            let py = fromY + (toY - fromY) * t
            guard sendDigitizer(x: px, y: py, width: width, height: height,
                                event: .position, delay: dt) else { return false }
        }
        return sendDigitizer(x: toX, y: toY, width: width, height: height, event: .end)
    }

    /// A touch held at a point for `duration` seconds: a long press.
    /// Unlike a tap this needs no displacement sample — verified on device by
    /// the home screen entering edit mode after a 1 s hold.
    func hold(x: Double, y: Double, width: Double, height: Double, duration: Double) -> Bool {
        guard sendDigitizer(x: x, y: y, width: width, height: height, event: .start) else {
            return false
        }
        usleepUsecs(UInt64(min(max(duration, 0.05), 10) * 1_000_000))
        return sendDigitizer(x: x, y: y, width: width, height: height, event: .end)
    }

    /// A named hardware button held for `holdMs` milliseconds: usage page 0x0C
    /// carries home 0x40, power 0x30, volume up 0xE9, volume down 0xEA.
    func button(usagePage: UInt64, usage: UInt64, holdMs: Int) -> Bool {
        queueSend { hid in
            hid_indigo_send_button(hid, usagePage, usage, 1) // down
        } &&
        (holdMs <= 0 || usleepUsecs(UInt64(holdMs) * 1000)) &&
        queueSend { hid in
            hid_indigo_send_button(hid, usagePage, usage, 2) // up
        }
    }

    /// A keyboard key press: HID keyboard usage (page 0x07 implicit).
    func key(usage: UInt64) -> Bool {
        queueSend { hid in hid_indigo_send_keyboard(hid, usage, 1) } &&
        queueSend { hid in hid_indigo_send_keyboard(hid, usage, 2) }
    }

    /// Whether the path may be worth trying right now (not cooling down).
    var usable: Bool { Date() >= cooldownUntil }

    // MARK: - Display stream

    /// Frames from the device's own display stream, as AVCC access units
    /// (4-byte length-prefixed NALs, parameter sets removed): the same shape
    /// the screenshot encoders hand the stream. Called on the reader thread.
    static var onDisplayFrame: ((Data, Bool, UInt64) -> Void)?
    /// The stream's VPS/SPS/PPS (Annex-B), once, before the first frame.
    static var onDisplayConfig: ((Data) -> Void)?
    /// Diagnostics for the runner's log (the app's own os_log doesn't reach
    /// the RPC logs view).
    static var onDebug: ((String) -> Void)?
    /// The display stream stopped (gate closed, read error): viewers fed by
    /// it must fall back to screenshots instead of waiting for frames.
    static var onDisplayStopped: (() -> Void)?
    /// A session just came up after being down: lanes that fell back to
    /// screenshots can go native again.
    static var onSessionRecovered: (() -> Void)?

    /// Keep the display stream open while somebody is watching. It shares the
    /// HID gate's media stream, so input events stay authenticated too.
    func startDisplay() -> Bool {
        queue.sync {
            displayWanted = true
            // A close scheduled when the last viewer left must not take the
            // stream away from this one.
            gateWorkItem?.cancel()
            guard ensureSession(), ensureGate() else {
                displayWanted = false
                return false
            }
            return true
        }
    }

    /// Stop asking for the display stream; the gate closes after its idle.
    func stopDisplay() {
        queue.sync {
            displayWanted = false
            scheduleGateIdle()
        }
    }

    /// Ask the device for an IDR (RTCP PLI), for a viewer that joined late or
    /// dropped a frame. A no-op until the stream's first RTP packet.
    func requestKeyframe() {
        queue.async { [self] in
            guard let gate else { return }
            let sourcePort = display_gate_video_source_port_rsd(gate)
            guard sourcePort > 0 else { return }
            // The device's RTCP port is not named in the negotiation answer.
            // KeyFrameInterval is 0, so a PLI is the only way a late viewer
            // can start; the caller retries once a second.
            if let err = display_gate_request_keyframe_rsd(gate, sourcePort) {
                let message = errorMessage(err)
                Self.log.info("CoreDeviceInput: keyframe request failed: \(message)")
                Self.onDebug?("PLI to \(sourcePort) failed: \(message)")
            }
        }
    }

    /// What the path looks like right now, for status surfaces (device_info,
    /// the /remote status line). Cheap: one file check and queue state.
    struct Status {
        /// "active" (session open), "idle" (configured, no session yet),
        /// "cooldown" (a failure just tore it down), or "unavailable".
        let state: String
        /// Which channel the next action takes: "coredevice" or "xctest".
        let input: String
        /// Why it isn't usable, for cooldown/unavailable.
        let reason: String?
    }

    func status() -> Status {
        queue.sync {
            if hid != nil { return Status(state: "active", input: "coredevice", reason: nil) }
            if !FileManager.default.fileExists(atPath: Self.pairingPath()) {
                return Status(state: "unavailable", input: "xctest", reason: "no pairing record")
            }
            if Date() < cooldownUntil {
                return Status(state: "cooldown", input: "xctest",
                              reason: lastFailure ?? "recent failure")
            }
            return Status(state: "idle", input: "coredevice", reason: nil)
        }
    }

    // MARK: - FFI plumbing

    private enum DigitizerEvent {
        case start, position, end
        var raw: UInt64 { switch self { case .start: 0; case .position: 1; case .end: 2 } }
    }

    /// One digitizer event, with the point normalized on the way in.
    private func sendDigitizer(x: Double, y: Double, width: Double, height: Double,
                               event: DigitizerEvent, delay: Double = 0) -> Bool {
        guard width > 0, height > 0 else { return false }
        let nx = min(max(x / width, 0.0), 1.0)
        let ny = min(max(y / height, 0.0), 1.0)
        let ok = queueSend { hid in
            hid_indigo_send_digitizer(hid, nx, ny, 0, 0, 0, event.raw, 0, 0)
        }
        if ok, delay > 0 { usleepUsecs(UInt64(delay * 1_000_000)) }
        return ok
    }

    /// Run one FFI call against the live HID handle, on the serial queue.
    private func queueSend(_ call: (OpaquePointer) -> UnsafeMutablePointer<IdeviceFfiError>?) -> Bool {
        queue.sync { ensureSession() && ensureGate() && runCall(call) }
    }

    private func runCall(_ call: (OpaquePointer) -> UnsafeMutablePointer<IdeviceFfiError>?) -> Bool {
        guard let hid else { return false }
        if let err = call(hid) {
            let message = errorMessage(err)
            Self.log.info("CoreDeviceInput: event failed: \(message)")
            lastFailure = "event: " + message
            teardownAll(cooldown: true)
            return false
        }
        scheduleGateIdle()
        return true
    }

    private func usleepUsecs(_ usecs: UInt64) -> Bool {
        usleep(useconds_t(clamping: usecs)) == 0
    }

    // MARK: - Session lifecycle

    /// Establish tunnel + RSD + HID client + media-stream gate, reusing what's
    /// alive. Anything that fails tears the session down and starts the cooldown.
    private func ensureSession() -> Bool {
        if hid != nil { return true }
        guard Date() >= cooldownUntil else { return false }

        // Mirrors PairingFileStore.storedURL (LoopCtrlApp): on-device pairing
        // writes the RP record to Application Support. In the all-in-one build
        // the runner shares the app's container and reads the same file; in the
        // separate-runner build the file is absent and the path stays off.
        let pairingPath = Self.pairingPath()
        guard FileManager.default.fileExists(atPath: pairingPath) else {
            Self.log.info("CoreDeviceInput: no pairing record at \(pairingPath, privacy: .public) — staying on XCTest")
            lastFailure = "no pairing record"
            cooldownUntil = Date().addingTimeInterval(Self.cooldown)
            return false
        }
        // The tunnel is down after every reboot; don't dial a dead address.
        let probe = Self.tunnelProbe()
        guard let host = probe.host else {
            Self.log.info("CoreDeviceInput: tunnel \(probe.reason, privacy: .public) — staying on XCTest")
            lastFailure = "tunnel: " + probe.reason
            if let hint = cellularLoopbackHint(probe.reason) {
                Self.onDebug?(hint)
            }
            cooldownUntil = Date().addingTimeInterval(Self.cooldown)
            return false
        }

        var pairing: OpaquePointer?
        guard rp_pairing_file_read(pairingPath, &pairing) == nil, let pairing else {
            lastFailure = "unreadable pairing record"
            cooldownUntil = Date().addingTimeInterval(Self.cooldown)
            return false
        }
        defer { rp_pairing_file_free(pairing) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.tunnelPort.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            lastFailure = "bad tunnel address"
            cooldownUntil = Date().addingTimeInterval(Self.cooldown)
            return false
        }

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        Self.onDebug?("tunnel create → \(host)")
        let connectErr = withUnsafePointer(to: &addr) { ptr -> UnsafeMutablePointer<IdeviceFfiError>? in
            ptr.withMemoryRebound(to: idevice_sockaddr.self, capacity: 1) { sa in
                tunnel_create_rppairing(sa, idevice_socklen_t(MemoryLayout<sockaddr_in>.size),
                                        "LoopCtrl", pairing, nil, nil,
                                        &newAdapter, &newHandshake)
            }
        }
        if let connectErr {
            let message = errorMessage(connectErr)
            Self.log.info("CoreDeviceInput: tunnel failed: \(message)")
            lastFailure = "tunnel: " + message
            teardownAll(cooldown: true)
            return false
        }
        adapter = newAdapter
        handshake = newHandshake

        var newHid: OpaquePointer?
        if let err = hid_indigo_connect_rsd(adapter, handshake, &newHid) {
            let message = errorMessage(err)
            Self.log.info("CoreDeviceInput: hid connect failed: \(message)")
            lastFailure = "hid: " + message
            teardownAll(cooldown: true)
            return false
        }
        hid = newHid
        lastFailure = nil
        lastSessionActivity = Date()
        Self.onDebug?("coredevice session up via \(host)")
        Self.log.info("CoreDeviceInput: session up (tunnel → RSD → indigo)")
        Self.onSessionRecovered?()
        return true
    }

    /// Open the displayservice media stream that authenticates HID events.
    private func ensureGate() -> Bool {
        if gate != nil { return true }
        guard let adapter, let handshake else { return false }
        var newGate: OpaquePointer?
        if let err = display_gate_start_rsd(adapter, handshake, 1, &newGate) {
            let message = errorMessage(err)
            Self.log.info("CoreDeviceInput: media gate failed: \(message)")
            lastFailure = "gate: " + message
            teardownAll(cooldown: true)
            return false
        }
        gate = newGate
        if let newGate { startReader(newGate) }
        return true
    }

    /// Close the gate after `gateIdle` without events (its encoder load isn't
    /// free); the session itself stays for the next burst. A watching page
    /// keeps it open: its frames are the point.
    private func scheduleGateIdle() {
        gateWorkItem?.cancel()
        guard !displayWanted else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.closeGate()
        }
        gateWorkItem = item
        queue.asyncAfter(deadline: .now() + Self.gateIdle, execute: item)
    }

    private func closeGate() {
        guard let gate else { return }
        self.gate = nil
        // The reader blocks on the handle: let it finish before freeing.
        stopReader()
        if let err = display_gate_stop_rsd(gate) {
            Self.log.info("CoreDeviceInput: gate stop: \(self.errorMessage(err))")
        }
        Self.onDisplayStopped?()
    }

    /// The media stream went silent while someone watched: the gate's
    /// displayservice stream is dead even though the session and input still
    /// answer. Close it — onDisplayStopped moves viewers to screenshots —
    /// and start a fresh one; its first frames prove the stream before
    /// ScreenStream flips the lanes native again.
    func recycleGate() {
        queue.sync {
            guard gate != nil else { return }
            closeGate()
            _ = ensureGate()
        }
    }

    // MARK: - Display reader

    /// Read the gate's video socket on its own thread until stopped. The HID
    /// path never waits on it: reads time out after 200 ms.
    private func startReader(_ gate: OpaquePointer) {
        stopReader()
        sentConfig = false
        readerLock.lock()
        readerStop = false
        readerLock.unlock()
        let done = DispatchSemaphore(value: 0)
        readerDone = done
        let thread = Thread { [weak self] in
            self?.readLoop(gate)
            done.signal()
        }
        thread.name = "loopctrl.coredevice-display"
        thread.qualityOfService = .userInitiated
        readerThread = thread
        thread.start()
    }

    private func stopReader() {
        readerLock.lock()
        readerStop = true
        readerLock.unlock()
        _ = readerDone?.wait(timeout: .now() + 1)
        readerThread = nil
        readerDone = nil
    }

    private func readerStopped() -> Bool {
        readerLock.lock()
        defer { readerLock.unlock() }
        return readerStop
    }

    private func readLoop(_ gate: OpaquePointer) {
        var buffer = Data()
        while !readerStopped() {
            var data: UnsafeMutablePointer<UInt8>?
            var length: UInt = 0
            let error = display_gate_read_rsd(gate, 200, &data, &length)
            if let error {
                let message = errorMessage(error)
                Self.log.info("CoreDeviceInput: display read failed: \(message)")
                Self.onDebug?("display read failed: \(message)")
                Self.onDisplayStopped?()
                break
            }
            guard let data, length > 0 else { continue }
            buffer.append(data, count: Int(length))
            idevice_bytes_free(data, length)
            while let unit = nextAccessUnit(&buffer) {
                deliver(unit, gate: gate)
            }
        }
    }

    /// Everything up to the next access-unit delimiter (the AUD the
    /// depacketizer inserts between frames), or nil while incomplete.
    private func nextAccessUnit(_ buffer: inout Data) -> Data? {
        let bytes = [UInt8](buffer)
        var starts: [Int] = []
        var i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1,
               i + 5 < bytes.count, bytes[i + 3] == 0x46, bytes[i + 4] == 0x01 {
                starts.append(i)
                i += 5
            } else {
                i += 1
            }
        }
        let cut: Int
        if starts.count >= 2 { cut = starts[1] }
        else if starts.count == 1, starts[0] > 0 { cut = starts[0] }
        else { return nil }
        let unit = Data(buffer.prefix(cut))
        buffer.removeFirst(cut)
        return unit
    }

    /// Hand one access unit over as AVCC. The decoder configuration carries
    /// the parameter sets, so they and the AUD stay out of the sample.
    private func deliver(_ annexB: Data, gate: OpaquePointer) {
        if !sentConfig {
            var sets: UnsafeMutablePointer<UInt8>?
            var setsLength: UInt = 0
            if display_gate_parameter_sets_rsd(gate, &sets, &setsLength) == nil,
               let sets, setsLength > 0 {
                let blob = Data(bytes: sets, count: Int(setsLength))
                idevice_bytes_free(sets, setsLength)
                Self.onDisplayConfig?(blob)
                sentConfig = true
            }
        }

        var samples: [(start: Int, end: Int)] = []
        let bytes = [UInt8](annexB)
        var i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                let start = (i > 0 && bytes[i - 1] == 0) ? i - 1 : i
                samples.append((start, i + 3))
                i += 3
            } else {
                i += 1
            }
        }

        var out = Data(capacity: annexB.count)
        var keyframe = false
        for (index, nal) in samples.enumerated() {
            let end = index + 1 < samples.count ? samples[index + 1].start : bytes.count
            var last = end
            while last > nal.end, bytes[last - 1] == 0 { last -= 1 }
            guard last > nal.end else { continue }
            let type = (bytes[nal.end] >> 1) & 0x3f
            if type == 35 || type == 32 || type == 33 || type == 34 { continue }
            var length = UInt32(last - nal.end).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(contentsOf: bytes[nal.end..<last])
            if type <= 31, type >= 16 { keyframe = true }
        }
        guard !out.isEmpty else { return }
        Self.onDisplayFrame?(out, keyframe, UInt64(CACurrentMediaTime() * 1_000_000))
    }

    private func teardownAll(cooldown: Bool) {
        if hid != nil { lastSessionActivity = Date() }
        closeGate()
        if let hid { hid_indigo_free(hid) }
        hid = nil
        if let handshake { rsd_handshake_free(handshake) }
        handshake = nil
        if let adapter { adapter_free(adapter) }
        adapter = nil
        cooldownUntil = cooldown ? Date().addingTimeInterval(Self.cooldown) : .distantPast
    }

    /// Extracts the message and frees the FFI error. Consuming: call once.
    private func errorMessage(_ err: UnsafeMutablePointer<IdeviceFfiError>?) -> String {
        guard let err else { return "unknown error" }
        let text = err.pointee.message.map { String(cString: $0) } ?? "code \(err.pointee.code)"
        idevice_error_free(err)
        return text
    }

    /// Where on-device pairing writes the RemotePairing record (mirrors
    /// PairingFileStore.storedURL in LoopCtrlApp).
    private static func pairingPath() -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        return base.appendingPathComponent("Pairing/pairingFile.plist").path
    }

    /// Cellular + VPN is the one place the 10.7.0.1 loopback doesn't answer
    /// (errno 61 on the dial). WrapPin documents the workaround: turn cellular
    /// data off so only the tunnel route remains, let the pairing form, then
    /// re-enable — established flows keep their pinned route. Guided once per
    /// failure, and only for the known signature so a Tailscale-only path or a
    /// dead VPN doesn't advise the dance pointlessly.
    private func cellularLoopbackHint(_ probeReason: String) -> String? {
        guard probeReason.contains("errno 61"),
              let path = lastPath,
              path.usesInterfaceType(.cellular),
              !path.usesInterfaceType(.wifi),
              path.usesInterfaceType(.other) else { return nil }
        return "cellular blocks the LocalDevVPN loopback — turn cellular data off, "
             + "wait for the tunnel to answer, then turn it back on"
    }

    /// Where this device's `remoted` answers, or the reasons it didn't.
    ///
    /// 10.7.0.1 is the documented LocalDevVPN/Shadowrocket loopback. 127.0.0.1
    /// is tried too: if `remoted` is bound on the device's own loopback, the
    /// whole path needs no VPN at all (and Tailscale can keep the VPN slot).
    /// A bare TCP connect is not enough either: a proxy's tunnel completes the
    /// handshake for any address it captures, whether or not the device is
    /// behind it, so the probe sends an RPPairing frame and wants the magic.
    private static func tunnelProbe() -> (host: String?, reason: String) {
        var reasons: [String] = []
        for host in [tunnelAddress, "127.0.0.1"] {
            let result = probeTunnel(host: host)
            Self.onDebug?("tunnel probe \(host):\(tunnelPort) → \(result.ok ? "answering" : result.reason)")
            if result.ok { return (host, "ok") }
            reasons.append("\(host): \(result.reason)")
        }
        return (nil, reasons.joined(separator: "; "))
    }

    private static func probeTunnel(host: String) -> (ok: Bool, reason: String) {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = tunnelPort.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return (false, "bad address")
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return (false, "no socket") }
        defer { close(fd) }
        // A listener whose accept queue is full drops the SYN, and a blocking
        // connect() waits out the kernel's retries (~75 s): bound it by hand.
        let flags = fcntl(fd, F_GETFL, 0)
        fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let result = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0, errno == EINPROGRESS {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, 1000) > 0 else {
                fcntl(fd, F_SETFL, flags)
                return (false, "connect timed out")
            }
            var soError: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen)
            guard soError == 0 else {
                fcntl(fd, F_SETFL, flags)
                return (false, "connect failed (errno \(soError))")
            }
        } else if result != 0 {
            let code = errno
            fcntl(fd, F_SETFL, flags)
            return (false, "connect failed (errno \(code))")
        }
        fcntl(fd, F_SETFL, flags)
        var tv = timeval(tv_sec: 2, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let magic = Data("RPPairing".utf8)
        let json = #"{"message":{"plain":{"_0":{"request":{"_0":{"handshake":{"_0":{"hostOptions":{"attemptPairVerify":true},"wireProtocolVersion":19}}}}}}},"originatedBy":"host","sequenceNumber":0}"#
        let body = Data(json.utf8)
        var frame = magic
        frame.append(UInt8(body.count >> 8))
        frame.append(UInt8(body.count & 0xff))
        frame.append(body)
        frame.withUnsafeBytes { _ = send(fd, $0.baseAddress, $0.count, 0) }

        var reply = [UInt8](repeating: 0, count: 4096)
        let count = recv(fd, &reply, reply.count, 0)
        guard count > 0 else { return (false, "no RPPairing reply") }
        guard Data(reply.prefix(count)).prefix(magic.count) == magic else {
            return (false, "answered, but not RPPairing")
        }
        return (true, "ok")
    }
}

#else

/// Stub for targets that don't link IDevice (LoopCtrlKitTests): the input
/// backend reports unavailable and callers fall back to XCTest.
final class CoreDeviceInput {
    static let shared = CoreDeviceInput()

    struct Status {
        let state: String
        let input: String
        let reason: String?
    }

    private static let log = Logger(subsystem: "top.ebato.loopctrl", category: "coredevice-input")
    static var onDisplayFrame: ((Data, Bool, UInt64) -> Void)?
    static var onDisplayConfig: ((Data) -> Void)?
    /// Diagnostics for the runner's log (the app's own os_log doesn't reach
    /// the RPC logs view).
    static var onDebug: ((String) -> Void)?
    /// The display stream stopped (gate closed, read error): viewers fed by
    /// it must fall back to screenshots instead of waiting for frames.
    static var onDisplayStopped: (() -> Void)?
    /// A session just came up after being down: lanes that fell back to
    /// screenshots can go native again.
    static var onSessionRecovered: (() -> Void)?

    func startDisplay() -> Bool { false }
    func stopDisplay() {}
    func requestKeyframe() {}
    func recycleGate() {}
    func tap(x: Double, y: Double, width: Double, height: Double) -> Bool { false }
    func drag(fromX: Double, fromY: Double, toX: Double, toY: Double,
              width: Double, height: Double, duration: Double) -> Bool { false }
    func hold(x: Double, y: Double, width: Double, height: Double, duration: Double) -> Bool { false }
    func button(usagePage: UInt64, usage: UInt64, holdMs: Int) -> Bool { false }
    func key(usage: UInt64) -> Bool { false }
    var usable: Bool { false }
    func status() -> Status {
        Status(state: "unavailable", input: "xctest", reason: "not linked")
    }
}

#endif
