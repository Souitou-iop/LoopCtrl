import Foundation
import Network
import os
import QuartzCore
#if canImport(MediaPlayer)
import MediaPlayer
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif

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

    /// How long the media-stream gate stays open after the last event. Reopening
    /// costs ~170 ms on the next input; staying open keeps the phone's encoder
    /// running, so this is a battery trade. A watching page holds it open anyway.
    private static let gateIdle: TimeInterval = 120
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
    /// The last tunnel probe failed with the cellular signature.
    private var cellularBlocked = false
    /// When a session last came up or a live one tore down: gates the
    /// path-change auto-dial to paths actually in use.
    private var lastSessionActivity = Date.distantPast
    /// Somebody is watching: keep the gate open past the idle timer.
    private var displayWanted = false
    private var videoWanted = false
    /// Number of /stream subscribers receiving CoreDeviceSystemAudio. An
    /// audio listener keeps the same display gate alive as a video viewer.
    private var audioListeners = 0
    private var displayYielded = false
    /// iOS refused the display gate because a camera or microphone is in use
    /// (CoreDevice error 9022, or the display service's audio capture failing,
    /// GKVoiceChatServiceErrorDomain 32005). Input cannot work meanwhile; the
    /// tunnel and HID client stay up, and a cheap retry notices when it clears.
    private var blockedSince: Date?
    private var blockPoll: DispatchWorkItem?
    private static let blockPollInterval: TimeInterval = 2.5
    private var readerThread: Thread?
    private var readerDone: DispatchSemaphore?
    private var audioReaderThread: Thread?
    private var audioReaderDone: DispatchSemaphore?
    private let readerLock = NSLock()
    private var readerStop = false
    private var readerAlive = false
    private var readerKeyWanted = true
    private var sentConfig = false
    /// Buttons held by `buttonDown`, by page << 32 | usage, with when.
    private var heldButtons: [UInt64: Date] = [:]
    private var holdWatchdog: DispatchWorkItem?
    /// The runner's service is stopped (`stopService`): nothing may dial a
    /// tunnel or hand out the RSD handles until `resumeService`. Without
    /// this, a stream lane's recovery timer, an in-flight RPC or a path
    /// change re-opened the session right after Stop released it.
    private var serviceStopped = false
    private var savedMediaVolume: Float?
    private var phoneMuted = false

    private init() {
        // Interface changes clear a failure cooldown: the LocalDevVPN loopback
        // only becomes dialable while the user walks through a "turn cellular
        // data off, wait for the pairing, turn it back on" dance (WrapPin's
        // documented cellular sequence), and every step fires a path change.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.epochLock.lock()
            self.epoch += 1
            self.epochLock.unlock()
            self.queue.async {
                self.lastPath = path
                guard self.hid == nil, !self.serviceStopped else { return }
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

    /// Counts path changes, so a failure can be tied to the network it
    /// happened on (the AX client's fail-fast on cellular). Its own lock: it is
    /// read from inside `withRSD`, which already holds `queue`.
    private let epochLock = NSLock()
    private var epoch = 0
    var networkEpoch: Int {
        epochLock.lock()
        defer { epochLock.unlock() }
        return epoch
    }

    // MARK: - Entry points (called from the runner's dispatch thread)

    /// A single tap, at point coordinates on a `width` × `height` screen.
    ///
    /// A finger never lands perfectly still, and a down/up pair at the same
    /// normalized point is dropped by some SwiftUI controls — so carry one
    /// sample a point toward the screen centre between down and up. That's far
    /// inside the ~10 pt touch slop, so it still reads as a tap.
    func tap(x: Double, y: Double, width: Double, height: Double) -> Bool {
        guard width > 0, height > 0 else { return false }
        let (jx, jy) = Self.tapNudge(x: x, y: y, width: width, height: height)
        guard sendDigitizer(x: x, y: y, width: width, height: height, event: .start) else {
            return false
        }
        guard sendDigitizer(x: jx, y: jy, width: width, height: height,
                            event: .position, delay: Self.tapNudgeDelay) else { return false }
        return sendDigitizer(x: jx, y: jy, width: width, height: height, event: .end)
    }

    /// The one-point displacement a tap carries between down and up, shared by
    /// `tap` and a live touch that ends without having moved.
    private static let tapNudgeDelay = 0.012
    private static func tapNudge(x: Double, y: Double, width: Double, height: Double) -> (Double, Double) {
        (x + (x < width / 2 ? 1 : -1), y + (y < height / 2 ? 1 : -1))
    }

    // MARK: Live touch

    /// One finger the page is holding down right now, driven event by event
    /// (begin / move / end) instead of replayed from a recorded path.
    private struct LiveTouch {
        var x: Double, y: Double, width: Double, height: Double
        /// A position sample went out since the down: if not, ending it needs
        /// the tap nudge so the down/up pair is not dropped.
        var moved = false
        var lastEvent = Date()
    }
    private var liveTouch: LiveTouch?
    private var touchWatchdog: DispatchWorkItem?
    /// A touch with no event for this long is lifted. The page re-sends a
    /// position every second while a pointer rests, so a deliberate long
    /// press (any length) never trips it; a page that closed mid-drag does.
    private static let touchIdleLimit: TimeInterval = 3

    enum TouchResult { case sent, noTouch, unavailable }

    /// Put a finger down. A touch still down is ended first.
    func touchBegin(x: Double, y: Double, width: Double, height: Double) -> TouchResult {
        guard width > 0, height > 0 else { return .unavailable }
        return queue.sync {
            if liveTouch != nil { _ = finishTouch(nudge: false) }
            guard ensureSession(), ensureGate(),
                  digitizerLocked(x: x, y: y, width: width, height: height, event: .start) else {
                return .unavailable
            }
            liveTouch = LiveTouch(x: x, y: y, width: width, height: height)
            armTouchWatchdog()
            return .sent
        }
    }

    func touchMove(x: Double, y: Double) -> TouchResult {
        queue.sync {
            guard var touch = liveTouch else { return .noTouch }
            guard digitizerLocked(x: x, y: y, width: touch.width, height: touch.height, event: .position) else {
                return .unavailable
            }
            touch.x = x; touch.y = y; touch.moved = true; touch.lastEvent = Date()
            liveTouch = touch
            armTouchWatchdog()
            return .sent
        }
    }

    /// Lift the finger. `nudge` false (a cancel) ends it exactly where it is.
    func touchEnd(x: Double?, y: Double?, nudge: Bool) -> TouchResult {
        queue.sync {
            guard var touch = liveTouch else { return .noTouch }
            if let x, let y { touch.x = x; touch.y = y }
            liveTouch = touch
            return finishTouch(nudge: nudge) ? .sent : .unavailable
        }
    }

    /// Must run on `queue`. Ends `liveTouch` at its last point; a touch that
    /// never moved gets a tap's displacement sample first (see `tap`).
    private func finishTouch(nudge: Bool) -> Bool {
        guard var touch = liveTouch else { return true }
        liveTouch = nil
        touchWatchdog?.cancel()
        touchWatchdog = nil
        if nudge, !touch.moved {
            let (jx, jy) = Self.tapNudge(x: touch.x, y: touch.y, width: touch.width, height: touch.height)
            touch.x = jx; touch.y = jy
            guard digitizerLocked(x: jx, y: jy, width: touch.width, height: touch.height, event: .position) else {
                return false
            }
            usleep(useconds_t(Self.tapNudgeDelay * 1_000_000))
        }
        return digitizerLocked(x: touch.x, y: touch.y, width: touch.width, height: touch.height, event: .end)
    }

    private func armTouchWatchdog() {
        touchWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, let touch = self.liveTouch else { return }
            guard Date().timeIntervalSince(touch.lastEvent) >= Self.touchIdleLimit - 0.01 else {
                self.armTouchWatchdog()
                return
            }
            Self.onDebug?("touch down for \(Self.touchIdleLimit)s with no event — lifted")
            _ = self.finishTouch(nudge: false)
        }
        touchWatchdog = item
        queue.asyncAfter(deadline: .now() + Self.touchIdleLimit, execute: item)
    }

    /// `sendDigitizer` for callers already on `queue` (it would deadlock on
    /// its own `queue.sync`).
    private func digitizerLocked(x: Double, y: Double, width: Double, height: Double,
                                 event: DigitizerEvent) -> Bool {
        let nx = min(max(x / width, 0.0), 1.0)
        let ny = min(max(y / height, 0.0), 1.0)
        return runCall { hid in
            hid_indigo_send_digitizer(hid, nx, ny, 0, 0, 0, event.raw, 0, 0)
        }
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

    struct TouchSample {
        let x: Double
        let y: Double
        let t: Double
    }

    /// Replay a one-finger path with its recorded timestamps. Used by the
    /// `gesture` RPC, which is what the live control page sends for drags.
    func gesturePath(_ samples: [TouchSample], width: Double, height: Double) -> Bool {
        guard let first = samples.first, width > 0, height > 0 else { return false }
        guard sendDigitizer(x: first.x, y: first.y, width: width, height: height, event: .start) else {
            return false
        }
        var previous = first
        for sample in samples.dropFirst() {
            let dt = max(0, sample.t - previous.t)
            let steps = max(1, min(60, Int(dt / 0.016) + 1))
            for i in 1...steps {
                let f = Double(i) / Double(steps)
                usleepUsecs(UInt64(dt / Double(steps) * 1_000_000))
                guard sendDigitizer(x: previous.x + (sample.x - previous.x) * f,
                                    y: previous.y + (sample.y - previous.y) * f,
                                    width: width, height: height,
                                    event: .position) else { return false }
            }
            previous = sample
        }
        return sendDigitizer(x: previous.x, y: previous.y, width: width, height: height, event: .end)
    }

    /// Replay two fingers together. The Indigo surface carries two contacts;
    /// paths are resampled on the union of their timestamps.
    func gesturePath2(_ a: [TouchSample], _ b: [TouchSample],
                      width: Double, height: Double) -> Bool {
        guard let firstA = a.first, let firstB = b.first, width > 0, height > 0 else { return false }
        guard sendDigitizerPair(x1: firstA.x, y1: firstA.y, x2: firstB.x, y2: firstB.y,
                                width: width, height: height, event: .start,
                                hasSecond: true) else { return false }
        let end = max(a.map(\.t).max() ?? 0, b.map(\.t).max() ?? 0)
        let steps = max(1, min(60, Int(end / 0.016) + 1))
        for i in 1...steps {
            let t = end * Double(i) / Double(steps)
            let pa = Self.interpolate(a, at: t)
            let pb = Self.interpolate(b, at: t)
            usleepUsecs(UInt64(end / Double(steps) * 1_000_000))
            guard sendDigitizerPair(x1: pa.x, y1: pa.y, x2: pb.x, y2: pb.y,
                                    width: width, height: height, event: .position,
                                    hasSecond: true) else { return false }
        }
        let pa = Self.interpolate(a, at: end)
        let pb = Self.interpolate(b, at: end)
        return sendDigitizerPair(x1: pa.x, y1: pa.y, x2: pb.x, y2: pb.y,
                                 width: width, height: height, event: .end,
                                 hasSecond: true)
    }

    private static func interpolate(_ samples: [TouchSample], at t: Double) -> TouchSample {
        guard let first = samples.first else { return TouchSample(x: 0, y: 0, t: t) }
        if t <= first.t { return first }
        for i in 1..<samples.count {
            let next = samples[i]
            guard t <= next.t else { continue }
            let previous = samples[i - 1]
            let span = next.t - previous.t
            let f = span > 0 ? (t - previous.t) / span : 0
            return TouchSample(x: previous.x + (next.x - previous.x) * f,
                               y: previous.y + (next.y - previous.y) * f,
                               t: t)
        }
        return samples.last ?? first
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

    /// Press several consumer buttons as one chord (Power + Volume Up is the
    /// system screenshot gesture). The HID surface sends one usage per report,
    /// so the downs go out back-to-back and the ups in reverse order; the
    /// device sees them as one short simultaneous press.
    func buttonChord(_ buttons: [(usagePage: UInt64, usage: UInt64)], holdMs: Int) -> Bool {
        guard !buttons.isEmpty else { return false }
        return queue.sync {
            guard ensureSession(), ensureGate() else { return false }
            for button in buttons {
                guard runCall({ hid in
                    hid_indigo_send_button(hid, button.usagePage, button.usage, 1)
                }) else { return false }
            }
            guard usleepUsecs(UInt64(max(0, holdMs)) * 1000) else { return false }
            for button in buttons.reversed() {
                guard runCall({ hid in
                    hid_indigo_send_button(hid, button.usagePage, button.usage, 2)
                }) else { return false }
            }
            return true
        }
    }

    // MARK: Held buttons

    /// How long one button may stay down without its release arriving: a
    /// page that closed mid-press, a lost reply. Long enough for Siri.
    private static let maxHold: TimeInterval = 6
    /// Side + a volume button held together brings up the power-off slider
    /// after about a second, and the Emergency SOS countdown a few seconds
    /// after that. A remote hand gets the slider and no further.
    private static let maxChordHold: TimeInterval = 2.5

    private static func buttonKey(_ usagePage: UInt64, _ usage: UInt64) -> UInt64 {
        usagePage << 32 | usage
    }

    /// Put a hardware button down and leave it there: the page's shell
    /// buttons follow the pointer, so the phone sees the hold as it happens
    /// (volume repeat, Siri, the power-off slider) instead of a duration
    /// decided afterwards. `buttonUp` releases it; so does the watchdog.
    func buttonDown(usagePage: UInt64, usage: UInt64) -> Bool {
        queue.sync {
            let key = Self.buttonKey(usagePage, usage)
            // A second down for a held button only renews nothing: the first
            // press's deadline stands, so repeats cannot hold it forever.
            if heldButtons[key] != nil { return true }
            guard ensureSession(), ensureGate(), runCall({ hid in
                hid_indigo_send_button(hid, usagePage, usage, 1)
            }) else { return false }
            heldButtons[key] = Date()
            armHoldWatchdog()
            return true
        }
    }

    /// Release a button `buttonDown` put down. False when it was not held
    /// (the watchdog already let go) or the release could not be sent.
    func buttonUp(usagePage: UInt64, usage: UInt64) -> Bool {
        queue.sync { releaseButton(Self.buttonKey(usagePage, usage)) }
    }

    /// One HID button event (down or up) that is NOT registered as held, so the
    /// watchdog never releases it: for a latching control such as the
    /// Ring/Silent switch, which stays where it was put.
    func buttonEvent(usagePage: UInt64, usage: UInt64, down: Bool) -> Bool {
        queueSend { hid in
            hid_indigo_send_button(hid, usagePage, usage, down ? 1 : 2)
        }
    }

    private func releaseButton(_ key: UInt64) -> Bool {
        guard heldButtons.removeValue(forKey: key) != nil else { return false }
        let ok = runCall { hid in
            hid_indigo_send_button(hid, key >> 32, key & 0xffff_ffff, 2)
        }
        armHoldWatchdog()
        return ok
    }

    /// One timer for whatever is held: fires at the earliest deadline, lets
    /// go of everything past it, and re-arms for the rest.
    private func armHoldWatchdog() {
        holdWatchdog?.cancel()
        holdWatchdog = nil
        guard let deadline = nextHoldDeadline() else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let now = Date()
            let limit = self.holdLimit()
            for (key, since) in self.heldButtons where now.timeIntervalSince(since) >= limit - 0.01 {
                Self.onDebug?("button \(String(key, radix: 16)) held past \(limit)s — released")
                _ = self.releaseButton(key)
            }
            self.armHoldWatchdog()
        }
        holdWatchdog = item
        queue.asyncAfter(deadline: .now() + max(0.01, deadline.timeIntervalSinceNow), execute: item)
    }

    private func holdLimit() -> TimeInterval {
        let power = Self.buttonKey(0x0C, 0x30)
        let volumes = [Self.buttonKey(0x0C, 0xE9), Self.buttonKey(0x0C, 0xEA)]
        let chord = heldButtons[power] != nil && volumes.contains { heldButtons[$0] != nil }
        return chord ? Self.maxChordHold : Self.maxHold
    }

    private func nextHoldDeadline() -> Date? {
        let limit = holdLimit()
        return heldButtons.values.map { $0.addingTimeInterval(limit) }.min()
    }

    /// A keyboard key press: HID keyboard usage (page 0x07 implicit).
    func key(usage: UInt64) -> Bool {
        keyDown(usage: usage) && keyUp(usage: usage)
    }

    func keyDown(usage: UInt64) -> Bool {
        queueSend { hid in hid_indigo_send_keyboard(hid, usage, 1) }
    }

    func keyUp(usage: UInt64) -> Bool {
        queueSend { hid in hid_indigo_send_keyboard(hid, usage, 2) }
    }

    /// Input is blocked by iOS because a camera or microphone is in use.
    var inputBlocked: Bool { queue.sync { blockedSince != nil } }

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
    /// Raw AAC-ELD access units from CoreDeviceSystemAudio at 48 kHz stereo.
    static var onAudioFrame: ((Data, UInt64) -> Void)?
    /// Input became blocked by a camera or microphone in use (true), or the
    /// block cleared (false).
    static var onInputBlocked: ((Bool) -> Void)?

    /// Whether screen-capture state can be accounted for by our own gate.
    var displayIsOpen: Bool { queue.sync { gate != nil } }
    var displayIsAlive: Bool {
        readerLock.lock()
        defer { readerLock.unlock() }
        return readerAlive
    }

    func setDisplayYielded(_ yielded: Bool) {
        queue.sync {
            displayYielded = yielded
            if yielded { scheduleGateIdle() }
        }
    }

    /// Keep the display stream open while somebody is watching. It shares the
    /// HID gate's media stream, so input events stay authenticated too.
    func startDisplay() -> Bool {
        queue.sync {
            videoWanted = true
            displayWanted = true
            // A close scheduled when the last viewer left must not take the
            // stream away from this one.
            gateWorkItem?.cancel()
            guard ensureSession(), ensureGate() else {
                videoWanted = false
                displayWanted = false
                return false
            }
            return true
        }
    }

    /// Register one audio subscriber. Audio and video share the CoreDevice
    /// display gate, so this also prevents the 120-second idle close.
    func startAudio() -> Bool {
        queue.sync {
            audioListeners += 1
            displayWanted = true
            gateWorkItem?.cancel()
            guard ensureSession(), ensureGate() else {
                audioListeners = max(0, audioListeners - 1)
                displayWanted = videoWanted || audioListeners > 0
                return false
            }
            return true
        }
    }

    /// Stop asking for the display stream; the gate closes after its idle.
    func stopDisplay() {
        queue.sync {
            videoWanted = false
            displayWanted = audioListeners > 0
            scheduleGateIdle()
        }
    }

    /// Remove one audio subscriber and let the shared gate idle when no
    /// display or audio listener remains.
    func stopAudio() {
        queue.sync {
            audioListeners = max(0, audioListeners - 1)
            displayWanted = videoWanted || audioListeners > 0
            scheduleGateIdle()
        }
    }

    /// Mute and restore the phone's media output without touching the Ring /
    /// Silent switch. MPVolumeView is the precise path on-device. The HID
    /// volume-down/up fallback is used only when the system slider is absent.
    func setPhoneMuted(_ muted: Bool) -> Bool {
        queue.sync {
            if muted == phoneMuted { return true }
            if muted {
                savedMediaVolume = Self.currentMediaVolume()
            }
            let target = muted ? Float(0) : (savedMediaVolume ?? Float(0))
            guard setMediaVolumeLocked(target) else {
                let usage: UInt64 = muted ? 0xEA : 0xE9
                let applied = (0..<16).allSatisfy { _ in
                    let down = runCall { hid in hid_indigo_send_button(hid, 0x0C, usage, 1) }
                    return down && runCall { hid in hid_indigo_send_button(hid, 0x0C, usage, 2) }
                }
                guard applied else { return false }
                phoneMuted = muted
                if !muted { savedMediaVolume = nil }
                return true
            }
            phoneMuted = muted
            if !muted { savedMediaVolume = nil }
            return true
        }
    }

    var isPhoneMuted: Bool { queue.sync { phoneMuted } }

    private static func currentMediaVolume() -> Float? {
        #if canImport(AVFoundation)
        return AVAudioSession.sharedInstance().outputVolume
        #else
        return nil
        #endif
    }

    private func setMediaVolumeLocked(_ value: Float) -> Bool {
        #if canImport(MediaPlayer)
        let apply = {
            let view = MPVolumeView(frame: .zero)
            guard let slider = view.subviews.compactMap({ $0 as? UISlider }).first else { return false }
            slider.value = min(max(value, 0), 1)
            slider.sendActions(for: .valueChanged)
            return true
        }
        return Thread.isMainThread ? apply() : DispatchQueue.main.sync(execute: apply)
        #else
        return false
        #endif
    }

    /// Stop now rather than after the idle delay. Camera-safe mode uses this:
    /// the display gate itself is what blackens a camera preview.
    func stopDisplayNow() {
        queue.sync {
            displayWanted = false
            videoWanted = false
            audioListeners = 0
            gateWorkItem?.cancel()
            closeGate()
        }
    }

    /// End the session for good: the display gate, the HID client, the RSD
    /// handshake and the tunnel adapter are all closed, with no cooldown and no
    /// automatic re-dial (the next real use dials again). iOS lists a live
    /// session in Settings as "viewing and controlling this iPhone" and holds
    /// the camera and microphone back while it exists, so a stopped service
    /// must not leave one behind. Callers close the other CoreDevice service
    /// clients first (`releaseAll`); they share this adapter.
    func shutdown() {
        queue.sync {
            displayWanted = false
            videoWanted = false
            audioListeners = 0
            gateWorkItem?.cancel()
            gateWorkItem = nil
            teardownAll(cooldown: false)
            lastSessionActivity = .distantPast
        }
    }

    /// Refuse (true) or allow (false) new sessions. See `serviceStopped`.
    func setServiceStopped(_ stopped: Bool) {
        queue.sync {
            serviceStopped = stopped
            if stopped { lastSessionActivity = .distantPast }
            else if lastFailure == "service stopped" { lastFailure = nil }
        }
    }

    /// What this process still holds of the CoreDevice session, e.g.
    /// "tunnel hid gate reader"; nil when nothing.
    func heldHandles() -> String? {
        let alive = displayIsAlive
        let held: [String] = queue.sync {
            var parts: [String] = []
            if adapter != nil { parts.append("tunnel") }
            if handshake != nil { parts.append("rsd") }
            if hid != nil { parts.append("hid") }
            if gate != nil { parts.append("gate") }
            if readerThread != nil { parts.append("reader") }
            return parts
        }
        let all = held + (alive ? ["stream"] : [])
        return all.isEmpty ? nil : all.joined(separator: " ")
    }

    /// Ask the device for an IDR (RTCP PLI), for a viewer that joined late or
    /// dropped a frame. A no-op until the stream's first RTP packet.
    func requestKeyframe() {
        readerLock.lock()
        readerKeyWanted = true
        readerLock.unlock()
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
        /// The last dial failed the way it does on cellular data without
        /// Wi-Fi: the loopback only answers while cellular data is off. A new
        /// session needs the off → connect → on sequence; one that is already
        /// up is not affected.
        var cellularBlocked = false
        /// Cellular data is the only network right now, so a session lost
        /// from here on cannot simply be dialled again.
        var cellularOnly = false
    }

    func status() -> Status {
        queue.sync { statusLocked() }
    }

    private func statusLocked() -> Status {
        let cellularOnly = lastPath.map {
            $0.usesInterfaceType(.cellular) && !$0.usesInterfaceType(.wifi)
                && !$0.usesInterfaceType(.wiredEthernet)
        } ?? false
        if blockedSince != nil {
            return Status(state: "blocked", input: "coredevice", reason: Self.blockedMessage,
                          cellularOnly: cellularOnly)
        }
        if hid != nil {
            return Status(state: "active", input: "coredevice", reason: nil, cellularOnly: cellularOnly)
        }
        if !FileManager.default.fileExists(atPath: Self.pairingPath()) {
            return Status(state: "unavailable", input: "xctest", reason: "no pairing record")
        }
        if Date() < cooldownUntil {
            return Status(state: "cooldown", input: "xctest",
                          reason: lastFailure ?? "recent failure",
                          cellularBlocked: cellularBlocked, cellularOnly: cellularOnly)
        }
        return Status(state: "idle", input: "coredevice", reason: nil,
                      cellularBlocked: cellularBlocked, cellularOnly: cellularOnly)
    }

    /// Dial a session now, whatever the cooldown says, and report what came
    /// of it. This is the "connect" step of the cellular sequence: the app's
    /// guide and its Shortcuts action call it in the window where cellular
    /// data is off, instead of waiting for the next tap to find the tunnel.
    func dial() -> Status {
        queue.sync {
            if hid == nil {
                cooldownUntil = .distantPast
                _ = ensureSession()
            }
            return statusLocked()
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
        sendDigitizerPair(x1: x, y1: y, x2: 0, y2: 0,
                          width: width, height: height, event: event, delay: delay)
    }

    private func sendDigitizerPair(x1: Double, y1: Double, x2: Double, y2: Double,
                                   width: Double, height: Double,
                                   event: DigitizerEvent, delay: Double = 0,
                                   hasSecond: Bool = false) -> Bool {
        guard width > 0, height > 0 else { return false }
        let nx1 = min(max(x1 / width, 0.0), 1.0)
        let ny1 = min(max(y1 / height, 0.0), 1.0)
        let nx2 = min(max(x2 / width, 0.0), 1.0)
        let ny2 = min(max(y2 / height, 0.0), 1.0)
        let ok = queueSend { hid in
            hid_indigo_send_digitizer(hid, nx1, ny1, nx2, ny2, hasSecond ? 1 : 0, event.raw, 0, 0)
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
            if Self.isCaptureBlock(message) {
                closeGate()
                lastFailure = "event: " + Self.blockedMessage
                setBlocked(true)
                return false
            }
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

    /// Establish tunnel + RSD, reusing what's alive. Anything that fails
    /// tears the session down and starts the cooldown.
    private func ensureTunnel() -> Bool {
        guard !serviceStopped else {
            lastFailure = "service stopped"
            return false
        }
        if adapter != nil, handshake != nil { return true }
        guard Date() >= cooldownUntil else { return false }

        // Mirrors PairingFileStore.storedURL (LoopCtrlApp): on-device pairing
        // writes the RP record to Application Support. The runner shares the
        // app's container and reads the same file.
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
            let hint = cellularLoopbackHint(probe.reason)
            cellularBlocked = hint != nil
            if let hint { Self.onDebug?(hint) }
            Self.onDebug?("tunnel probe failed on " + pathSummary())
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
        lastFailure = nil
        cellularBlocked = false
        lastSessionActivity = Date()
        Self.onDebug?("coredevice tunnel up via \(host) on " + pathSummary())
        return true
    }

    /// Run `body` with the live tunnel + RSD handshake, without requiring the
    /// HID client. Used by the AX tree path, which shares the same RSD session.
    func withRSD<T>(_ body: (OpaquePointer, OpaquePointer) -> T?) -> T? {
        queue.sync {
            guard ensureTunnel(), let adapter, let handshake else { return nil }
            return body(adapter, handshake)
        }
    }

    /// Whether the local CoreDevice tunnel answers right now. Used only when
    /// resolving `auto` before XCTest bootstraps; explicit engine choices do
    /// not pay this probe.
    ///
    /// Only the handshake check, no tunnel: the caller is the app's copy of
    /// this class (Kit sources are compiled into the app and the runner
    /// separately), and a tunnel opened there would be a second session
    /// nobody uses. The runner dials its own when it needs one.
    func probeTunnel() -> Bool {
        queue.sync {
            guard FileManager.default.fileExists(atPath: Self.pairingPath()) else { return false }
            return Self.tunnelProbe().host != nil
        }
    }

    /// Establish tunnel + RSD + HID client + media-stream gate, reusing what's
    /// alive. Anything that fails tears the session down and starts the cooldown.
    private func ensureSession() -> Bool {
        guard !serviceStopped else {
            lastFailure = "service stopped"
            return false
        }
        if hid != nil { return true }
        guard ensureTunnel() else { return false }

        var newHid: OpaquePointer?
        // An update or force-quit can leave this host's previous media stream
        // registered in iOS. Clear it before interpreting capture state.
        if let error = display_gate_clear_stale_rsd(adapter, handshake) {
            Self.onDebug?("stale display cleanup unavailable: \(errorMessage(error))")
        }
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
        Self.log.info("CoreDeviceInput: session up (tunnel → RSD → indigo)")
        Self.onSessionRecovered?()
        return true
    }

    static let blockedMessage = "camera or microphone in use — input blocked by iOS; press Home on the phone"

    /// A gate (or event) refusal that means a camera or microphone is in use.
    private static func isCaptureBlock(_ message: String) -> Bool {
        message.contains("9022") || message.contains("microphone or camera is currently in use")
            || message.contains("32005") || message.contains("system audio capture")
    }

    private func setBlocked(_ blocked: Bool) {
        guard blocked != (blockedSince != nil) else { return }
        blockedSince = blocked ? Date() : nil
        blockPoll?.cancel()
        blockPoll = nil
        Self.onDebug?(blocked ? "input blocked: a camera or microphone is in use" : "input unblocked")
        Self.onInputBlocked?(blocked)
        if blocked { scheduleBlockPoll() }
    }

    /// While blocked, look again every few seconds (one gate request, nothing
    /// else) so input comes back by itself once the camera or microphone is let go.
    private func scheduleBlockPoll() {
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.blockedSince != nil else { return }
            guard self.adapter != nil, self.hid != nil else { self.setBlocked(false); return }
            if self.ensureGate() {
                // The gate is back: let it idle out unless somebody watches.
                self.scheduleGateIdle()
                Self.onSessionRecovered?()
            } else if self.blockedSince != nil {
                self.scheduleBlockPoll()
            }
        }
        blockPoll = item
        queue.asyncAfter(deadline: .now() + Self.blockPollInterval, execute: item)
    }

    /// Open the displayservice media stream that authenticates HID events.
    private func ensureGate() -> Bool {
        if gate != nil { return true }
        guard let adapter, let handshake else { return false }
        var newGate: OpaquePointer?
        if let err = display_gate_start_rsd(adapter, handshake, 1, &newGate) {
            let message = errorMessage(err)
            Self.log.info("CoreDeviceInput: media gate failed: \(message)")
            if Self.isCaptureBlock(message) {
                // Not a broken session: keep the tunnel (and the accessibility
                // tree on it), no cooldown, retry cheaply.
                lastFailure = "gate: " + Self.blockedMessage
                setBlocked(true)
                return false
            }
            lastFailure = "gate: " + message
            teardownAll(cooldown: true)
            return false
        }
        gate = newGate
        if blockedSince != nil { setBlocked(false) }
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
            guard let self else { return }
            if self.liveTouch != nil || !self.heldButtons.isEmpty {
                self.scheduleGateIdle()
                return
            }
            self.closeGate()
        }
        gateWorkItem = item
        queue.asyncAfter(deadline: .now() + (displayYielded ? 0.5 : Self.gateIdle), execute: item)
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

    // MARK: - Display reader

    /// Read the gate's video socket on its own thread until stopped. The HID
    /// path never waits on it: reads time out after 200 ms.
    private func startReader(_ gate: OpaquePointer) {
        stopReader()
        sentConfig = false
        readerLock.lock()
        readerStop = false
        readerAlive = false
        readerKeyWanted = true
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
        let audioDone = DispatchSemaphore(value: 0)
        audioReaderDone = audioDone
        let audioThread = Thread { [weak self] in
            self?.audioReadLoop(gate)
            audioDone.signal()
        }
        audioThread.name = "loopctrl.coredevice-audio"
        audioThread.qualityOfService = .userInitiated
        audioReaderThread = audioThread
        audioThread.start()
    }

    private func stopReader() {
        readerLock.lock()
        readerStop = true
        readerLock.unlock()
        _ = readerDone?.wait(timeout: .now() + 1)
        _ = audioReaderDone?.wait(timeout: .now() + 1)
        readerThread = nil
        readerDone = nil
        audioReaderThread = nil
        audioReaderDone = nil
    }

    private func readerStopped() -> Bool {
        readerLock.lock()
        defer { readerLock.unlock() }
        return readerStop
    }

    private func readLoop(_ gate: OpaquePointer) {
        defer {
            readerLock.lock()
            readerAlive = false
            readerLock.unlock()
        }
        var frameBase: UInt64?
        while !readerStopped() {
            var data: UnsafeMutablePointer<UInt8>?
            var length: UInt = 0
            var timestamp: UInt64 = 0
            let error = display_gate_read_frame_rsd(gate, 200, &data, &length, &timestamp)
            readerLock.lock()
            readerAlive = display_gate_stream_alive_rsd(gate)
            let wantsKey = readerKeyWanted
            readerLock.unlock()
            if wantsKey {
                let port = display_gate_video_source_port_rsd(gate)
                if port > 0 {
                    readerLock.lock()
                    readerKeyWanted = false
                    readerLock.unlock()
                    if let error = display_gate_request_keyframe_rsd(gate, port) {
                        Self.onDebug?("keyframe request failed: \(errorMessage(error))")
                    }
                }
            }
            if let error {
                let message = errorMessage(error)
                Self.log.info("CoreDeviceInput: display read failed: \(message)")
                Self.onDebug?("display read failed: \(message)")
                Self.onDisplayStopped?()
                break
            }
            guard let data, length > 0 else { continue }
            let frame = Data(bytes: data, count: Int(length))
            idevice_bytes_free(data, length)
            if frameBase == nil { frameBase = UInt64(CACurrentMediaTime() * 1_000_000) }
            deliver(frame, gate: gate, micros: (frameBase ?? 0) + timestamp)
        }
    }

    /// Read raw AAC-ELD access units on a separate thread so video delivery
    /// and input never wait behind audio packet timing.
    private func audioReadLoop(_ gate: OpaquePointer) {
        while !readerStopped() {
            var data: UnsafeMutablePointer<UInt8>?
            var length: UInt = 0
            var timestamp: UInt64 = 0
            let error = display_gate_read_audio_rsd(gate, 200, &data, &length, &timestamp)
            if let error {
                let message = errorMessage(error)
                Self.onDebug?("audio read failed: \(message)")
                break
            }
            guard let data, length > 0 else { continue }
            let frame = Data(bytes: data, count: Int(length))
            idevice_bytes_free(data, length)
            Self.onAudioFrame?(frame, timestamp)
        }
    }

    /// Hand one access unit over as AVCC. The decoder configuration carries
    /// the parameter sets, so they and the AUD stay out of the sample.
    private func deliver(_ annexB: Data, gate: OpaquePointer, micros: UInt64) {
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
        Self.onDisplayFrame?(out, keyframe, micros)
    }

    private func teardownAll(cooldown: Bool) {
        if hid != nil { lastSessionActivity = Date() }
        // The HID connection is what held them; with it gone there is
        // nothing left to release.
        heldButtons.removeAll()
        holdWatchdog?.cancel()
        holdWatchdog = nil
        liveTouch = nil
        touchWatchdog?.cancel()
        touchWatchdog = nil
        closeGate()
        setBlocked(false)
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

    /// The interfaces the system would use right now and whether it counts
    /// the path as expensive, for the log line next to a probe: the record
    /// of which network situations the loopback answers in.
    private func pathSummary() -> String {
        guard let path = lastPath else { return "unknown path" }
        let interfaces = path.availableInterfaces.map { "\($0.name)/\(Self.typeName($0.type))" }
        return "[" + interfaces.joined(separator: " ") + "]"
            + (path.isExpensive ? " expensive" : "")
            + (path.isConstrained ? " constrained" : "")
    }

    private static func typeName(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .cellular: return "cellular"
        case .wiredEthernet: return "wired"
        case .loopback: return "loopback"
        default: return "other"
        }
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
        var cellularBlocked = false
        var cellularOnly = false
    }

    func dial() -> Status { status() }

    private static let log = Logger(subsystem: "top.ebato.loopctrl", category: "coredevice-input")
    static var onDisplayFrame: ((Data, Bool, UInt64) -> Void)?
    static var onDisplayConfig: ((Data) -> Void)?
    static var onAudioFrame: ((Data, UInt64) -> Void)?
    func probeTunnel() -> Bool { false }
    /// Diagnostics for the runner's log (the app's own os_log doesn't reach
    /// the RPC logs view).
    static var onDebug: ((String) -> Void)?
    /// The display stream stopped (gate closed, read error): viewers fed by
    /// it must fall back to screenshots instead of waiting for frames.
    static var onDisplayStopped: (() -> Void)?
    /// A session just came up after being down: lanes that fell back to
    /// screenshots can go native again.
    static var onSessionRecovered: (() -> Void)?

    var displayIsOpen: Bool { false }
    var displayIsAlive: Bool { false }
    func setDisplayYielded(_ yielded: Bool) {}
    func startDisplay() -> Bool { false }
    func startAudio() -> Bool { false }
    func stopDisplay() {}
    func stopAudio() {}
    func stopDisplayNow() {}
    func shutdown() {}
    func setServiceStopped(_ stopped: Bool) {}
    func heldHandles() -> String? { nil }
    static var onInputBlocked: ((Bool) -> Void)?
    var inputBlocked: Bool { false }
    func requestKeyframe() {}
    func tap(x: Double, y: Double, width: Double, height: Double) -> Bool { false }
    enum TouchResult { case sent, noTouch, unavailable }
    func touchBegin(x: Double, y: Double, width: Double, height: Double) -> TouchResult { .unavailable }
    func touchMove(x: Double, y: Double) -> TouchResult { .unavailable }
    func touchEnd(x: Double?, y: Double?, nudge: Bool) -> TouchResult { .unavailable }
    func drag(fromX: Double, fromY: Double, toX: Double, toY: Double,
              width: Double, height: Double, duration: Double) -> Bool { false }
    func hold(x: Double, y: Double, width: Double, height: Double, duration: Double) -> Bool { false }
    func button(usagePage: UInt64, usage: UInt64, holdMs: Int) -> Bool { false }
    func buttonEvent(usagePage: UInt64, usage: UInt64, down: Bool) -> Bool { false }
    func key(usage: UInt64) -> Bool { false }
    func setPhoneMuted(_ muted: Bool) -> Bool { false }
    var isPhoneMuted: Bool { false }
    var usable: Bool { false }
    func status() -> Status {
        Status(state: "unavailable", input: "xctest", reason: "not linked")
    }
}

#endif

extension CoreDeviceInput.Status {
    /// The shape `device_info.coredevice` and the `coredevice` RPC share.
    var json: [String: JSONValue] {
        var out: [String: JSONValue] = ["state": .string(state), "input": .string(input)]
        if let reason { out["reason"] = .string(reason) }
        if cellularBlocked { out["cellular_blocked"] = .bool(true) }
        if cellularOnly { out["cellular_only"] = .bool(true) }
        return out
    }
}

extension CoreDeviceInput {
    /// Close every CoreDevice handle this process holds (accessibility,
    /// orientation, screen capture, pasteboard, keyboard, then the input
    /// session and its tunnel). Idempotent; safe from any thread but main-thread
    /// callers should expect up to a second for the display reader to stop.
    static func releaseAll() {
        CoreDeviceAX.shared.close()
        CoreDeviceOrientation.shared.close()
        CoreDeviceScreenshot.shared.close()
        CoreDevicePasteboard.shared.close()
        CoreDeviceKeyboard.shared.close()
        CoreDeviceInput.shared.shutdown()
    }

    // MARK: - Service stop

    private static let stopLock = NSLock()
    private static var stopWatchdog: DispatchSourceTimer?
    private static let stopQueue = DispatchQueue(label: "loopctrl.coredevice-stop", qos: .userInitiated)
    /// How often a stopped service checks that nothing re-opened the session.
    private static let stopWatchdogInterval: TimeInterval = 5

    /// The service stopped, for whatever reason (Stop, a failed listener,
    /// the app leaving or ending): refuse new sessions, close every handle,
    /// and keep checking that none comes back while it stays stopped.
    /// Idempotent and safe from any thread; the teardown runs on its own
    /// queue so a main-thread caller does not wait on the display reader.
    static func stopService(_ reason: String) {
        shared.setServiceStopped(true)
        stopQueue.async {
            let before = shared.heldHandles()
            releaseAll()
            let after = shared.heldHandles()
            onDebug?("coredevice stop (\(reason)): held [\(before ?? "nothing")] → "
                     + (after.map { "⚠️ still held [\($0)]" } ?? "released"))
        }
        stopLock.lock()
        defer { stopLock.unlock() }
        guard stopWatchdog == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: stopQueue)
        timer.schedule(deadline: .now() + stopWatchdogInterval, repeating: stopWatchdogInterval)
        timer.setEventHandler {
            guard let held = shared.heldHandles() else { return }
            onDebug?("⚠️ coredevice leak: service stopped but [\(held)] still held — releasing")
            releaseAll()
            onDebug?("coredevice leak watchdog: " + (shared.heldHandles().map { "⚠️ still held [\($0)]" } ?? "released"))
        }
        timer.resume()
        stopWatchdog = timer
    }

    /// LoopCtrl left the foreground. A stopped service must not go into
    /// suspension holding a session (the watchdog cannot run there), so it
    /// is released now; a running one keeps it, and the log says what.
    static func enteredBackground() {
        stopLock.lock()
        let stopped = stopWatchdog != nil
        stopLock.unlock()
        stopQueue.async {
            let held = shared.heldHandles()
            guard stopped else {
                onDebug?("coredevice: background with the service running — holding [\(held ?? "nothing")]")
                return
            }
            guard let held else { return }
            onDebug?("⚠️ coredevice leak: background while stopped with [\(held)] — releasing")
            releaseAll()
        }
    }

    /// The service is serving again: sessions may be dialled.
    static func resumeService() {
        stopLock.lock()
        let wasStopped = stopWatchdog != nil
        stopWatchdog?.cancel()
        stopWatchdog = nil
        stopLock.unlock()
        shared.setServiceStopped(false)
        if wasStopped { onDebug?("coredevice: service running — sessions allowed again") }
    }
}
