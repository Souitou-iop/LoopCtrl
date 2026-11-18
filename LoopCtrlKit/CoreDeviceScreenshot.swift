import Foundation
import IDevice
import UIKit
import os

enum CoreDeviceImageFormat: Int32 {
    case png = 0
    case jpeg = 1
}

/// Screenshots through CoreDevice's `screencaptureservice`, without XCTest.
final class CoreDeviceScreenshot {
    static let shared = CoreDeviceScreenshot()

    private static let log = Logger(subsystem: "top.ebato.loopctrl", category: "coredevice-screenshot")
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var failure: String?

    var lastFailure: String? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    private init() {}

    func take(_ format: CoreDeviceImageFormat) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        // Only the connect needs the tunnel handles, and withRSD runs its body
        // on CoreDeviceInput's queue — the one every HID event serialises on.
        // The capture and the PNG→JPEG transcode take seconds on a busy
        // screen, so they run outside it (like the AX walk) instead of
        // holding up taps.
        // A handle that went stale (the socket dropped: NotConnected) fails
        // the capture once; reconnect and retry once before giving up.
        var data: UnsafeMutablePointer<UInt8>?
        var length: UInt = 0
        for attempt in 0..<2 {
            if handle == nil {
                let connected = CoreDeviceInput.shared.withRSD { adapter, handshake in
                    self.connect(adapter, handshake)
                } ?? false
                guard connected else { return nil }
            }
            data = nil
            length = 0
            // devicecontrol only accepts "png"; asking for "jpeg" makes the
            // whole capture fail with ScreenshotImageFormat invalid. Ask for
            // PNG and transcode here when the caller wants a smaller JPEG.
            guard let error = screencapture_take_rsd(handle, CoreDeviceImageFormat.png.rawValue, &data, &length) else { break }
            let reason = message(error)
            failure = reason
            Self.log.info("screenshot failed: \(reason, privacy: .public)")
            closeLocked()
            if attempt == 1 { return nil }
        }
        guard let data, length > 0 else {
            failure = "empty image"
            return nil
        }
        defer { screencapture_free_bytes(data, length) }
        let png = Data(bytes: data, count: Int(length))
        guard format == .jpeg else {
            failure = nil
            return png
        }
        guard let jpeg = UIImage(data: png)?.jpegData(compressionQuality: 0.85) else {
            failure = "could not encode the captured PNG as JPEG"
            return nil
        }
        failure = nil
        return jpeg
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
    }

    private func connect(_ adapter: OpaquePointer, _ handshake: OpaquePointer) -> Bool {
        var newHandle: OpaquePointer?
        if let error = screencapture_connect_rsd(adapter, handshake, &newHandle) {
            let reason = self.message(error)
            failure = reason
            Self.log.info("screenshot connect failed: \(reason, privacy: .public)")
            return false
        }
        handle = newHandle
        if newHandle != nil { failure = nil }
        return handle != nil
    }

    private func closeLocked() {
        if let handle { screencapture_free(handle) }
        handle = nil
    }

    private func message(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let text = error.pointee.message.map { String(cString: $0) } ?? "code \(error.pointee.code)"
        idevice_error_free(error)
        return text
    }
}
