import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Network
import QuartzCore
import UIKit
import VideoToolbox

/// The live screen for `GET /stream` (docs/remote-control.md, "Stream").
///
/// One capture loop serves every viewer; each viewer has an encoder of its
/// own (a lane: its codec, its size, its bitrate), up to a few, after which
/// viewers that ask for the same thing share one. A viewer on a slow relay
/// and one on the LAN then no longer drag each other down, and one joining
/// doesn't rebuild the others' encoder. Frames are captured while anyone
/// watches and skipped while the screen doesn't change.
///
/// Viewers that acknowledge frames (`stream_ack`) also keep the queue short
/// end to end: a lane encodes nothing while frames are queueing on the way
/// to its viewer, and its bitrate follows what actually gets through. On a
/// link slower than the stream, that is the difference between a fraction
/// of a second and several seconds behind. Holding frames back before the
/// encoder rather than dropping encoded ones keeps the picture whole: the
/// next frame is an ordinary delta, not a keyframe the slow link would have
/// to carry too.
///
/// An encoder can stop without a word: iOS invalidates one made while
/// LoopCtrl was in front when it goes to the background, and from then on
/// frames go in and nothing comes out. So a lane whose encoder errs or falls
/// silent starts a new one, and every lane starts afresh when LoopCtrl
/// moves between foreground and background.
///
/// With the system broadcast on (Settings › System broadcast) and running,
/// the screen comes from iOS instead, through the LoopCtrlBroadcast extension:
/// it encodes each lane (`BroadcastWire`) and the lanes here only pass its
/// frames on, with everything else (acknowledgements, bitrate, keyframes) as
/// before. Screenshots take over again the moment the broadcast ends.
final class ScreenStream {
    static let shared = ScreenStream()

    /// Where log lines go (the runner's log buffer).
    static var onLog: ((String) -> Void)?
    /// How many are watching, whenever that changes (on the stream's queue).
    static var onViewersChange: ((Int) -> Void)?
    /// Where the phone answers on the LAN ("192.168.1.5:8300"), best first;
    /// empty without one. Sent with the state, so a page that came through
    /// the relay can try the direct path. Set by the runner.
    static var lanEndpoints: (() -> [String])?

    /// One screen frame in pixels, its JPEG bytes when the capture side
    /// produced them (equal bytes mean an unchanged screen), and pixels per
    /// point. Set by the runner.
    var grab: ((_ jpegQuality: Double) -> (image: CGImage, jpeg: Data?, scale: Double)?)?

    private let queue = DispatchQueue(label: "top.ebato.loopctrl.screenstream")
    private var viewers: [String: Viewer] = [:]
    private var lanes: [Lane] = []
    private var nextLane = 1
    /// Viewers beyond this share a lane (encoders aren't free).
    private static let maxLanes = 3
    /// This device would not make HEVC once; H.264 from then on.
    private var hevcUnavailable = false
    private var controller: DispatchSourceTimer?
    static let minBitrate = 300_000
    static let startBitrate = 2_000_000
    private var activeWorkers = 0
    private var workerCount = 3
    private var nextSlot: CFTimeInterval = 0
    private var captureSeq: UInt64 = 0
    private var encodedSeq: UInt64 = 0
    /// The newest capture's JPEG and when the screen last changed. A still
    /// screen is looked at a few times a second instead of at the full
    /// rate: each capture is a full-screen screenshot, and taking sixty a
    /// second of an unchanging screen only heats the phone, which then
    /// captures slower when it matters (a capture took 200 ms instead of 50
    /// on a warm phone).
    private var lastSeenJPEG: Data?
    private var changedAt: CFTimeInterval = 0
    private static let idleAfter: CFTimeInterval = 1
    private static let idleFPS = 10.0
    private let wake = DispatchSemaphore(value: 0)

    private var pools: [Size: CVPixelBufferPool] = [:]
    /// The extension, while a broadcast is running and taken.
    private var broadcast: BroadcastLink?
    /// The extension's connection between accept and its hello. It has to be
    /// held somewhere: every handler the link installs refers back weakly, so
    /// a local in `offered` would be deallocated before the hello is read and
    /// the broadcast would never start (only "connected" in the log, the
    /// stream still on screenshots).
    private var pendingBroadcast: BroadcastLink?
    private var broadcastListener: NWListener?
    /// The switch: whether to take the extension's connections at all.
    private var broadcastOn = false
    /// Failed listens in a row, for the backoff before the next.
    private var listenFailures = 0
    /// Which of `BroadcastWire.ports` the listener is on; each new listener
    /// takes the next one.
    private var portIndex = BroadcastWire.ports.count - 1
    /// Looks at the listener every few seconds while the switch is on.
    private var listenerWatch: DispatchSourceTimer?
    private var broadcastSync: DispatchSourceTimer?
    private var lastLanes: [BroadcastWire.Lane] = []
    private var lastHeartbeat: CFTimeInterval = 0
    /// The last keyframe asked of the device's own stream (RTCP PLI).
    private var nativeKeyAt: CFTimeInterval = 0
    /// The last frame the device's own stream produced (0 = none yet). A
    /// native lane with watchers and no frames for `nativeStall` means the
    /// stream may have stopped. RTCP distinguishes a still picture from a
    /// disconnected stream.
    private var nativeFrameAt: CFTimeInterval = 0
    /// Stay on screenshots while another capture client is active. Recovery
    /// waits for capture to clear and for a fresh native keyframe.
    private var nativeYielded = false
    private var captureClearSince: CFTimeInterval = 0
    private var nativeRecoveryAt: CFTimeInterval = 0
    private var nextNativeRecoveryAt: CFTimeInterval = 0
    /// Silence from the device stream, with someone watching, that counts as
    /// a dead stream (the PLI keepalive makes even a static screen produce
    /// an IDR every couple of seconds, so silence is never legitimate).
    static let nativeStall: CFTimeInterval = 10
    /// The device stream's decoder configuration, replayed to lanes that
    /// join after it was first read.
    fileprivate var nativeConfigCache: [String: Any]?
    /// The device stream's format, kept for the H.264 transcode: some
    /// browsers (including Windows installations without HEVC) cannot decode
    /// HEVC, and the CoreDevice engine has no XCTest screenshot to fall back
    /// to, so H.264 viewers get the device stream decoded and re-encoded here.
    private var nativeFormat: CMFormatDescription?
    private var h264Decoder: VTDecompressionSession?
    private var h264DecoderGeneration = 0
    private var h264AwaitingKeyframe = true
    private var h264DecodeFailureLogged = false
    private var h264DecodeFailures = 0
    private var loggedFirstNative = false
    static let heartbeatInterval: CFTimeInterval = 3
    /// The last frame came out (nearly) black: an app that hides its screen
    /// from capture (banking, payment), so viewers fall back to outlines.
    private var screenHidden = false
    /// Consecutive black screenshot frames; one is not enough to latch.
    private var blackFrames = 0
    private static let blackFramesToHide = 4
    /// Last source published to the app's home card.
    private var publishedSource = ""
    private var pointSize: (Double, Double) = (0, 0)
    let started = CACurrentMediaTime()
    private var statsSince = CACurrentMediaTime()
    // Where a frame's time goes, for the stats line in the log.
    private var captures = 0
    private var captureTime: CFTimeInterval = 0
    private var convertTime: CFTimeInterval = 0
    private var pausedTime: CFTimeInterval = 0

    private init() {
        // In front or not, LoopCtrl's encoders may not survive the move
        // (see above): start them afresh either way.
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let into = note.name == UIApplication.didEnterBackgroundNotification ? "background" : "foreground"
                self?.restartEncoders("LoopCtrl went to the \(into)")
                // iOS may have taken the listening socket while LoopCtrl was
                // suspended; listen again now rather than at the next look.
                if into == "foreground" { self?.queue.async { self?.checkBroadcastListener() } }
            }
        }
        NotificationCenter.default.addObserver(forName: UIScreen.capturedDidChangeNotification, object: nil, queue: .main) {
            [weak self] _ in
            guard UIScreen.main.isCaptured else { return }
            self?.queue.async { self?.captureBegan() }
        }
        // A turn of the device goes to every viewer as it is learned.
        CoreDeviceOrientation.shared.onChange = { [weak self] in
            self?.queue.async { self?.sendStateToViewers() }
        }
        // The system broadcast is always taken when the user starts one
        // (home screen row, or `system_broadcast` from a remote page).
        queue.async { self.setBroadcast(true) }
        UserDefaults.standard.set("capture", forKey: InProcessRunnerControl.sourceKey)
    }

    func log(_ message: String) {
        NSLog("LoopCtrl stream: %@", message)
        Self.onLog?("🎥 " + message)
    }

    // MARK: - Viewers

    func add(_ connection: NWConnection, request: ScreenStreamRequest) {
        let captured = Thread.isMainThread ? UIScreen.main.isCaptured
            : DispatchQueue.main.sync { UIScreen.main.isCaptured }
        let id = SecureEnvelope.randomBytes(8)?.hexString ?? UUID().uuidString
        let viewer = Viewer(id: id, connection: connection, sealer: ScreenStreamSealer(pairingKey: request.key),
                            codec: request.codec, acks: request.acks)
        queue.async {
            if captured, self.viewers.isEmpty, !CoreDeviceInput.shared.displayIsOpen {
                self.nativeYielded = true
                CoreDeviceInput.shared.setDisplayYielded(true)
                self.log("screen already captured by another client — using screenshots")
            }
            self.viewers[id] = viewer
            _ = CoreDeviceInput.shared.startAudio()
            let lane = self.lane(for: viewer, quality: request.quality)
            viewer.lane = lane
            // Decide the lane's source before the viewer is attached: a
            // cached configuration can then be set on the lane without
            // writing to a connection whose HELLO hasn't gone out yet.
            if lane.native {
                if lane.codec == .hevc {
                    if let config = self.nativeConfigCache { lane.nativeConfig(config) }
                } else {
                    self.ensureH264Decoder()
                }
            } else if !self.nativeYielded, self.broadcast == nil, CoreDeviceInput.shared.startDisplay() {
                lane.native = true
                lane.forceKeyframe = false
                self.nativeFrameAt = CACurrentMediaTime()
                if lane.codec == .hevc {
                    if let config = self.nativeConfigCache { lane.nativeConfig(config) }
                } else {
                    self.h264AwaitingKeyframe = true
                    self.ensureH264Decoder()
                }
            }
            lane.viewers.append(viewer)
            lane.forceKeyframe = true
            // The device's own HEVC stream replaces the screenshot encoder
            // for this lane: full rate, no capture. Falls back silently when
            // the CoreDevice path is unavailable (no pairing record, tunnel
            // down, or a broadcast already supplying frames).
            if lane.native { CoreDeviceInput.shared.requestKeyframe() }
            if let workers = request.workers { self.workerCount = min(max(workers, 1), 3) }
            self.log("viewer joined lane \(lane.id) (\(self.viewers.count) watching, \(request.quality.rawValue), "
                     + "\(request.codec.rawValue)\(request.acks ? ", acknowledging" : "")"
                     + "\(viewer.sealer.encrypted ? ", encrypted" : ""))")
            if let client = request.client {
                viewer.client = client
                RemoteSession.shared.watch(tok: client, name: AuthManager.shared.clientName(forTokenId: client) ?? client)
            }
            viewer.start(onClose: { self.queue.async { self.remove(id) } })
            if let config = lane.config { viewer.sendConfig(config) }
            self.sendStateToViewers()
            Self.onViewersChange?(self.viewers.count)
            self.startCaptureIfNeeded()
            self.startController()
            self.wake.signal()
        }
    }

    /// A lane of its own while there are few, else one that already makes
    /// what this viewer asked for (or the closest to it).
    private func lane(for viewer: Viewer, quality: ScreenStreamRequest.Quality) -> Lane {
        let codec: ScreenStreamRequest.Codec = hevcUnavailable ? .h264 : viewer.codec
        if lanes.count < Self.maxLanes {
            let bitrate = viewer.acks ? min(quality.bitsPerSecond, Self.startBitrate) : quality.bitsPerSecond
            let lane = Lane(id: nextLane, quality: quality, codec: codec, bitrate: bitrate, stream: self)
            nextLane += 1
            lanes.append(lane)
            return lane
        }
        let lane = lanes.first { $0.quality == quality && $0.codec == codec }
            ?? lanes.first { $0.quality == quality }
            ?? lanes.min { $0.viewers.count < $1.viewers.count }!
        // One encoder serves them all: HEVC only if everyone can decode it.
        if lane.codec == .hevc && codec == .h264 {
            lane.codec = .h264
            if lane.native {
                self.h264AwaitingKeyframe = true
                self.ensureH264Decoder()
                CoreDeviceInput.shared.requestKeyframe()
            }
            lane.restart(nil)
        }
        return lane
    }

    /// The service stopped: end every viewer's stream now, whatever the
    /// listener's own connection bookkeeping did with its socket, so no lane
    /// keeps asking for the device display (and with it the tunnel).
    func closeAll(_ reason: String) {
        queue.async {
            guard !self.viewers.isEmpty else { return }
            self.log("closing \(self.viewers.count) viewer(s): \(reason)")
            for viewer in self.viewers.values { viewer.close() }
        }
    }

    private func remove(_ id: String) {
        guard let viewer = viewers.removeValue(forKey: id) else { return }
        if let client = viewer.client { RemoteSession.shared.unwatch(tok: client) }
        if let lane = viewer.lane {
            lane.viewers.removeAll { $0 === viewer }
            if lane.viewers.isEmpty {
                lane.teardown()
                lanes.removeAll { $0 === lane }
            }
        }
        log("viewer left (\(viewers.count) watching)")
        self.sendStateToViewers()
        Self.onViewersChange?(viewers.count)
        if !lanes.contains(where: \.native) { CoreDeviceInput.shared.stopDisplay() }
        CoreDeviceInput.shared.stopAudio()
        if !lanes.contains(where: { $0.native && $0.codec == .h264 }) { resetH264Decoder() }
        if viewers.isEmpty {
            nativeYielded = false
            captureClearSince = 0
            nativeRecoveryAt = 0
            CoreDeviceInput.shared.setDisplayYielded(false)
            pools.removeAll()
            controller?.cancel()
            controller = nil
        }
    }

    /// Tell every viewer who holds control and whether the owner paused (the
    /// runner calls this when `RemoteSession` changes).
    func broadcastState() {
        queue.async {
            if RemoteSession.shared.paused { self.log("paused by the owner: no frames until they resume") }
            let state = self.stateFields()
            for viewer in self.viewers.values { viewer.sendState(state) }
            if !RemoteSession.shared.paused {
                for lane in self.lanes { lane.forceKeyframe = true; lane.lastJPEG = nil }
                self.wake.signal()
            }
        }
    }

    /// The gate was refused (or came back): the viewers learn why input does
    /// not work.
    func inputBlockChanged() {
        queue.async {
            self.sendStateToViewers()
            if !CoreDeviceInput.shared.inputBlocked { self.wake.signal() }
        }
    }

    /// Someone's action to every viewer, as it happens, for the page to draw
    /// (docs/remote-control.md, "Actions on screen"). Each page leaves out
    /// its own: it drew those already.
    func showAction(_ fields: [String: JSONValue]) {
        queue.async {
            for viewer in self.viewers.values { viewer.sendAction(fields) }
        }
    }

    private func stateFields() -> [String: JSONValue] {
        var fields = RemoteSession.shared.state()
        // Only a source that can see it reports hidden: screenshots (draw)
        // and the broadcast extension. The device's display stream never
        // draws, so once any lane is native a stale latch is dropped here and
        // nothing is reported (mixed lanes included: the source is "device").
        if broadcast == nil, lanes.contains(where: \.native) {
            screenHidden = false
            blackFrames = 0
        }
        fields["hidden"] = .bool(screenHidden)
        fields["page"] = .int(PageUpdate.servedVersion)
        let native = lanes.contains(where: \.native)
        // A running broadcast drops the device stream's frames (nativeFrame),
        // so for the app it is the source even when lanes still carry the
        // native flag.
        let source = broadcast != nil ? "broadcast" : native ? "device" : "capture"
        fields["source"] = .string(source)
        fields["input_blocked"] = .bool(CoreDeviceInput.shared.inputBlocked)
        // The device's own orientation (the orientation service's last reply),
        // for the page to turn the device by. Absent until it has been learned.
        if let orientation = CoreDeviceOrientation.shared.known { fields["device_orientation"] = .string(orientation) }
        publishSource(source)
        if let lan = Self.lanEndpoints?(), !lan.isEmpty { fields["lan"] = .array(lan.map(JSONValue.string)) }
        return fields
    }

    /// Keep the app's broadcast row honest: UIScreen.isCaptured is true for
    /// CoreDevice/Device Hub captures too, so the row needs the stream's real
    /// source rather than that global flag. Called wherever the state goes out,
    /// which is every time lanes or the broadcast change.
    private func publishSource(_ source: String) {
        guard source != publishedSource else { return }
        publishedSource = source
        UserDefaults.standard.set(source, forKey: InProcessRunnerControl.sourceKey)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: InProcessRunnerControl.stateChanged,
                                            object: nil, userInfo: ["source": source])
        }
    }

    /// The viewer has everything up to the frame stamped `micros`, and saw
    /// it arrive `queueMs` later than the quickest frame lately (nil from a
    /// client that doesn't measure). `wantsKey`: its decoder dropped frames
    /// or failed, and shows nothing new until a keyframe.
    func ack(viewer: String, micros: UInt64, queueMs: Double?, wantsKey: Bool = false) {
        queue.async {
            guard let v = self.viewers[viewer] else { return }
            v.ack(upTo: micros, queue: queueMs.map { $0 / 1000 })
            if wantsKey {
                v.wantKeyframe()
                // Also the page's way to check the whole path when an action
                // brought no new frame: the lane makes a keyframe now, and one
                // whose encoder died starts a new one on the way.
                v.lane?.lastForcedAt = 0
                self.wake.signal()
            }
        }
    }

    /// Start every encoder afresh (on any queue).
    func restartEncoders(_ reason: String) {
        queue.async {
            guard !self.lanes.isEmpty else { return }
            self.log("\(reason): starting the encoders afresh")
            // A native H.264 lane still owns a phone-side encoder (the
            // transcode), so iOS can invalidate it just like a screenshot
            // encoder. Native HEVC lanes have nothing to restart.
            for lane in self.lanes where !lane.native || lane.codec == .h264 { lane.restart(nil) }
            self.wake.signal()
        }
    }

    // MARK: - Once a second

    private func startController() {
        guard controller == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.heartbeat()
            for lane in self.lanes {
                lane.checkHealth()
                lane.adjustBitrate()
            }
            for viewer in self.viewers.values where viewer.stuck {
                self.log("a viewer took nothing for \(Int(Viewer.stuckAfter)) s: closing its stream")
                viewer.close()
            }
            // The RTP reader sends receiver feedback. Keyframes are requested
            // only for viewers waiting to decode, avoiding periodic IDR bursts
            // while a healthy moving picture is already being delivered.
            let now = CACurrentMediaTime()
            if self.nativeYielded {
                DispatchQueue.main.async {
                    let captured = UIScreen.main.isCaptured
                    self.queue.async { self.checkNativeRecovery(captured: captured) }
                }
            }
            if now - self.nativeKeyAt > 2,
               self.lanes.contains(where: { $0.native && $0.viewers.contains(where: \.waitingForKeyframe) }) {
                self.nativeKeyAt = now
                CoreDeviceInput.shared.requestKeyframe()
            }
            // Another display client can take the device's video stream.
            // Give up our gate and keep serving screenshots. Reopening it
            // immediately makes the two clients repeatedly take each other's
            // stream, leaving viewers frozen between recoveries.
            if self.lanes.contains(where: { $0.native && !$0.viewers.isEmpty }),
               self.nativeFrameAt == 0 || now - self.nativeFrameAt > Self.nativeStall,
               !CoreDeviceInput.shared.displayIsAlive {
                self.nativeFrameAt = now
                self.nativeYielded = true
                self.captureClearSince = 0
                CoreDeviceInput.shared.setDisplayYielded(true)
                self.log("device stream silent with watchers — yielding the gate and using screenshots")
                CoreDeviceInput.shared.stopDisplayNow()
            }
        }
        timer.resume()
        controller = timer
    }

    private func checkNativeRecovery(captured: Bool) {
        guard nativeYielded, !viewers.isEmpty, broadcast == nil else { return }
        let now = CACurrentMediaTime()
        if nativeRecoveryAt > 0 {
            if now - nativeRecoveryAt > 5 {
                nativeRecoveryAt = 0
                nextNativeRecoveryAt = now + 10
                CoreDeviceInput.shared.stopDisplayNow()
                log("native recovery produced no keyframe — keeping screenshots")
            }
            return
        }
        guard !captured, now >= nextNativeRecoveryAt else {
            captureClearSince = 0
            return
        }
        if captureClearSince == 0 { captureClearSince = now }
        guard now - captureClearSince >= 2 else { return }
        captureClearSince = 0
        nativeRecoveryAt = now
        log("other screen capture ended — probing the device display stream")
        guard CoreDeviceInput.shared.startDisplay() else {
            nativeRecoveryAt = 0
            nextNativeRecoveryAt = now + 10
            return
        }
        CoreDeviceInput.shared.requestKeyframe()
    }

    /// Every few seconds, the state again: a still screen sends no frames, and
    /// without this the page couldn't tell it from a link that died quietly.
    private func heartbeat() {
        let now = CACurrentMediaTime()
        guard now - lastHeartbeat >= Self.heartbeatInterval else { return }
        lastHeartbeat = now
        let state = stateFields()
        for viewer in viewers.values { viewer.sendState(state) }
    }

    /// Capture now instead of at the next tick: something on screen just
    /// changed because of an action.
    func nudge() {
        queue.async { self.changedAt = CACurrentMediaTime() }
        wake.signal()
    }

    // MARK: - System broadcast (on `queue`)

    /// End a running broadcast (the extension finishes and iOS stops
    /// recording); the listener stays up for the next one.
    func stopBroadcast() {
        queue.async { self.broadcast?.stop() }
    }

    /// Take the extension's connections, or stop taking them (and end a
    /// broadcast that is running).
    private func setBroadcast(_ on: Bool) {
        broadcastOn = on
        if !on {
            listenerWatch?.cancel()
            listenerWatch = nil
            broadcastListener?.cancel()
            broadcastListener = nil
            broadcast?.stop()
            return
        }
        checkBroadcastListener()
        guard listenerWatch == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.checkBroadcastListener() }
        timer.resume()
        listenerWatch = timer
    }

    /// Listen, unless a listener is already up or on its way up (`fresh`:
    /// listen anew even then). A listener that failed, was taken by iOS
    /// while LoopCtrl was suspended, or never bound is replaced; once it was
    /// simply left there, and the extension's every connection was refused
    /// until LoopCtrl was killed and opened again.
    ///
    /// Each new listener takes the next of `BroadcastWire.ports`, and none
    /// shares its port: the socket of a listener lost while suspended can
    /// keep its port, completing connections nobody ever takes, and a new
    /// listener sharing that port did not get them either. A port still
    /// held that way is simply skipped.
    private func checkBroadcastListener(fresh: Bool = false) {
        guard broadcastOn else { return }
        if let listener = broadcastListener {
            switch listener.state {
            case .ready, .setup: if !fresh { return }
            default: break
            }
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            broadcastListener = nil
        }
        portIndex = (portIndex + 1) % BroadcastWire.ports.count
        let number = BroadcastWire.ports[portIndex]
        guard let port = NWEndpoint.Port(rawValue: number) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        params.allowLocalEndpointReuse = false
        guard let listener = try? NWListener(using: params) else {
            log("system broadcast: could not listen on \(number)")
            listenAgainLater()
            return
        }
        listener.newConnectionHandler = { [weak self] connection in self?.offered(connection) }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.broadcastListener === listener else { return }
            switch state {
            case .ready:
                self.log("system broadcast: listening on \(number)")
                self.listenFailures = 0
            case .failed(let error), .waiting(let error):
                self.log("system broadcast: listener on \(number) down (\(error)), listening again")
                listener.stateUpdateHandler = nil
                listener.cancel()
                self.broadcastListener = nil
                self.listenAgainLater()
            case .cancelled:
                self.broadcastListener = nil
                self.listenAgainLater()
            default:
                break
            }
        }
        listener.start(queue: queue)
        broadcastListener = listener
    }

    /// iOS started recording the screen: the extension is about to connect.
    /// Unless one is connected already, listen anew, on a port no listener
    /// of an earlier spell (one lost while LoopCtrl was suspended) can hold.
    private func captureBegan() {
        guard broadcastOn, broadcast == nil else { return }
        log("system broadcast: the screen is being recorded, listening anew")
        checkBroadcastListener(fresh: true)
    }

    /// 0.5, 1, 2, 4, then every 5 seconds.
    private func listenAgainLater() {
        let delay = min(0.5 * pow(2, Double(listenFailures)), 5)
        listenFailures += 1
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.checkBroadcastListener() }
    }

    /// A connection to the extension's port. Only one, and only while iOS
    /// says the screen is being captured: another app on the phone could
    /// reach a loopback port too, but it can't make the screen be recorded.
    /// The extension connects the moment the broadcast starts, a little
    /// before iOS counts the screen as captured: wait for that. With LoopCtrl
    /// in the background iOS may say so late, so wait up to 15 seconds.
    private func offered(_ connection: NWConnection, since: CFTimeInterval = CACurrentMediaTime()) {
        DispatchQueue.main.async {
            let captured = UIScreen.main.isCaptured
            self.queue.async {
                let waited = CACurrentMediaTime() - since
                if !captured && waited < 15 {
                    self.queue.asyncAfter(deadline: .now() + 0.2) { self.offered(connection, since: since) }
                    return
                }
                guard captured, self.broadcastOn else {
                    self.log("system broadcast: refused a connection (\(captured ? "the stream is shutting down" : "the screen is not being captured"))")
                    connection.cancel()
                    return
                }
                // Only one extension runs at a time, and it connects again only
                // once it has lost its connection: a new one means the old one
                // is gone, even if its close never reached us. Refusing it here
                // kept the stream on screenshots until LoopCtrl was killed.
                if let old = self.broadcast {
                    self.log("system broadcast: a new connection replaces the open one")
                    old.cancel()
                }
                self.log(String(format: "system broadcast: connected (screen captured after %.1f s)", waited))
                // A retry can arrive before the previous connection's close
                // callback; drop that one rather than leaking it.
                self.pendingBroadcast?.cancel()
                let link = BroadcastLink(connection: connection, queue: self.queue, stream: self)
                self.pendingBroadcast = link
                link.start()
            }
        }
    }

    fileprivate func broadcastStarted(_ link: BroadcastLink) {
        guard broadcast == nil else { return link.stop() }
        if pendingBroadcast === link { pendingBroadcast = nil }
        broadcast = link
        link.welcome()
        log("system broadcast started: the screen now comes from iOS")
        resetH264Decoder()
        for lane in lanes { lane.restart(nil) }
        lastLanes = []
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.05)
        timer.setEventHandler { [weak self] in self?.syncBroadcast() }
        timer.resume()
        broadcastSync = timer
        sendStateToViewers()
    }

    /// A connection that closed before saying hello (the extension gave up,
    /// or a newer one replaced it). Only the pending slot is affected.
    fileprivate func broadcastLinkClosed(_ link: BroadcastLink) {
        if pendingBroadcast === link { pendingBroadcast = nil }
    }

    fileprivate func broadcastEnded(_ link: BroadcastLink) {
        guard broadcast === link else { return }
        broadcast = nil
        broadcastSync?.cancel()
        broadcastSync = nil
        resetH264Decoder()
        for lane in lanes { lane.restart(nil) }
        // `restart` clears each lane's decoder configuration. A lane on the
        // device's own stream gets no encoder to make a new one, so without
        // this its frames were dropped until the page gave up and rejoined
        // (8-10 s of a frozen picture after every broadcast).
        if lanes.contains(where: \.native), !CoreDeviceInput.shared.displayIsAlive,
           !CoreDeviceInput.shared.startDisplay() {
            // The display stream can't come back: screenshots, now.
            for lane in lanes where lane.native { lane.native = false }
        }
        if lanes.contains(where: \.native) {
            for lane in lanes where lane.native && lane.codec == .hevc {
                if let config = nativeConfigCache { lane.nativeConfig(config) }
            }
            if lanes.contains(where: { $0.native && $0.codec == .h264 }) {
                ensureH264Decoder()
                h264AwaitingKeyframe = true
            }
            nativeFrameAt = CACurrentMediaTime()
            nativeKeyAt = 0
            CoreDeviceInput.shared.requestKeyframe()
            log("system broadcast ended: back to the device display stream")
        } else {
            log("system broadcast ended: back to screenshots")
        }
        if !viewers.isEmpty { startCaptureIfNeeded() }
        sendStateToViewers()
    }

    /// Twenty times a second: what each lane needs from the extension, sent
    /// when it changed or a keyframe is wanted.
    private func syncBroadcast() {
        guard let broadcast else { return }
        let now = CACurrentMediaTime()
        // As the capture loop does: a viewer waiting for a keyframe gets one,
        // at most once a second, even on a still screen.
        for lane in lanes where !lane.forceKeyframe && now - lane.lastForcedAt > 1
            && lane.viewers.contains(where: \.waitingForKeyframe) {
            lane.forceKeyframe = true
            lane.lastForcedAt = now
        }
        let specs = lanes.map { $0.broadcastSpec() }
        guard specs != lastLanes || specs.contains(where: \.key) else { return }
        lastLanes = specs
        broadcast.send(lanes: specs)
    }

    fileprivate func broadcastMessage(_ kind: BroadcastWire.Kind, _ payload: Data) {
        switch kind {
        case .config:
            guard let c = try? JSONDecoder().decode(BroadcastWire.Config.self, from: payload),
                  let lane = lanes.first(where: { UInt32($0.id) == c.lane }) else { return }
            pointSize = (c.pointWidth, c.pointHeight)
            lane.broadcastConfig(c)
        case .frame:
            guard let (id, keyframe, micros, unit) = BroadcastWire.parseFrame(payload),
                  let lane = lanes.first(where: { UInt32($0.id) == id }) else { return }
            // Stamped on the system clock; the stream counts from its start.
            let base = UInt64(started * 1_000_000)
            lane.broadcastFrame(unit, keyframe: keyframe, micros: micros > base ? micros - base : 0)
            changedAt = CACurrentMediaTime()
            logStats()
        case .hidden:
            guard let h = try? JSONDecoder().decode(BroadcastWire.Hidden.self, from: payload), h.hidden != screenHidden else { return }
            screenHidden = h.hidden
            log(h.hidden ? "screen hidden from capture (black frame): viewers show outlines" : "screen visible again")
            sendStateToViewers()
        default:
            break
        }
    }

    /// The state to every viewer now (who, paused, hidden, source).
    private func sendStateToViewers() {
        let state = stateFields()
        for viewer in viewers.values { viewer.sendState(state) }
    }

    // MARK: - From the device's own display stream

    /// The stream's decoder configuration (VPS/SPS/PPS as Annex-B), once,
    /// before its first frame.
    func nativeConfig(_ annexB: Data) {
        queue.async { self.applyNativeConfig(annexB) }
    }

    /// One encoded access unit, already AVCC, from CoreDeviceInput's reader.
    func nativeFrame(_ unit: Data, keyframe: Bool, micros: UInt64) {
        queue.async {
            guard self.broadcast == nil else { return }
            if self.nativeYielded {
                guard self.nativeRecoveryAt > 0, keyframe, self.nativeConfigCache != nil else { return }
                self.nativeYielded = false
                self.nativeRecoveryAt = 0
                CoreDeviceInput.shared.setDisplayYielded(false)
                self.log("device display recovered with a keyframe — leaving screenshot fallback")
            }
            self.nativeFrameAt = CACurrentMediaTime()
            // Lanes fell back to screenshots earlier (a stalled stream, a
            // gate that closed): frames arriving now prove the stream is
            // producing again — go native without waiting for a rejoin.
            if !self.lanes.contains(where: \.native), self.nativeConfigCache != nil {
                for lane in self.lanes where !lane.native {
                    lane.native = true
                    lane.forceKeyframe = false
                    if lane.codec == .hevc {
                        if let config = self.nativeConfigCache { lane.nativeConfig(config) }
                    } else {
                        self.ensureH264Decoder()
                    }
                }
                if self.lanes.contains(where: { $0.native && $0.codec == .h264 }) {
                    self.h264AwaitingKeyframe = true
                }
                self.sendStateToViewers()
            }
            if !self.loggedFirstNative {
                self.loggedFirstNative = true
                var nals: [String] = []
                var i = 0
                let bytes = [UInt8](unit)
                while i + 5 <= bytes.count {
                    let length = Int(bytes[i]) << 24 | Int(bytes[i + 1]) << 16
                        | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
                    guard length > 0, i + 4 + length <= bytes.count else { break }
                    nals.append("\(((bytes[i + 4] >> 1) & 0x3f)):\(length)")
                    i += 4 + length
                }
                self.log("native first frame \(unit.count)B, key \(keyframe), nals \(nals.joined(separator: ","))")
            }
            let base = UInt64(self.started * 1_000_000)
            let stamp = micros > base ? micros - base : 0
            for lane in self.lanes where lane.native && lane.codec == .hevc {
                lane.broadcastFrame(unit, keyframe: keyframe, micros: stamp)
            }
            if self.lanes.contains(where: { $0.native && $0.codec == .h264 }) {
                self.decodeNativeFrame(unit, keyframe: keyframe, micros: stamp)
            }
            self.changedAt = CACurrentMediaTime()
        }
    }

    /// Fan out raw CoreDeviceSystemAudio AAC-ELD access units as stream kind 5.
    func nativeAudio(_ unit: Data, micros: UInt64) {
        queue.async {
            guard self.broadcast == nil else { return }
            for viewer in self.viewers.values { viewer.sendAudio(unit, micros: micros) }
        }
    }

    /// The device's display stream stopped: native lanes go back to the
    /// screenshot encoders, so a viewer that was mid-stream keeps a picture.
    func displayStopped() {
        queue.async {
            self.resetH264Decoder()
            var changed = false
            for lane in self.lanes where lane.native {
                lane.native = false
                lane.forceKeyframe = true
                lane.lastJPEG = nil
                changed = true
            }
            guard changed else { return }
            self.log("device display stopped: falling back to screenshots")
            self.sendStateToViewers()
            self.startCaptureIfNeeded()
            self.wake.signal()
        }
    }

    /// The CoreDevice path came back: lanes that fell back to screenshots go
    /// native again — displayStopped()'s mirror. Viewers already attached get
    /// the device's hvcC through lane.nativeConfig, and the capture workers
    /// leave on their own once every lane is native.
    func upgradeLanes() {
        queue.async {
            guard self.broadcast == nil, !self.nativeYielded else { return }
            var changed = false
            for lane in self.lanes where !lane.native {
                guard CoreDeviceInput.shared.startDisplay() else { break }
                lane.native = true
                lane.forceKeyframe = false
                if lane.codec == .hevc {
                    if let config = self.nativeConfigCache { lane.nativeConfig(config) }
                } else {
                    self.ensureH264Decoder()
                }
                self.nativeFrameAt = CACurrentMediaTime()
                changed = true
            }
            guard changed else { return }
            if self.lanes.contains(where: { $0.native && $0.codec == .h264 }) {
                self.h264AwaitingKeyframe = true
            }
            CoreDeviceInput.shared.requestKeyframe()
            self.log("coredevice path recovered: lanes back on the device display stream")
            self.sendStateToViewers()
            self.wake.signal()
        }
    }

    private func applyNativeConfig(_ annexB: Data) {
        guard let format = Self.hevcFormat(annexB) else { return }
        nativeFormat = format
        resetH264Decoder()
        let dims = CMVideoFormatDescriptionGetDimensions(format)
        guard dims.width > 0, dims.height > 0,
              let atoms = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
              let hvcC = atoms["hvcC"] as? Data else { return }
        // The device pads its stream up to a multiple of 16; the real screen
        // is point size at panel scale, and the page crops the padding. The
        // stream is the display framebuffer: portrait whichever way the phone
        // or the app is turned (a landscape app arrives sideways inside it,
        // the page turns the whole device instead), so the crop and tap
        // space are always the portrait panel's. UIScreen in the runner stays
        // portrait too; short/long side makes that explicit.
        let screen = DispatchQueue.main.sync {
            (Double(UIScreen.main.bounds.width), Double(UIScreen.main.bounds.height), Double(UIScreen.main.scale))
        }
        let pointWidth = min(screen.0, screen.1)
        let pointHeight = max(screen.0, screen.1)
        let cropWidth = Int((pointWidth * screen.2).rounded())
        let cropHeight = Int((pointHeight * screen.2).rounded())
        let fresh: [String: Any] = [
            "codec": ScreenStreamSealer.codecString(hvcC: hvcC),
            "width": Int(dims.width), "height": Int(dims.height),
            "crop_width": cropWidth, "crop_height": cropHeight,
            "point_width": pointWidth, "point_height": pointHeight,
            "description": hvcC.base64EncodedString(),
        ]
        nativeConfigCache = fresh
        guard broadcast == nil else { return }
        for lane in lanes where lane.native && lane.codec == .hevc { lane.nativeConfig(fresh) }
        if lanes.contains(where: { $0.native && $0.codec == .h264 }) {
            ensureH264Decoder()
            h264AwaitingKeyframe = true
            CoreDeviceInput.shared.requestKeyframe()
        }
        log("native display: \(dims.width)x\(dims.height) (\(hvcC.count)B hvcC), crop \(cropWidth)x\(cropHeight)")
    }

    // MARK: - H.264 from the device's HEVC stream

    /// Create the HEVC decoder once the device stream's format is known.
    /// Called on the stream queue.
    private func ensureH264Decoder() {
        guard h264Decoder == nil, let nativeFormat else { return }
        var made: VTDecompressionSession?
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: nativeFormat,
            decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &made)
        guard status == noErr, let made else {
            log("h264 transcode: HEVC decoder could not start (\(status))")
            fallbackH264Lanes("decoder \(status)")
            return
        }
        h264Decoder = made
        h264DecoderGeneration += 1
        h264AwaitingKeyframe = true
        h264DecodeFailureLogged = false
        h264DecodeFailures = 0
        log("h264 transcode: decoding the device stream for H.264 viewers")
    }

    /// Drop the decoder with the stream it was built for. Callbacks already
    /// in flight are ignored through `h264DecoderGeneration`.
    private func resetH264Decoder() {
        h264DecoderGeneration += 1
        if let h264Decoder { VTDecompressionSessionInvalidate(h264Decoder) }
        h264Decoder = nil
        h264AwaitingKeyframe = true
    }

    /// No usable HEVC decode: H.264 viewers go back to screenshots, which is
    /// what the XCTest engine has and what the CoreDevice engine cannot give
    /// them. Better a slower picture than a permanently black one.
    private func fallbackH264Lanes(_ reason: String) {
        var changed = false
        for lane in lanes where lane.native && lane.codec == .h264 {
            lane.native = false
            lane.forceKeyframe = true
            lane.lastJPEG = nil
            changed = true
        }
        resetH264Decoder()
        guard changed else { return }
        log("h264 transcode unavailable (\(reason)): H.264 lanes back on screenshots")
        sendStateToViewers()
        startCaptureIfNeeded()
        wake.signal()
    }

    /// One AVCC access unit from the device's HEVC stream, decoded on the
    /// phone. A keyframe is where a new decoder can start; until one arrives
    /// the H.264 lane stays empty rather than showing a broken first frame.
    private func decodeNativeFrame(_ unit: Data, keyframe: Bool, micros: UInt64) {
        guard let format = nativeFormat, let decoder = h264Decoder else { return }
        guard keyframe || !h264AwaitingKeyframe,
              let sample = Self.makeSampleBuffer(unit, format: format, micros: micros) else { return }
        if keyframe { h264AwaitingKeyframe = false }
        let generation = h264DecoderGeneration
        let status = VTDecompressionSessionDecodeFrame(
            decoder, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil
        ) { [weak self] status, _, image, _, _ in
            guard let self else { return }
            if status != noErr {
                self.queue.async {
                    guard generation == self.h264DecoderGeneration else { return }
                    self.h264AwaitingKeyframe = true
                    self.h264DecodeFailures += 1
                    if self.h264DecodeFailures >= 3 {
                        self.fallbackH264Lanes("decode \(status)")
                        return
                    }
                    if !self.h264DecodeFailureLogged {
                        self.h264DecodeFailureLogged = true
                        self.log("h264 transcode: HEVC decode failed (\(status)); waiting for a keyframe")
                    }
                    CoreDeviceInput.shared.requestKeyframe()
                }
                return
            }
            guard let image else { return }
            self.queue.async {
                guard generation == self.h264DecoderGeneration else { return }
                self.h264DecodeFailures = 0
                self.encodeH264(image, micros: micros, sourceKeyframe: keyframe)
            }
        }
        if status != noErr {
            h264AwaitingKeyframe = true
            h264DecodeFailures += 1
            log("h264 transcode: decoder refused a frame (\(status))")
            if h264DecodeFailures >= 3 { fallbackH264Lanes("decode \(status)") }
        }
    }

    /// A decoded device frame into every native H.264 lane. The lane keeps
    /// its own encoder (bitrate, keyframes and health checks stay per
    /// viewer group); this only replaces the screenshot that used to feed it.
    private func encodeH264(_ image: CVImageBuffer, micros: UInt64, sourceKeyframe: Bool) {
        let sourceWidth = CVPixelBufferGetWidth(image)
        let sourceHeight = CVPixelBufferGetHeight(image)
        guard sourceWidth > 0, sourceHeight > 0 else { return }
        for lane in lanes where lane.native && lane.codec == .h264 {
            let (width, height) = ScreenStream.fit(
                width: sourceWidth, height: sourceHeight, longSide: lane.quality.longSide)
            let size = Size(width: width, height: height)
            guard lane.prepare(size: size) else { continue }
            if sourceKeyframe { lane.forceKeyframe = true }
            lane.encode(image, micros: micros)
        }
    }

    private static func makeSampleBuffer(_ avcc: Data, format: CMFormatDescription,
                                         micros: UInt64) -> CMSampleBuffer? {
        guard !avcc.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let replaced = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard replaced == noErr else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(micros), timescale: 1_000_000),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let status = withUnsafePointer(to: &timing) { timingPointer in
            var size = avcc.count
            return withUnsafePointer(to: &size) { sizePointer in
                CMSampleBufferCreateReady(
                    allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                    sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: timingPointer,
                    sampleSizeEntryCount: 1, sampleSizeArray: sizePointer, sampleBufferOut: &sample)
            }
        }
        return status == noErr ? sample : nil
    }

    /// A format description from Annex-B VPS/SPS/PPS, so CoreMedia builds the
    /// hvcC for us instead of a hand-rolled parser.
    private static func hevcFormat(_ annexB: Data) -> CMFormatDescription? {
        let bytes = [UInt8](annexB)
        var nals: [[UInt8]] = []
        var current: [UInt8] = []
        var i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                // A 4-byte start code's leading zero has already been
                // appended: it is not part of the parameter set.
                if current.last == 0 { current.removeLast() }
                if !current.isEmpty { nals.append(current) }
                current = []
                i += 3
            } else {
                current.append(bytes[i])
                i += 1
            }
        }
        // The loop stops once fewer than three bytes are left; they are
        // still part of the last NAL (two, on a PPS of eight).
        while i < bytes.count {
            current.append(bytes[i])
            i += 1
        }
        if !current.isEmpty { nals.append(current) }
        nals = nals.filter { $0.count > 2 }
        guard nals.count >= 3 else { return nil }

        func nest(_ index: Int, _ pointers: [UnsafePointer<UInt8>], _ sizes: [Int]) -> CMFormatDescription? {
            if index == nals.count {
                var format: CMFormatDescription?
                let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: nil, parameterSetCount: nals.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
                return status == noErr ? format : nil
            }
            return nals[index].withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return nil }
                return nest(index + 1, pointers + [base], sizes + [buffer.count])
            }
        }
        return nest(0, [], [])
    }

    // MARK: - Capture

    /// Capture runs on `workerCount` threads, paced to the frame rate in
    /// turn: one capture takes ~30 ms on a phone, so a second worker capturing
    /// while the first one's frame is being encoded is what lifts the stream
    /// from ~30 to 60 fps. Frames are stamped in the order their captures
    /// start; one that finishes after a later one is dropped.
    private func startCaptureIfNeeded() {
        guard broadcast == nil else { return }
        guard !lanes.allSatisfy(\.native) else { return }
        if activeWorkers == 0 {
            captures = 0
            captureTime = 0
            convertTime = 0
            pausedTime = 0
            statsSince = CACurrentMediaTime()
            nextSlot = 0
            log("capture started (\(workerCount) worker\(workerCount == 1 ? "" : "s"))")
        }
        while activeWorkers < workerCount {
            activeWorkers += 1
            let thread = Thread { [weak self] in self?.captureLoop() }
            thread.name = "LoopCtrl screen capture \(activeWorkers)"
            thread.qualityOfService = .userInteractive
            thread.start()
        }
    }

    private func captureLoop() {
        var misses = 0
        while true {
            var stop = false
            var fps = 30.0
            var jpegQuality = 0.5
            var paused = false
            var slot: CFTimeInterval = 0
            var seq: UInt64 = 0
            queue.sync {
                // No screenshot work left: every lane is fed by the device's
                // own stream (or nobody is watching).
                if viewers.isEmpty || lanes.allSatisfy(\.native)
                    || activeWorkers > workerCount || broadcast != nil {
                    activeWorkers -= 1
                    stop = true
                    if activeWorkers == 0, viewers.isEmpty { log("capture stopped") }
                    return
                }
                let shotLanes = lanes.filter { !$0.native }
                fps = shotLanes.map(\.quality.fps).max() ?? 30
                jpegQuality = shotLanes.map(\.quality.jpegQuality).max() ?? 0.5
                // A viewer waiting for a keyframe (it missed frames, or its
                // decoder did) gets one even if the screen is still, at most
                // once a second, until it has one. Otherwise a still screen
                // leaves it showing an old picture for good.
                let now = CACurrentMediaTime()
                for lane in shotLanes where !lane.forceKeyframe && now - lane.lastForcedAt > 1
                    && lane.viewers.contains(where: \.waitingForKeyframe) {
                    lane.forceKeyframe = true
                    lane.lastForcedAt = now
                }
                // A frame now would only queue behind the ones in flight to
                // every viewer, or the owner has paused remote viewing.
                paused = RemoteSession.shared.paused || shotLanes.allSatisfy(\.behind)
                if !paused {
                    slot = max(now, nextSlot)
                    let idle = now - changedAt > Self.idleAfter && !shotLanes.contains(where: \.forceKeyframe)
                    nextSlot = slot + 1 / (idle ? min(fps, Self.idleFPS) : fps)
                    captureSeq += 1
                    seq = captureSeq
                }
            }
            if stop { break }
            if paused {
                let pauseStart = CACurrentMediaTime()
                _ = wake.wait(timeout: .now() + 0.02)
                queue.sync { pausedTime += CACurrentMediaTime() - pauseStart }
                continue
            }
            let wait = slot - CACurrentMediaTime()
            // A nudge (an action just changed the screen) captures at once.
            if wait > 0 { _ = wake.wait(timeout: .now() + wait) }
            let started = CACurrentMediaTime()
            guard let grabber = grab, let shot = autoreleasepool(invoking: { grabber(jpegQuality) }) else {
                misses += 1
                if misses == 3 {
                    // Captures that overlap may be what fails on this OS:
                    // back to one at a time.
                    queue.sync {
                        if workerCount > 1 {
                            workerCount = 1
                            log("captures failing with \(activeWorkers) workers: down to 1")
                        }
                    }
                }
                if misses % 100 == 0 { queue.sync { log("screen capture failing (\(misses) in a row)") } }
                continue
            }
            misses = 0
            let grabbed = CACurrentMediaTime() - started
            // Handed off, not waited for: the worker goes straight back to
            // capturing while the frame is converted and encoded.
            queue.async {
                self.captures += 1
                self.captureTime += grabbed
                // A later capture already went out: this one is stale.
                guard seq > self.encodedSeq else { return }
                self.encodedSeq = seq
                self.encode(shot.image, jpeg: shot.jpeg, scale: shot.scale)
            }
        }
    }

    // MARK: - Encoding (on `queue`)

    /// Hands the frame to every lane that wants it: one whose viewers aren't
    /// behind and that hasn't encoded this picture yet. Each size is drawn
    /// once, however many lanes take it.
    private func encode(_ cg: CGImage, jpeg: Data?, scale: Double) {
        let repeated = jpeg != nil && jpeg == lastSeenJPEG
        if !repeated { changedAt = CACurrentMediaTime() }
        lastSeenJPEG = jpeg
        // A still black screen is skipped by every lane below, so draw() sees
        // it once; the repeats of that same picture count toward the latch.
        if repeated, blackFrames > 0, blackFrames < Self.blackFramesToHide, broadcast == nil {
            blackFrames += 1
            if blackFrames >= Self.blackFramesToHide, !screenHidden {
                screenHidden = true
                log("screen hidden from capture (black frame): viewers show outlines")
                sendStateToViewers()
            }
        }
        // A capture that was under way when the broadcast took over.
        if RemoteSession.shared.paused || broadcast != nil { return }
        // Screenshots are in pixels; taps are in points.
        pointSize = (Double(cg.width) / max(scale, 1), Double(cg.height) / max(scale, 1))
        var drawn: [Size: CVPixelBuffer] = [:]
        for lane in lanes {
            if lane.native { continue }
            if lane.behind { continue }
            if !lane.forceKeyframe, let jpeg, jpeg == lane.lastJPEG { continue }
            let (width, height) = Self.fit(width: cg.width, height: cg.height, longSide: lane.quality.longSide)
            let size = Size(width: width, height: height)
            guard lane.prepare(size: size) else { continue }
            if drawn[size] == nil {
                let convertStart = CACurrentMediaTime()
                drawn[size] = draw(cg, size: size, trusted: jpeg != nil)
                convertTime += CACurrentMediaTime() - convertStart
            }
            guard let buffer = drawn[size] else { continue }
            lane.lastJPEG = jpeg
            lane.encode(buffer, micros: UInt64((CACurrentMediaTime() - started) * 1_000_000))
        }
        logStats()
    }

    /// `trusted`: the frame came from the fast JPEG capture. The bitmap
    /// fallbacks (jpeg nil) may be black because capture itself is failing,
    /// so they never latch "hidden"; they only clear it when they show picture.
    private func draw(_ cg: CGImage, size: Size, trusted: Bool) -> CVPixelBuffer? {
        if pools[size] == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: size.width,
                kCVPixelBufferHeightKey: size.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            pools[size] = pool
        }
        var pixelBuffer: CVPixelBuffer?
        guard let pool = pools[size],
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
              let buffer = pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        let ok: Bool = {
            guard let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: size.width, height: size.height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(cg, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
            return true
        }()
        let black = ok && Self.nearlyBlack(buffer)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard ok else { return nil }
        var hidden = screenHidden
        if !black {
            blackFrames = 0
            hidden = false
        } else if trusted {
            blackFrames += 1
            if blackFrames >= Self.blackFramesToHide { hidden = true }
        }
        if hidden != screenHidden {
            screenHidden = hidden
            log(hidden ? "screen hidden from capture (black frame): viewers show outlines" : "screen visible again")
            sendStateToViewers()
        }
        return buffer
    }

    /// Whether a 16×16 grid of samples is all but black (BGRA, locked).
    private static func nearlyBlack(_ buffer: CVPixelBuffer) -> Bool {
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return false }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        for gy in 0..<16 {
            for gx in 0..<16 {
                let x = (gx * 2 + 1) * width / 32, y = (gy * 2 + 1) * height / 32
                let p = base + y * row + x * 4
                if max(p[0], p[1], p[2]) > 24 { return false }
            }
        }
        return true
    }

    /// No HEVC encoder on this device at all: H.264 for everyone, for good.
    fileprivate func noHEVC() {
        guard !hevcUnavailable else { return }
        hevcUnavailable = true
        for lane in lanes where lane.codec == .hevc {
            // A native lane gets HEVC from the device, not from an encoder
            // this phone had to make; leave it alone.
            if lane.native { continue }
            lane.codec = .h264
            lane.restart(nil)
        }
        if !lanes.contains(where: \.native) { CoreDeviceInput.shared.stopDisplay() }
    }

    fileprivate var currentPointSize: (Double, Double) { pointSize }

    fileprivate func keyframeWanted() {
        wake.signal()
        // A native lane can't be told to make one by the encoder: ask the
        // device (RTCP PLI), at most once a second.
        guard lanes.contains(where: \.native) else { return }
        let now = CACurrentMediaTime()
        guard now - nativeKeyAt > 1 else { return }
        nativeKeyAt = now
        CoreDeviceInput.shared.requestKeyframe()
    }

    private func logStats() {
        let now = CACurrentMediaTime()
        guard now - statsSince >= 30 else { return }
        let span = now - statsSince
        let n = Double(max(captures, 1))
        let perLane = lanes.map { lane in
            String(format: "lane %d %@ %@ %.1f fps %d kbps", lane.id, lane.codec.rawValue, lane.quality.rawValue,
                   Double(lane.takeFrames()) / span, lane.bitrate / 1000)
        }.joined(separator: "; ")
        if broadcast != nil {
            log(String(format: "over the last %.0f s, from the system broadcast: %@", span, perLane))
        } else {
            log(String(format: "over the last %.0f s: capture %.0f ms, convert %.0f ms a frame, paused %.0f%%; %@",
                       span, captureTime / n * 1000, convertTime / n * 1000, pausedTime / span * 100, perLane))
        }
        captures = 0
        captureTime = 0
        convertTime = 0
        pausedTime = 0
        statsSince = now
    }

    /// The largest even size with this aspect whose longer side is at most
    /// `longSide`, never larger than the source.
    /// Multiples of 16, the codecs' block size, so no decoder has to crop a
    /// padded edge. 882 wide (an iPhone's 1206 at 1920 high) needed that, and
    /// Edge's H.265 decoder on Windows drew such a stream wrong (the top half
    /// of the screen stretched over all of it) — the likeliest reason.
    static func fit(width: Int, height: Int, longSide: Int) -> (Int, Int) {
        let scale = min(1, Double(longSide) / Double(max(width, height)))
        func block(_ v: Double) -> Int { max(16, Int(v) & ~15) }
        return (block(Double(width) * scale), block(Double(height) * scale))
    }
}

private struct Size: Hashable {
    let width: Int
    let height: Int
}

/// One encoder and the viewers it serves. Touched only on the stream's queue.
private final class Lane {
    let id: Int
    let quality: ScreenStreamRequest.Quality
    var codec: ScreenStreamRequest.Codec
    var viewers: [Viewer] = []
    /// What the encoder aims for: the quality's rate, lowered while viewers
    /// fall behind and raised again as they keep up.
    var bitrate: Int
    var forceKeyframe = true
    var lastForcedAt: CFTimeInterval = 0
    /// Fed by the device's own display stream instead of a screenshot
    /// encoder: no capture, no encode, frames arrive already compressed.
    var native = false
    /// The picture this lane last encoded (as JPEG bytes), so a still screen
    /// costs it nothing.
    var lastJPEG: Data?
    private(set) var config: [String: Any]?
    private unowned let stream: ScreenStream
    private var session: VTCompressionSession?
    private var size = Size(width: 0, height: 0)
    private var calmTicks = 0
    private var frames = 0
    /// Frames handed to the encoder and not out yet, and when it last made
    /// progress: one that takes frames and returns none has died.
    private var pending = 0
    private var waitingSince: CFTimeInterval?
    private var restarts: [CFTimeInterval] = []
    /// No new encoder before this, after one could not be made.
    private var retryAt: CFTimeInterval = 0

    init(id: Int, quality: ScreenStreamRequest.Quality, codec: ScreenStreamRequest.Codec, bitrate: Int,
         stream: ScreenStream) {
        self.id = id
        self.quality = quality
        self.codec = codec
        self.bitrate = bitrate
        self.stream = stream
    }

    /// Frames are queueing on the way to one of its viewers.
    var behind: Bool { viewers.contains { $0.behind() } }

    func takeFrames() -> Int {
        defer { frames = 0 }
        return frames
    }

    /// An encoder for this size, making one when there is none.
    func prepare(size: Size) -> Bool {
        if session != nil && self.size == size { return true }
        teardown()
        let now = CACurrentMediaTime()
        guard now >= retryAt else { return false }
        let wasHEVC = codec == .hevc
        // No HEVC encoder on this device (noHEVC switched the lane over):
        // H.264 at once. Any other failure is tried again shortly.
        if makeEncoder(size) || (wasHEVC && codec == .h264 && makeEncoder(size)) { return true }
        retryAt = now + 0.5
        return false
    }

    private func makeEncoder(_ size: Size) -> Bool {
        var made: VTCompressionSession?
        let hevc = codec == .hevc
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(size.width), height: Int32(size.height),
            codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let made else {
            stream.log("lane \(id): \(codec.rawValue) encoder could not start (\(status))")
            if hevc && status == kVTCouldNotFindVideoEncoderErr { stream.noHEVC() }
            return false
        }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: kCFBooleanTrue!,
            kVTCompressionPropertyKey_ProfileLevel: hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: kCFBooleanFalse!,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_ExpectedFrameRate: quality.fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int(quality.fps * 4),
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 4,
            // The H.264 transcode feeds the device's full-size frames to an
            // encoder built at this quality's size; VideoToolbox scales them
            // on the way in. Screenshot lanes already match, so this is 1:1.
            kVTCompressionPropertyKey_PixelTransferProperties: [
                kVTPixelTransferPropertyKey_ScalingMode: kVTScalingMode_Normal,
            ] as CFDictionary,
        ]
        for (key, value) in props {
            VTSessionSetProperty(made, key: key, value: value as CFTypeRef)
        }
        Self.limitBursts(made, bitrate: bitrate)
        VTCompressionSessionPrepareToEncodeFrames(made)
        session = made
        self.size = size
        config = nil
        forceKeyframe = true
        stream.log("lane \(id): \(codec.rawValue) encoder \(size.width)x\(size.height) \(quality.rawValue) \(bitrate / 1000) kbps")
        return true
    }

    func teardown() {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
        size = Size(width: 0, height: 0)
        config = nil
        pending = 0
        waitingSince = nil
    }

    /// A new encoder from the next frame on, which is a keyframe and goes out
    /// even if the screen hasn't changed. `reason` is logged when given.
    func restart(_ reason: String?) {
        if let reason {
            let now = CACurrentMediaTime()
            restarts = restarts.filter { now - $0 < 60 } + [now]
            // Say it, but not a hundred times a minute.
            if restarts.count <= 3 { stream.log("lane \(id): \(reason): starting a new encoder") }
        }
        teardown()
        forceKeyframe = true
        lastJPEG = nil
        stream.keyframeWanted()
    }

    /// Frames went in a second ago and nothing has come out since.
    func checkHealth() {
        if let since = waitingSince, pending > 0, CACurrentMediaTime() - since > 1 {
            restart("no output for \(pending) frame\(pending == 1 ? "" : "s")")
        }
    }

    func encode(_ buffer: CVPixelBuffer, micros: UInt64) {
        guard let session else { return }
        var options: CFDictionary?
        if forceKeyframe {
            options = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            forceKeyframe = false
        }
        let pts = CMTime(value: CMTimeValue(micros), timescale: 1_000_000)
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: pts,
                                                     duration: .invalid, frameProperties: options,
                                                     infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let lane = self else { return }
            lane.stream.queueAsync { [weak lane] in
                guard let lane, lane.session === session else { return }   // from an encoder since replaced
                lane.pending = max(0, lane.pending - 1)
                lane.waitingSince = lane.pending > 0 ? CACurrentMediaTime() : nil
                guard status == noErr else { return lane.restart("encoder error \(status)") }
                if let sample { lane.deliver(sample, micros: micros) }
            }
        }
        guard status == noErr else { return restart("encoder refused a frame (\(status))") }
        if pending == 0 { waitingSince = CACurrentMediaTime() }
        pending += 1
    }

    private func deliver(_ sample: CMSampleBuffer, micros: UInt64) {
        // Encoded before the owner paused: never sent.
        if RemoteSession.shared.paused { return }
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let keyframe = Self.isKeyframe(sample)
        if keyframe || config == nil, let fresh = makeConfig(format) {
            if config.map({ NSDictionary(dictionary: $0) != NSDictionary(dictionary: fresh) }) ?? true {
                config = fresh
                for viewer in viewers { viewer.sendConfig(fresh) }
            }
        }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
              let pointer else { return }
        fanOut(Data(bytes: pointer, count: length), keyframe: keyframe, micros: micros)
    }

    /// One encoded frame to every viewer of the lane.
    private func fanOut(_ unit: Data, keyframe: Bool, micros: UInt64) {
        var wantKey = false
        for viewer in viewers {
            if viewer.send(unit, keyframe: keyframe, micros: micros) { wantKey = true }
        }
        // Someone missed frames: give them a keyframe, at most once a second.
        if wantKey, CACurrentMediaTime() - lastForcedAt > 1 {
            lastForcedAt = CACurrentMediaTime()
            forceKeyframe = true
            stream.keyframeWanted()
        }
        frames += 1
    }

    // MARK: From the system broadcast

    /// What the extension should do for this lane; a keyframe asked for is
    /// handed over with it.
    func broadcastSpec() -> BroadcastWire.Lane {
        let spec = BroadcastWire.Lane(id: UInt32(id), longSide: quality.longSide, fps: quality.fps, codec: codec.rawValue,
                                      bitrate: bitrate, hold: RemoteSession.shared.paused || behind, key: forceKeyframe)
        forceKeyframe = false
        return spec
    }

    /// The extension's encoder (re)started.
    func broadcastConfig(_ c: BroadcastWire.Config) {
        let codecString = c.kind == "hvc" ? ScreenStreamSealer.codecString(hvcC: c.description)
            : ScreenStreamSealer.codecString(sps: c.sps ?? Data())
        let fresh: [String: Any] = [
            "codec": codecString, "width": c.width, "height": c.height,
            "point_width": c.pointWidth, "point_height": c.pointHeight,
            "description": c.description.base64EncodedString(),
        ]
        guard config.map({ NSDictionary(dictionary: $0) != NSDictionary(dictionary: fresh) }) ?? true else { return }
        config = fresh
        for viewer in viewers { viewer.sendConfig(fresh) }
    }

    /// The device's own stream (CoreDevice displayservice) is now feeding
    /// this lane: a configuration built from its VPS/SPS/PPS.
    func nativeConfig(_ fresh: [String: Any]) {
        guard config.map({ NSDictionary(dictionary: $0) != NSDictionary(dictionary: fresh) }) ?? true else { return }
        config = fresh
        for viewer in viewers { viewer.sendConfig(fresh) }
    }

    func broadcastFrame(_ unit: Data, keyframe: Bool, micros: UInt64) {
        if RemoteSession.shared.paused || config == nil { return }
        fanOut(unit, keyframe: keyframe, micros: micros)
    }

    /// The decoder configuration (avcC or hvcC) and its codec string.
    private func makeConfig(_ format: CMFormatDescription) -> [String: Any]? {
        guard let atoms = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        else { return nil }
        let codecString: String
        let description: Data
        if let hvcC = atoms["hvcC"] as? Data {
            codecString = ScreenStreamSealer.codecString(hvcC: hvcC)
            description = hvcC
        } else if let avcC = atoms["avcC"] as? Data {
            var sps: UnsafePointer<UInt8>?
            var spsLength = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: 0, parameterSetPointerOut: &sps, parameterSetSizeOut: &spsLength,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let sps else { return nil }
            codecString = ScreenStreamSealer.codecString(sps: Data(bytes: sps, count: spsLength))
            description = avcC
        } else {
            return nil
        }
        let dims = CMVideoFormatDescriptionGetDimensions(format)
        let points = stream.currentPointSize
        var out: [String: Any] = [
            "codec": codecString,
            "width": Int(dims.width), "height": Int(dims.height),
            "point_width": points.0, "point_height": points.1,
            "description": description.base64EncodedString(),
        ]
        // A transcoded H.264 lane carries the same padded device framebuffer
        // as the HEVC lanes. Reuse the device stream's point/crop space so
        // the page crops the padding and maps taps exactly as it does there.
        if native, let device = stream.nativeConfigCache {
            for key in ["point_width", "point_height"] {
                if let value = device[key] { out[key] = value }
            }
            // The encoder may have scaled the frame down to the quality's
            // long side, so the crop has to follow the same ratio.
            let deviceWidth = device["width"] as? Int ?? Int(dims.width)
            let deviceHeight = device["height"] as? Int ?? Int(dims.height)
            let scaleX = Double(dims.width) / Double(max(deviceWidth, 1))
            let scaleY = Double(dims.height) / Double(max(deviceHeight, 1))
            if let crop = device["crop_width"] as? Int {
                out["crop_width"] = max(1, min(Int(dims.width), Int((Double(crop) * scaleX).rounded())))
            }
            if let crop = device["crop_height"] as? Int {
                out["crop_height"] = max(1, min(Int(dims.height), Int((Double(crop) * scaleY).rounded())))
            }
        }
        return out
    }

    private static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[CFString: Any]], let first = attachments.first else { return true }
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }

    // MARK: Bitrate

    /// Once a second: down to what got through when a viewer fell behind,
    /// back up by a quarter each second once two have passed calmly.
    func adjustBitrate() {
        let reports = viewers.compactMap { $0.takeReport() }
        guard !reports.isEmpty else { return }
        let ceiling = quality.bitsPerSecond
        var target = bitrate
        let congested = reports.filter(\.fellBehind)
        if let slowest = congested.map(\.deliveredBitsPerSecond).min() {
            // What got through understates the link while frames were held
            // back, so never more than halve in one step.
            calmTicks = 0
            target = max(ScreenStream.minBitrate, bitrate / 2, min(bitrate, Int(Double(slowest) * 0.85)))
        } else {
            calmTicks += 1
            if calmTicks >= 2 { target = min(ceiling, Int(Double(bitrate) * 1.25)) }
        }
        guard target != bitrate else { return }
        let before = bitrate
        bitrate = target
        if let session {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFTypeRef)
            Self.limitBursts(session, bitrate: bitrate)
        }
        if abs(target - before) * 10 >= before { stream.log("lane \(id): bitrate \(before / 1000) → \(target / 1000) kbps") }
    }

    /// At most half again the bitrate over a second, and twice it over any
    /// 0.2 s. With only the one-second limit, fast motion (the app switcher
    /// opening) spent a second's bytes in a tenth of one: the queue that built
    /// paused capture for a second, and the viewer saw the animation stop and
    /// jump. Bounded over 0.2 s, such frames come out softer instead. Encoders
    /// that take one limit only get the one-second one.
    private static func limitBursts(_ session: VTCompressionSession, bitrate: Int) {
        let perSecond = bitrate / 8
        let both = [perSecond * 3 / 2, 1, perSecond * 2 / 5, 0.2] as [Any] as CFArray
        if VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: both) != noErr {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                                 value: [perSecond * 3 / 2, 1] as CFArray)
        }
    }
}

/// One viewer's connection. Touched only on the stream's queue.
private final class Viewer {
    let id: String
    let connection: NWConnection
    let sealer: ScreenStreamSealer
    let codec: ScreenStreamRequest.Codec
    let acks: Bool
    /// The paired client watching (token id), when known.
    var client: String?
    weak var lane: Lane?
    private var inFlightSince: CFTimeInterval?
    private var needsKeyframe = true
    private var closed = false
    private var onClose: (() -> Void)?
    /// A frame still being written after this long: the other end has gone
    /// without closing (a relay or Wi-Fi drop the phone never heard of).
    static let stuckAfter: CFTimeInterval = 15

    // Acknowledgement bookkeeping, for viewers that send them.
    private struct Sent {
        let micros: UInt64
        let bytes: Int
        let at: CFTimeInterval
    }
    private var sent: [Sent] = []
    /// The quickest a frame has come back lately: the path's own delay,
    /// without any queue. Sampled with its time, so it can rise again.
    private var baseDelays: [(at: CFTimeInterval, delay: CFTimeInterval)] = []
    /// The viewer's own reading of the queue: how much later than the
    /// quickest frame lately its newest frame arrived. One way, so the slow
    /// trip of the acknowledgement itself doesn't count. With when it came.
    private var reportedQueue: CFTimeInterval?
    private var reportedAt: CFTimeInterval = 0
    private var deliveredBytes = 0
    private var dropped = 0
    private var writtenBytes = 0
    private var lastWriteLog = 0
    private var wasBehind = false
    private var reportSince = CACurrentMediaTime()

    struct Report {
        let deliveredBitsPerSecond: Int
        let fellBehind: Bool
    }

    init(id: String, connection: NWConnection, sealer: ScreenStreamSealer,
         codec: ScreenStreamRequest.Codec, acks: Bool) {
        self.id = id
        self.connection = connection
        self.sealer = sealer
        self.codec = codec
        self.acks = acks
    }

    func start(onClose: @escaping () -> Void) {
        self.onClose = onClose
        // Readable from a page that came another way (the relay's page
        // reaching the phone directly on the LAN); the ticket is the lock.
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/vnd.loopctrl.stream\r\n"
            + "Cache-Control: no-store\r\n"
            + "Access-Control-Allow-Origin: *\r\n"
            + "X-Accel-Buffering: no\r\n"
            + "Connection: close\r\n\r\n"
        write(Data(head.utf8) + sealer.hello(viewer: id))
        watchForClose()
    }

    /// The peer sends nothing after its request; any read completing means
    /// it has gone.
    private func watchForClose() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, complete, error in
            guard let self else { return }
            if complete || error != nil { self.close() } else { self.watchForClose() }
        }
    }

    /// Shows nothing new until a keyframe reaches it.
    var waitingForKeyframe: Bool { !closed && needsKeyframe && !stuck }

    var stuck: Bool {
        guard !closed, let since = inFlightSince else { return false }
        return CACurrentMediaTime() - since > Self.stuckAfter
    }

    func wantKeyframe() { needsKeyframe = true }

    func sendState(_ state: [String: JSONValue]) {
        guard let message = sealer.state(state) else { return }
        write(message, counted: false)
    }

    func sendAction(_ fields: [String: JSONValue]) {
        guard let message = sealer.action(fields) else { return }
        write(message, counted: false)
    }

    func sendConfig(_ config: [String: Any]) {
        guard let message = sealer.config(config) else { return }
        // Configuration always goes out, behind whatever is in flight.
        write(message, counted: false)
        needsKeyframe = true
    }

    /// Queues one access unit. Returns true when this viewer is waiting for
    /// a keyframe, so the encoder can make one sooner.
    func send(_ unit: Data, keyframe: Bool, micros: UInt64) -> Bool {
        if closed { return false }
        if needsKeyframe && !keyframe { return true }
        if inFlightSince != nil {
            // Still writing the last frame: skip this one, and the deltas
            // that depend on it, until the next keyframe.
            needsKeyframe = true
            dropped += 1
            return true
        }
        guard let message = sealer.frame(keyframe: keyframe, timestampMicros: micros, accessUnit: unit) else { return false }
        needsKeyframe = false
        if acks { sent.append(Sent(micros: micros, bytes: message.count, at: CACurrentMediaTime())) }
        write(message)
        return false
    }

    func sendAudio(_ unit: Data, micros: UInt64) {
        guard !closed, let message = sealer.audio(timestampMicros: micros, accessUnit: unit) else { return }
        write(message, counted: false)
    }

    /// Whether frames are queueing on the way to this viewer. Always false
    /// for a viewer that doesn't acknowledge.
    func behind() -> Bool {
        guard acks, !closed else { return false }
        let now = CACurrentMediaTime()
        if let oldest = sent.first, now - oldest.at > 3 {
            // Acknowledgements stopped coming (or got lost): start afresh
            // rather than stall for good.
            sent.removeAll()
            reportedQueue = nil
            return false
        }
        let queued: Bool
        if let q = reportedQueue, now - reportedAt < 2 {
            // While nothing new joins it, the queue drains in real time.
            queued = q - (now - reportedAt) > 0.2
        } else if let oldest = sent.first {
            // A client that doesn't measure: only how long the oldest frame
            // has waited, generously, since that includes the
            // acknowledgement's own trip.
            let base = baseDelays.map(\.delay).min() ?? 0.15
            queued = now - oldest.at > max(1.0, base + 0.6)
        } else {
            queued = false
        }
        if queued { wasBehind = true }
        return queued
    }

    func ack(upTo micros: UInt64, queue: CFTimeInterval?) {
        let now = CACurrentMediaTime()
        if let queue {
            reportedQueue = max(0, queue)
            reportedAt = now
        }
        var newest: Sent?
        while let first = sent.first, first.micros <= micros {
            deliveredBytes += first.bytes
            newest = first
            sent.removeFirst()
        }
        guard let newest else { return }
        baseDelays.append((now, now - newest.at))
        baseDelays.removeAll { now - $0.at > 10 }
    }

    /// What got through since the last report, and whether frames had to be
    /// held back; nil for a viewer that doesn't acknowledge.
    func takeReport() -> Report? {
        guard acks else { return nil }
        let now = CACurrentMediaTime()
        let elapsed = max(now - reportSince, 0.001)
        let report = Report(deliveredBitsPerSecond: Int(Double(deliveredBytes * 8) / elapsed),
                            fellBehind: wasBehind || dropped > 0)
        deliveredBytes = 0
        dropped = 0
        wasBehind = false
        reportSince = now
        return report
    }

    private func write(_ data: Data, counted: Bool = true) {
        guard !closed else { return }
        if counted { inFlightSince = CACurrentMediaTime() }
        writtenBytes += data.count
        if writtenBytes / 500_000 > lastWriteLog {
            lastWriteLog = writtenBytes / 500_000
            ScreenStream.shared.log("viewer \(id): \(lastWriteLog)×500KB written")
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            ScreenStream.shared.queueAsync {
                if counted { self.inFlightSince = nil }
                if error != nil {
                    ScreenStream.shared.log("viewer \(self.id): send failed: \(error)")
                    self.close()
                }
            }
        })
    }

    func close() {
        ScreenStream.shared.queueAsync {
            guard !self.closed else { return }
            self.closed = true
            self.connection.cancel()
            self.onClose?()
            self.onClose = nil
        }
    }
}

/// The connection to the broadcast extension. On the stream's queue.
private final class BroadcastLink {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private unowned let stream: ScreenStream
    private var reader = BroadcastWire.Reader()
    private var started = false
    private var closed = false

    init(connection: NWConnection, queue: DispatchQueue, stream: ScreenStream) {
        self.connection = connection
        self.queue = queue
        self.stream = stream
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                for (kind, payload) in self.reader.feed(data) {
                    if kind == .hello {
                        if !self.started { self.started = true; self.stream.broadcastStarted(self) }
                    } else if self.started {
                        self.stream.broadcastMessage(kind, payload)
                    }
                }
            }
            if complete || error != nil { self.close() } else { self.receive() }
        }
    }

    /// The answer to the extension's hello: it counts as connected now.
    func welcome() {
        connection.send(content: BroadcastWire.message(.welcome), completion: .contentProcessed { _ in })
    }

    func send(lanes: [BroadcastWire.Lane]) {
        guard let message = BroadcastWire.message(.lanes, json: lanes) else { return }
        connection.send(content: message, completion: .contentProcessed { _ in })
    }

    /// The switch went off: the extension ends the broadcast.
    func stop() {
        connection.send(content: BroadcastWire.message(.stop), completion: .contentProcessed { [weak self] _ in
            self?.queue.asyncAfter(deadline: .now() + 1) { self?.close() }
        })
    }

    /// Drop this connection without telling the extension to end its
    /// broadcast: used when a newer connection replaces it.
    func cancel() { close() }

    private func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        if started { stream.broadcastEnded(self) } else { stream.broadcastLinkClosed(self) }
    }
}

extension ScreenStream {
    /// Viewer and encoder callbacks arrive on other queues; their state
    /// belongs to the stream's queue.
    fileprivate func queueAsync(_ work: @escaping () -> Void) {
        queue.async(execute: work)
    }
}
