import Foundation
import IDevice
import os

enum CoreDeviceRotationDirection: Int32 {
    case left = 0
    case right = 1
}

struct CoreDeviceOrientationState {
    let orientation: String
    let nonFlatOrientation: String
    let locked: Bool
}

/// Programmatic rotation through `com.apple.coredevice.devicecontrol`.
///
/// This is the same service Device Hub's rotate control uses. The orientation
/// request is separate from HID and does not need the display gate.
final class CoreDeviceOrientation {
    static let shared = CoreDeviceOrientation()

    private static let log = Logger(subsystem: "top.ebato.loopctrl", category: "coredevice-orientation")
    private let lock = NSLock()
    private var handle: OpaquePointer?

    /// The service has no query: the only way to learn the device orientation
    /// is the reply to a rotate step. What the last reply said is kept here
    /// (any thread may read it) and is `nil` until the first step of this
    /// session — a rotation by someone else (Device Hub, a hand) is not seen.
    private let stateLock = NSLock()
    private var knownOrientation: String?
    private var knownLandscape: String?
    private var knownLocked = false
    /// Called (on the rotating thread) when the known orientation changes.
    var onChange: (() -> Void)?

    private init() {}

    /// The device orientation the last reply gave (portrait, portraitUpsideDown,
    /// landscapeLeft, landscapeRight), or nil if nothing has been learned yet.
    var known: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return knownOrientation
    }

    /// The last landscape side the service reported: the side an app that
    /// stays landscape while the device passes through upside-down sits on.
    var lastLandscape: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return knownLandscape
    }

    private func learn(_ state: CoreDeviceOrientationState) {
        stateLock.lock()
        let changed = knownOrientation != state.orientation
        knownOrientation = state.orientation
        if state.orientation.hasPrefix("landscape") { knownLandscape = state.orientation }
        knownLocked = state.locked
        stateLock.unlock()
        if changed { onChange?() }
    }

    func rotate(_ direction: CoreDeviceRotationDirection) -> CoreDeviceOrientationState? {
        lock.lock()
        defer { lock.unlock() }
        let result: CoreDeviceOrientationState? = CoreDeviceInput.shared.withRSD { adapter, handshake in
            if self.handle == nil, !self.connect(adapter, handshake) { return nil }
            var state = OrientationStateC(
                orientation: nil,
                non_flat_orientation: nil,
                locked: 0
            )
            let error = orientation_rotate_rsd(self.handle, direction.rawValue, &state)
            if let error {
                Self.log.info("rotate failed: \(self.message(error), privacy: .public)")
                self.closeLocked()
                return nil
            }
            defer { orientation_free_state(&state) }
            let orientation = state.orientation.map { String(cString: $0) } ?? "unknown"
            let nonFlat = state.non_flat_orientation.map { String(cString: $0) } ?? orientation
            return CoreDeviceOrientationState(
                orientation: orientation,
                nonFlatOrientation: nonFlat,
                locked: state.locked != 0
            )
        } ?? nil
        if let result { learn(result) }
        return result
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
    }

    private func connect(_ adapter: OpaquePointer, _ handshake: OpaquePointer) -> Bool {
        var newHandle: OpaquePointer?
        if let error = orientation_connect_rsd(adapter, handshake, &newHandle) {
            Self.log.info("connect failed: \(self.message(error), privacy: .public)")
            return false
        }
        handle = newHandle
        return handle != nil
    }

    private func closeLocked() {
        if let handle { orientation_free(handle) }
        handle = nil
    }

    private func message(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let text = error.pointee.message.map { String(cString: $0) } ?? "code \(error.pointee.code)"
        idevice_error_free(error)
        return text
    }
}
