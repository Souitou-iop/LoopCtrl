import Foundation
import IDevice
import os

/// The device pasteboard through CoreDevice's `pasteboardservice`. Unlike
/// `UIPasteboard`, it works while LoopCtrl is in the background and does not
/// need the app in front.
final class CoreDevicePasteboard {
    static let shared = CoreDevicePasteboard()

    private static let log = Logger(subsystem: "top.ebato.loopctrl", category: "coredevice-pasteboard")
    private let lock = NSLock()
    private var handle: OpaquePointer?

    private init() {}

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        let result: String? = CoreDeviceInput.shared.withRSD { adapter, handshake in
            if self.handle == nil, !self.connect(adapter, handshake) { return nil }
            var text: UnsafeMutablePointer<CChar>?
            let error = pasteboard_get_text_rsd(self.handle, &text)
            if let error {
                Self.log.info("pasteboard get failed: \(self.message(error), privacy: .public)")
                self.closeLocked()
                return nil
            }
            guard let text else { return nil }
            defer { pasteboard_free_string(text) }
            return String(cString: text)
        } ?? nil
        return result
    }

    func set(_ text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return CoreDeviceInput.shared.withRSD { adapter, handshake in
            if self.handle == nil, !self.connect(adapter, handshake) { return false }
            let error = text.withCString { pasteboard_set_text_rsd(self.handle, $0) }
            if let error {
                Self.log.info("pasteboard set failed: \(self.message(error), privacy: .public)")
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
        if let error = pasteboard_connect_rsd(adapter, handshake, &newHandle) {
            Self.log.info("pasteboard connect failed: \(self.message(error), privacy: .public)")
            return false
        }
        handle = newHandle
        return handle != nil
    }

    private func closeLocked() {
        if let handle { pasteboard_free(handle) }
        handle = nil
    }

    private func message(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let text = error.pointee.message.map { String(cString: $0) } ?? "code \(error.pointee.code)"
        idevice_error_free(error)
        return text
    }
}
