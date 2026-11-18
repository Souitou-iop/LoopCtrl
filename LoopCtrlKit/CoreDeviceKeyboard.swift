import Foundation
import IDevice
import os

#if targetEnvironment(simulator)

final class CoreDeviceKeyboard {
    static let shared = CoreDeviceKeyboard()
    private init() {}
    func sendChord(_ usages: [UInt64], holdMs: Int = 60) -> Bool { false }
    func close() {}
}

#else

/// Universal HID keyboard chords. Unlike Indigo's single-key events, one
/// Universal HID report carries the complete pressed set, so Command-A and
/// Command-V reach the text field as real shortcuts.
final class CoreDeviceKeyboard {
    static let shared = CoreDeviceKeyboard()

    private static let log = Logger(subsystem: "top.ebato.loopctrl", category: "coredevice-keyboard")
    private let lock = NSLock()
    private var handle: OpaquePointer?

    private init() {}

    func sendChord(_ usages: [UInt64], holdMs: Int = 60) -> Bool {
        guard !usages.isEmpty, usages.count <= 8 else { return false }
        // Universal HID reports are gated by the displayservice media stream,
        // just like Indigo events. Keep the gate open for the chord.
        guard CoreDeviceInput.shared.startDisplay() else { return false }
        defer { CoreDeviceInput.shared.stopDisplay() }
        lock.lock()
        defer { lock.unlock() }
        return CoreDeviceInput.shared.withRSD { adapter, handshake in
            if self.handle == nil, !self.connect(adapter, handshake) { return false }
            var error: UnsafeMutablePointer<IdeviceFfiError>?
            usages.withUnsafeBufferPointer { buffer in
                error = hid_universal_send_chord(self.handle, buffer.baseAddress,
                                                 UInt(usages.count), UInt64(holdMs))
            }
            if let error {
                Self.log.info("universal chord failed: \(self.message(error), privacy: .public)")
                self.closeLocked()
                return false
            }
            return true
        } ?? false
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
    }

    private func connect(_ adapter: OpaquePointer, _ handshake: OpaquePointer) -> Bool {
        var newHandle: OpaquePointer?
        if let error = hid_universal_connect_rsd(adapter, handshake, &newHandle) {
            Self.log.info("universal HID connect failed: \(self.message(error), privacy: .public)")
            return false
        }
        handle = newHandle
        return handle != nil
    }

    private func closeLocked() {
        if let handle { hid_universal_free(handle) }
        handle = nil
    }

    private func message(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let text = error.pointee.message.map { String(cString: $0) } ?? "code \(error.pointee.code)"
        idevice_error_free(error)
        return text
    }
}

#endif
