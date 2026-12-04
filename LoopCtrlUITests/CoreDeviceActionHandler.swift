import Foundation
import UIKit
import ImageIO
import Vision

/// The no-overlay engine's RPC surface. It uses the same CoreDevice tunnel as
/// `CoreDeviceInput`, reads the tree through `remoteAXService`, and never calls
/// XCTest or testmanagerd.
///
/// The implemented slice is tree reads, element lookup, taps/swipes/home,
/// keyboard input, app launch/activation, screenshots, clipboard and URLs.
/// The remaining higher-level helpers report `not_implemented` rather than
/// silently falling back to XCTest (which would bring the overlay back).
final class CoreDeviceActionHandler: RPCActionHandler {
    /// Two spaces. The *display* is the panel and the HID digitizer: always the
    /// portrait framebuffer, whatever the phone is doing (1216x2656 stream,
    /// 402x874 points). The *interface* is what the app in front draws and what
    /// `screenshot` / `page_source` show: it turns only when the device turns
    /// and the app follows, so it is landscape or portrait (measured on
    /// iPhone 17: the Home Screen never turns). Agents work in interface
    /// space; every HID call is converted to display space at the last step
    /// (`InputFrame`). The interface shape is learned from screenshots (the
    /// only evidence) and the device orientation from the orientation
    /// service's replies, so the input lane reads both through locks.
    private let displaySize: CGSize = {
        let b = UIScreen.main.bounds
        return CGSize(width: min(b.width, b.height), height: max(b.width, b.height))
    }()
    private let touchFrameLock = NSLock()
    private var touchFrame: InputFrame?
    private let shapeLock = NSLock()
    private var shapeLandscape = false
    private var shapeAt: TimeInterval = 0
    private var storedScale = Double(UIScreen.main.scale)
    private var scale: Double {
        get { shapeLock.lock(); defer { shapeLock.unlock() }; return storedScale }
        set { shapeLock.lock(); storedScale = newValue; shapeLock.unlock() }
    }
    private var metricsLoaded = false

    /// A screenshot older than this no longer proves the interface shape.
    private static let shapeTTL: TimeInterval = 3

    /// Where taps, swipes and gestures land. `orientation` is the interface
    /// orientation the points are in; `display` is what HID normalises by.
    struct InputFrame {
        let orientation: String
        let interface: CGSize
        let display: CGSize

        func toDisplay(_ p: CGPoint) -> CGPoint {
            switch orientation {
            case "landscapeRight":
                return CGPoint(x: p.y / interface.height * display.width,
                               y: (1 - p.x / interface.width) * display.height)
            case "landscapeLeft":
                return CGPoint(x: (1 - p.y / interface.height) * display.width,
                               y: p.x / interface.width * display.height)
            default:
                return CGPoint(x: p.x / interface.width * display.width,
                               y: p.y / interface.height * display.height)
            }
        }
    }

    /// The interface as it is now: its orientation (portrait, landscapeLeft,
    /// landscapeRight) and size in points. The cached shape is refreshed from
    /// a screenshot when it is older than `shapeTTL` and `probe` is set.
    private func interfaceState(probe: Bool = false) -> (orientation: String, size: CGSize) {
        shapeLock.lock()
        var landscape = shapeLandscape
        let age = ProcessInfo.processInfo.systemUptime - shapeAt
        let never = shapeAt == 0
        shapeLock.unlock()
        if probe, never || age > Self.shapeTTL, let fresh = readDisplayLandscape() { landscape = fresh }
        let device = CoreDeviceOrientation.shared
        let orientation: String
        if !landscape {
            orientation = "portrait"
        } else if let known = device.known, known.hasPrefix("landscape") {
            orientation = known
        } else {
            // Landscape picture, device not (known to be) on a landscape side:
            // an app that stays landscape through upside-down, or a device
            // turned by someone else. The last landscape side is the best guess.
            orientation = device.lastLandscape ?? "landscapeRight"
        }
        let size = landscape ? CGSize(width: displaySize.height, height: displaySize.width) : displaySize
        return (orientation, size)
    }

    /// The interface size right now (points), as `screenshot` shows it.
    private var screen: CGSize { interfaceState().size }

    private func inputFrame(space: String?) -> InputFrame {
        if (space ?? "").lowercased() == "display" {
            return InputFrame(orientation: "portrait", interface: displaySize, display: displaySize)
        }
        // Input never waits for a screenshot: a shape older than `shapeTTL` is
        // used as it is and refreshed in the background (a screenshot is ~0.7 s,
        // and every 3 s that landed on whichever tap came next). Only a shape
        // never learned yet is read inline.
        shapeLock.lock()
        let never = shapeAt == 0
        let stale = ProcessInfo.processInfo.systemUptime - shapeAt > Self.shapeTTL
        shapeLock.unlock()
        if stale, !never { refreshShapeInBackground() }
        let state = interfaceState(probe: never)
        return InputFrame(orientation: state.orientation, interface: state.size, display: displaySize)
    }

    private let touchEndLock = NSLock()
    private var lastTouchEnd: TimeInterval = 0

    /// A finger just lifted: whatever it focused may not have focus yet.
    private func noteTouchEnd() {
        touchEndLock.lock()
        lastTouchEnd = ProcessInfo.processInfo.systemUptime
        touchEndLock.unlock()
    }

    private let shapeQueue = DispatchQueue(label: "loopctrl.coredevice.shape", qos: .utility)
    private var shapeRefreshing = false

    private func refreshShapeInBackground() {
        shapeLock.lock()
        let busy = shapeRefreshing
        shapeRefreshing = true
        shapeLock.unlock()
        guard !busy else { return }
        shapeQueue.async { [self] in
            _ = readDisplayLandscape()
            shapeLock.lock()
            shapeRefreshing = false
            shapeLock.unlock()
        }
    }

    private func noteShape(pixelWidth: Int, pixelHeight: Int) {
        guard pixelWidth > 0, pixelHeight > 0 else { return }
        shapeLock.lock()
        shapeLandscape = pixelWidth > pixelHeight
        shapeAt = ProcessInfo.processInfo.systemUptime
        shapeLock.unlock()
    }

    private let keepAwakeQueue = DispatchQueue(label: "loopctrl.coredevice.keepawake")
    private var keepAwakeTimer: DispatchSourceTimer?
    private var keepAwakeUntil: TimeInterval = 0
    private var keepAwakeBeats = 0
    private var keepAwakeSkippedLocked = 0

    private static let homeUsage: UInt64 = 0x40
    private static let powerUsage: UInt64 = 0x30
    private static let volumeUpUsage: UInt64 = 0xE9
    private static let volumeDownUsage: UInt64 = 0xEA
    private static let actionButtonPage: UInt64 = 0x0B
    private static let actionButtonUsage: UInt64 = 0x2D
    private static let consumerPage: UInt64 = 0x0C
    // Display Brightness Increment / Decrement: the keys an external keyboard sends.
    private static let brightnessUpUsage: UInt64 = 0x6F
    private static let brightnessDownUsage: UInt64 = 0x70
    // The Ring/Silent switch as Device Hub's chrome declares it (type switch).
    private static let ringSwitchUsage: UInt64 = 0x2E
    private static let visionLock = DispatchSemaphore(value: 1)

    private var screenRect: CGRect { CGRect(origin: .zero, size: screen) }

    func dispatch(method: String, params: [String: JSONValue]?) -> ([String: JSONValue]?, JSONRPCError?) {
        let cmd = ActionCommand(method: method, params: params)
        if ["home", "app_switcher", "launch_app", "activate_app", "terminate_app", "open_url", "open"].contains(method) {
            CoreDeviceAX.shared.noteForegroundChange()
        }
        if Self.inputMethods.contains(method) { redialIfCoolingDown() }
        switch method {
        case "device_info":
            return deviceInfo()
        case "audio_capabilities":
            let capabilities = CoreDeviceCapabilities.current()
            return ([
                "audioStream": .bool(capabilities.device["audioStream"]?.boolValue == true),
                "mode": .string("CoreDeviceSystemAudio"),
                "sample_rate": .int(48_000),
                "channels": .int(2),
                "phone_muted": .bool(CoreDeviceInput.shared.isPhoneMuted),
            ], nil)
        case "phone_muted":
            guard let muted = params?["muted"]?.boolValue else {
                return (nil, .invalidParams)
            }
            guard CoreDeviceInput.shared.setPhoneMuted(muted) else {
                return (nil, .serverError("Unable to change media volume on this device"))
            }
            return ([
                "muted": .bool(CoreDeviceInput.shared.isPhoneMuted),
                "applied": .bool(true),
                "mode": .string("media_volume"),
            ], nil)
        case "ax_probe":
            return axProbe(cmd)
        case "page_source", "view_tree", "ui_tree":
            return pageSource(cmd)
        case "find_element":
            return findElement(cmd)
        case "tap":
            return tap(cmd, long: false)
        case "tap_element", "find_and_tap":
            return tapElement(cmd)
        case "double_tap":
            return doubleTap(cmd)
        case "long_press":
            return tap(cmd, long: true)
        case "swipe", "drag":
            return drag(cmd)
        case "gesture":
            return gesture(params)
        case "page", "page_down", "page_up", "scroll":
            return page(cmd, method: method)
        case "scroll_to_element", "scroll_to":
            return scrollToElement(cmd)
        case "collect":
            return collect(cmd)
        case "read_value":
            return readValue(cmd)
        case "screen_text", "ocr":
            return screenText(cmd)
        case "home":
            return pressHome()
        case "app_switcher":
            return appSwitcher()
        case "notification_center":
            return notificationCenter()
        case "control_center":
            return controlCenter()
        case "rotate":
            return rotate(cmd)
        case "lock":
            return lock()
        case "unlock":
            return unlock()
        case "is_locked":
            return isLocked()
        case "power", "power_button":
            return power(cmd)
        case "action_button", "action":
            return actionButton(cmd)
        case "volume":
            return volume(cmd)
        case "button", "hw_button":
            return hardwareButton(params)
        case "touch":
            return liveTouch(params)
        case "system_screenshot":
            return systemScreenshot()
        case "keep_awake":
            return keepAwake(cmd)
        case "key":
            return pressKey(cmd)
        case "type":
            return typeText(cmd)
        case "clear_text":
            return clearText(cmd)
        case "launch_app":
            return launchApp(cmd, activate: false)
        case "activate_app":
            return launchApp(cmd, activate: true)
        case "terminate_app":
            return terminateApp(cmd)
        case "resolve_app", "search_app", "search_apps":
            return resolveApp(cmd)
        case "list_apps", "installed_apps":
            return listApps(cmd)
        case "screenshot":
            return screenshot(cmd)
        case "clipboard":
            return clipboard(cmd)
        case "open_url", "open":
            return openURL(cmd)
        case "system_broadcast":
            return SystemBroadcastStarter.handle(params, foreground: { self.currentBundleID() }) { self.dispatch(method: $0, params: $1) }
        case "logs", "recent_logs":
            return logs(cmd)
        case "run_steps":
            return runSteps(params)
        case "wait":
            return wait(cmd, params: params)
        case "wait_for":
            return waitFor(cmd, params: params)
        case "reset":
            return reset()
        default:
            return notImplemented(method)
        }
    }

    // MARK: - Device

    private func deviceInfo() -> ([String: JSONValue]?, JSONRPCError?) {
        refreshMetricsIfNeeded()
        let iface = interfaceState(probe: true)
        let device = UIDevice.current
        let capabilities = CoreDeviceCapabilities.current()
        let s = CoreDeviceInput.shared.status()
        var core: [String: JSONValue] = s.json
        core.merge([
            "tree": .string("ax"),
            "engine": .string(ControlEngine.coreDevice.rawValue),
        ]) { _, new in new }
        core.merge(CoreDeviceAX.shared.statusJSON) { _, new in new }
        var system = SystemMetrics.snapshot()
        system["screen_locked"] = .bool(LockStateMonitor.shared().isLocked)
        if let foreground = currentBundleID() {
            system["foreground_app"] = .string(foreground)
        }
        return ([
            "device_name": .string(device.name),
            "model": .string(device.model),
            // The app's interface (what `screenshot` shows) and the device's own
            // orientation (the orientation service's last word; "unknown" until
            // this session has turned it once).
            "orientation": .string(iface.orientation),
            "device_orientation": .string(CoreDeviceOrientation.shared.known ?? "unknown"),
            "system_version": .string(device.systemVersion),
            "point_width": .double(Double(iface.size.width)),
            "point_height": .double(Double(iface.size.height)),
            "pixel_width": .int(Int(iface.size.width * scale)),
            "pixel_height": .int(Int(iface.size.height * scale)),
            "display_width": .double(Double(displaySize.width)),
            "display_height": .double(Double(displaySize.height)),
            "scale": .double(Double(scale)),
            "server_version": .string(RPCMethodRegistry.serverVersion),
            "device_id": .string(NearbyIdentity.deviceID),
            "build": .string(RPCMethodRegistry.buildTimestamp),
            "protocol_version": .int(RPCMethodRegistry.protocolVersion),
            "capabilities": .array(capabilities.tags.map { .string($0) }),
            "actions": .object(capabilities.actions.mapValues { .bool($0) }),
            "action_reasons": .object(capabilities.reasons.mapValues { .string($0) }),
            "device": .object(capabilities.device),
            "skill_version": .string(RPCMethodRegistry.serverVersion),
            "control_engine": .string(ControlEngine.coreDevice.rawValue),
            "coredevice": .object(core),
            "system": .object(system),
            "hint": .string("CoreDevice engine: tree=remoteAXService, input=Indigo. Check `actions` before using a control; unsupported controls name their reason in `action_reasons`."),
        ], nil)
    }

    private func refreshMetricsIfNeeded() {
        guard !metricsLoaded else { return }
        metricsLoaded = true
        // The panel's pixel density from one screenshot (its long side is the
        // display's long side whichever way the app is turned).
        if let data = CoreDeviceScreenshot.shared.take(.jpeg),
           let cg = UIImage(data: data)?.cgImage, cg.width > 0, cg.height > 0 {
            noteShape(pixelWidth: cg.width, pixelHeight: cg.height)
            scale = Double(max(cg.width, cg.height)) / max(1, Double(displaySize.height))
        } else {
            scale = UIScreen.main.scale
        }
    }

    /// CoreDevice's AX root carries the frontmost process id even when the
    /// XCTest-only ForegroundApp helper returns nil (the in-process runner has
    /// no testmanagerd accessibility session). Map that pid back to a bundle
    /// id through appservice, then fall back to the XCTest probe.
    private func currentBundleID() -> String? {
        // SpringBoard owns the status bar and overlays, so its elements can
        // come first even with an app in front: an app other than SpringBoard
        // wins when the walk sees one.
        if let elements = CoreDeviceAX.shared.walkDetailed(maxElements: 24, budget: 1, retryRootOnly: false, settle: false)?.elements {
            var pids: [Int32] = []
            for e in elements where (e.isApp || e.pid > 0) && e.pid > 0 && !pids.contains(e.pid) {
                pids.append(e.pid)
            }
            let bundles = pids.compactMap { CoreDeviceAppService.bundleID(forPID: UInt32($0)) }
            if let app = bundles.first(where: { $0 != "com.apple.springboard" }) ?? bundles.first {
                return app
            }
        }
        return ForegroundApp.currentBundleID()
    }

    /// Whether the interface is wider than tall right now, from a screenshot
    /// (UIScreen in the runner does not follow another app's rotation).
    private func readDisplayLandscape() -> Bool? {
        // Only the picture's shape is needed: the PNG as captured, its size read
        // from the header (no JPEG transcode, no decode).
        guard let data = CoreDeviceScreenshot.shared.take(.png),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
        noteShape(pixelWidth: width, pixelHeight: height)
        return width > height
    }

    // MARK: - Tree

    private func walkResult(_ cmd: ActionCommand) -> AXWalkResult? {
        let maxElements = max(1, min(cmd.maxElements ?? 2000, 4000))
        let budget = max(0.1, min(Double(cmd.budgetMS ?? 4000) / 1000, 15))
        return CoreDeviceAX.shared.walkDetailed(maxElements: maxElements, budget: budget)
    }

    private func walk(_ cmd: ActionCommand) -> [AXElement]? {
        walkResult(cmd)?.elements
    }

    /// One line of `page_source`: a label with a line break in it would
    /// otherwise read as a second element.
    private static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private func axProbe(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let start = ProcessInfo.processInfo.systemUptime
        guard let walked = walkResult(cmd) else { return axUnavailable() }
        let elements = walked.elements
        var out: [String: JSONValue] = [
            "source": .string("coredevice-ax"),
            "count": .int(elements.count),
            "elements": .array(CoreDeviceAX.jsonElements(elements)),
            "truncated": .bool(walked.truncated),
            "timing_ms": .int(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)),
        ]
        if let reason = walked.reason { out["truncated_reason"] = .string(reason) }
        if walked.settling { out["settling"] = .bool(true) }
        return (out, nil)
    }

    private func pageSource(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let start = ProcessInfo.processInfo.systemUptime
        guard let walked = walkResult(cmd) else { return axUnavailable() }
        let elements = walked.elements
        let fetch = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        let renderStart = ProcessInfo.processInfo.systemUptime
        var lines: [String] = []
        for e in elements {
            if cmd.maxDepth.map({ e.depth > $0 }) == true { continue }
            if cmd.visibleOnly == true,
               (!e.visible || (e.hasFrame && !e.frame.intersects(screenRect))) { continue }
            if let filter = cmd.filterLabel, !filter.isEmpty,
               !e.label.localizedCaseInsensitiveContains(filter),
               !e.value.localizedCaseInsensitiveContains(filter),
               !e.identifier.localizedCaseInsensitiveContains(filter) { continue }
            if let type = cmd.filterType, !type.isEmpty,
               typeName(e.type).localizedCaseInsensitiveCompare(type) != .orderedSame { continue }
            var parts = ["\(typeName(e.type)), label: '\(Self.oneLine(e.label))'"]
            if !e.value.isEmpty { parts.append("value: '\(Self.oneLine(e.value))'") }
            if !e.identifier.isEmpty { parts.append("id: '\(Self.oneLine(e.identifier))'") }
            // Widget content has no frame that can be placed on the screen (its
            // own are widget-local); say so rather than print {{0, 0}, {0, 0}}.
            parts.append(e.hasFrame
                ? "{{\(Int(e.frame.minX)), \(Int(e.frame.minY))}, {\(Int(e.frame.width)), \(Int(e.frame.height))}}"
                : (e.remote ? "remote" : "no frame"))
            lines.append(String(repeating: "  ", count: max(0, e.depth)) + parts.joined(separator: ", "))
        }
        let render = Int((ProcessInfo.processInfo.systemUptime - renderStart) * 1000)
        var truncation: [String: JSONValue] = [:]
        if let reason = walked.reason { truncation["truncated_reason"] = .string(reason) }
        if walked.settling { truncation["settling"] = .bool(true) }
        return ([
            "source": .string(lines.joined(separator: "\n")),
            "truncated": .bool(walked.truncated),
            "total_returned": .int(lines.count),
            "max_children_used": .int(0),
            "timing": .object(["fetch_ms": .int(fetch), "render_ms": .int(render)]),
            "coordinate_space": .string("points"),
            "channel": .object([
                "ax_coverage": .string("tree"),
                "recommended": .string("tree"),
                "why": .string("CoreDevice remoteAXService"),
            ]),
            "hint": .string(walked.settling
                ? "The foreground just changed and this tree may still be the previous screen or part of the new one; read page_source again."
                : "CoreDevice AX tree. Use find_element → tap{ref} for labelled controls; type/launch/screenshot/clipboard are available in this engine."),
        ].merging(truncation) { _, new in new }, nil)
    }

    private func findElement(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        guard let wanted = cmd.elementId, !wanted.isEmpty else {
            return (nil, JSONRPCError(code: -32602, message: "find_element requires element_id", data: nil))
        }
        guard let elements = walk(cmd) else { return axUnavailable() }
        let contains = cmd.matchMode == "contains"
        let type = cmd.elementType
        let visibleOnly = cmd.visibleOnly == true
        let hit = elements.first { e in
            if visibleOnly, !e.visible || (e.hasFrame && !e.frame.intersects(screenRect)) {
                return false
            }
            if let type, !type.isEmpty, typeName(e.type).localizedCaseInsensitiveCompare(type) != .orderedSame {
                return false
            }
            let fields = [e.label, e.identifier, e.value]
            if contains {
                return fields.contains { $0.localizedCaseInsensitiveContains(wanted) }
            }
            return fields.contains { $0.caseInsensitiveCompare(wanted) == .orderedSame }
        }
        guard let e = hit else {
            return ([
                "exists": .bool(false),
                "message": .string("No CoreDevice AX element matched '\(wanted)'."),
                "source": .string("ax"),
            ], nil)
        }
        var found: [String: JSONValue] = [
            "exists": .bool(true),
            "ref": .string("ax:\(e.pid):\(e.objectID)"),
            "label": .string(e.label),
            "value": .string(e.value),
            "identifier": .string(e.identifier),
            "element_type": .string(typeName(e.type)),
            "has_frame": .bool(e.hasFrame),
            "source": .string("ax"),
        ]
        if e.hasFrame {
            found["x"] = .double(e.frame.origin.x)
            found["y"] = .double(e.frame.origin.y)
            found["width"] = .double(e.frame.width)
            found["height"] = .double(e.frame.height)
            found["center_x"] = .double(e.frame.midX)
            found["center_y"] = .double(e.frame.midY)
        }
        return (found, nil)
    }

    // MARK: - Input

    private func tap(_ cmd: ActionCommand, long: Bool) -> ([String: JSONValue]?, JSONRPCError?) {
        let point: CGPoint?
        if let ref = cmd.ref, ref.hasPrefix("ax:") {
            let parts = ref.split(separator: ":")
            guard parts.count == 3, let pid = Int32(parts[1]), let objectID = UInt64(parts[2]),
                  let elements = walk(cmd),
                  let e = elements.first(where: { $0.pid == pid && $0.objectID == objectID }) else {
                return (nil, JSONRPCError(code: -32602, message: "AX ref '\(ref)' no longer exists; read page_source again.", data: nil))
            }
            guard e.hasFrame else {
                return (nil, JSONRPCError(code: -32602, message: "AX ref '\(ref)' has no frame on screen (widget content); tap by coordinates.", data: nil))
            }
            point = CGPoint(x: e.frame.midX, y: e.frame.midY)
        } else if let x = cmd.x, let y = cmd.y {
            point = CGPoint(x: x, y: y)
        } else {
            point = nil
        }
        let frame = inputFrame(space: cmd.space)
        guard let point, CGRect(origin: .zero, size: frame.interface).contains(point) else {
            return (nil, JSONRPCError(code: -32602, message: "tap needs an in-screen x/y or an AX ref", data: nil))
        }
        let target = frame.toDisplay(point)
        let ok: Bool
        if long {
            ok = CoreDeviceInput.shared.hold(x: target.x, y: target.y,
                                             width: Double(frame.display.width), height: Double(frame.display.height),
                                             duration: min(max(cmd.duration ?? 1, 0.3), 10))
        } else {
            ok = CoreDeviceInput.shared.tap(x: target.x, y: target.y,
                                            width: Double(frame.display.width), height: Double(frame.display.height))
        }
        guard ok else {
            return hidUnavailable()
        }
        noteTouchEnd()
        return ([
            "message": .string("\(long ? "Long pressed" : "Tapped") at (\(Int(point.x)), \(Int(point.y))) (CoreDevice)"),
            "backend": .string("coredevice"),
        ], nil)
    }

    /// `tap_element` / `find_and_tap` are find_element + tap{ref}. The ref is
    /// deliberately resolved again in `tap` so an element that moved between
    /// the read and the tap cannot be hit at stale coordinates.
    private func tapElement(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        if let ref = cmd.ref, !ref.isEmpty {
            var next = cmd
            next.ref = ref
            return tap(next, long: false)
        }
        guard let wanted = cmd.elementId, !wanted.isEmpty else {
            return (nil, JSONRPCError(
                code: -32602,
                message: "tap_element needs element_id or ref",
                data: nil
            ))
        }
        let found = findElement(cmd)
        if let error = found.1 { return (nil, error) }
        guard let result = found.0,
              let ref = result["ref"]?.stringValue else {
            return (nil, JSONRPCError(
                code: -32602,
                message: "No matching CoreDevice AX element for '\(wanted)'",
                data: nil
            ))
        }
        var next = cmd
        next.ref = ref
        return tap(next, long: false)
    }

    private func doubleTap(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let first = tap(cmd, long: false)
        if let error = first.1 { return (nil, error) }
        usleep(80_000)
        let second = tap(cmd, long: false)
        if let error = second.1 { return (nil, error) }
        return ([
            "message": .string("Double tapped (CoreDevice)"),
            "backend": .string("coredevice"),
        ], nil)
    }

    private func drag(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        guard let fx = cmd.fromX, let fy = cmd.fromY, let tx = cmd.toX, let ty = cmd.toY else {
            return (nil, JSONRPCError(code: -32602, message: "swipe/drag need from_x/from_y/to_x/to_y", data: nil))
        }
        let duration = min(max(cmd.duration ?? 0.3, 0.05), 3)
        let frame = inputFrame(space: cmd.space)
        let from = frame.toDisplay(CGPoint(x: fx, y: fy))
        let to = frame.toDisplay(CGPoint(x: tx, y: ty))
        guard CoreDeviceInput.shared.drag(fromX: from.x, fromY: from.y, toX: to.x, toY: to.y,
                                          width: Double(frame.display.width), height: Double(frame.display.height),
                                          duration: duration) else {
            return hidUnavailable()
        }
        return ([
            "message": .string("Dragged from (\(Int(fx)),\(Int(fy))) to (\(Int(tx)),\(Int(ty))) (CoreDevice)"),
            "backend": .string("coredevice"),
        ], nil)
    }

    // MARK: - Scrolling and reading

    private func page(_ cmd: ActionCommand, method: String) -> ([String: JSONValue]?, JSONRPCError?) {
        let direction: String
        if method == "page_down" { direction = "down" }
        else if method == "page_up" { direction = "up" }
        else { direction = (cmd.direction ?? "down").lowercased() }
        guard direction == "down" || direction == "up" else {
            return (nil, JSONRPCError(code: -32602, message: "page direction is down or up", data: nil))
        }
        let pages = min(max(cmd.distance ?? 1, 0.1), 4)
        let before = walkTexts(maxElements: 1200, budget: 1.2).map(Set.init)
        guard pageDrag(direction: direction, distance: pages) else {
            return hidUnavailable()
        }
        let after = walkTexts(maxElements: 1200, budget: 1.2).map(Set.init)
        let moved = before == nil || after == nil || before != after
        return ([
            "message": .string("Scrolled \(direction) (CoreDevice)"),
            "screen": .object([
                "width": .double(Double(screen.width)),
                "height": .double(Double(screen.height)),
            ]),
            "moved": .bool(moved),
            "at_end": .bool(!moved),
            "hint": .string(moved
                ? "Read again with page_source or screenshot."
                : "The screen did not change; this is probably the end of the scrollable content."),
        ], nil)
    }

    @discardableResult
    private func pageDrag(direction: String, distance: Double) -> Bool {
        let frame = inputFrame(space: nil)
        let size = frame.interface
        let travel = size.height * 0.66 * distance
        let x = size.width * 0.5
        let fromY = direction == "up" ? size.height * 0.25 : size.height * 0.75
        let toY = direction == "up" ? fromY + travel : fromY - travel
        let from = frame.toDisplay(CGPoint(x: x, y: fromY))
        let to = frame.toDisplay(CGPoint(x: x, y: toY))
        return CoreDeviceInput.shared.drag(
            fromX: from.x, fromY: from.y, toX: to.x, toY: to.y,
            width: Double(frame.display.width), height: Double(frame.display.height),
            duration: 0.35
        )
    }

    private func scrollToElement(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        guard let wanted = cmd.elementId, !wanted.isEmpty else {
            return (nil, JSONRPCError(code: -32602, message: "scroll_to_element needs element_id", data: nil))
        }
        let contains = (cmd.matchMode ?? "exact").lowercased() == "contains"
        let type = cmd.elementType
        let maxMoves = min(max(Int(cmd.distance ?? 12), 1), 40)
        var swipes = 0

        func find(_ elements: [AXElement]) -> AXElement? {
            elements.first { element in
                if let type, !type.isEmpty,
                   typeName(element.type).localizedCaseInsensitiveCompare(type) != .orderedSame {
                    return false
                }
                let fields = [element.label, element.identifier]
                if contains {
                    return fields.contains { $0.localizedCaseInsensitiveContains(wanted) }
                }
                return fields.contains { $0.caseInsensitiveCompare(wanted) == .orderedSame }
            }
        }

        guard let first = walk(cmd) else { return axUnavailable() }
        if let hit = find(first) {
            if hit.hasFrame, hit.frame.intersects(screenRect) {
                return ([
                    "found": .bool(true),
                    "swipes": .int(0),
                    "ref": .string("ax:\(hit.pid):\(hit.objectID)"),
                    "x": .double(hit.frame.origin.x),
                    "y": .double(hit.frame.origin.y),
                    "center_x": .double(hit.frame.midX),
                    "center_y": .double(hit.frame.midY),
                    "label": .string(hit.label),
                    "visibility": .string("in_view"),
                ], nil)
            }
            let direction = hit.frame.midY > screen.height / 2 ? "down" : "up"
            for _ in 0..<maxMoves {
                guard pageDrag(direction: direction, distance: 1) else { return hidUnavailable() }
                swipes += 1
                guard let elements = walk(cmd) else { return axUnavailable() }
                if let now = find(elements), now.hasFrame, now.frame.intersects(screenRect) {
                    return ([
                        "found": .bool(true),
                        "swipes": .int(swipes),
                        "ref": .string("ax:\(now.pid):\(now.objectID)"),
                        "x": .double(now.frame.origin.x),
                        "y": .double(now.frame.origin.y),
                        "center_x": .double(now.frame.midX),
                        "center_y": .double(now.frame.midY),
                        "label": .string(now.label),
                        "visibility": .string("in_view"),
                    ], nil)
                }
            }
        } else {
            for _ in 0..<maxMoves {
                guard pageDrag(direction: "down", distance: 1) else { return hidUnavailable() }
                swipes += 1
                guard let elements = walk(cmd) else { return axUnavailable() }
                if let now = find(elements), now.hasFrame, now.frame.intersects(screenRect) {
                    return ([
                        "found": .bool(true),
                        "swipes": .int(swipes),
                        "ref": .string("ax:\(now.pid):\(now.objectID)"),
                        "x": .double(now.frame.origin.x),
                        "y": .double(now.frame.origin.y),
                        "center_x": .double(now.frame.midX),
                        "center_y": .double(now.frame.midY),
                        "label": .string(now.label),
                        "visibility": .string("in_view"),
                    ], nil)
                }
            }
        }
        return ([
            "found": .bool(false),
            "swipes": .int(swipes),
            "hint": .string("Not found after scrolling. Check the label, or use page_source on the current screen."),
        ], nil)
    }

    private func collect(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let pages = min(max(cmd.pages ?? 3, 0), 8)
        let minLength = max(cmd.minLength ?? 2, 0)
        let direction = (cmd.direction ?? "down").lowercased() == "up" ? "up" : "down"
        let start = ProcessInfo.processInfo.systemUptime
        var seen = Set<String>()
        var items: [JSONValue] = []
        var screens = 0
        var atEnd = false

        func readScreen() -> Bool {
            guard let elements = walk(cmd) else { return false }
            screens += 1
            for element in elements {
                let text = element.label.isEmpty ? element.value : element.label
                guard text.count >= minLength, seen.insert(text).inserted else { continue }
                guard element.hasFrame else { continue }
                items.append(.object([
                    "text": .string(text),
                    "type": .string(typeName(element.type)),
                    "x": .double(element.frame.origin.x),
                    "y": .double(element.frame.origin.y),
                    "width": .double(element.frame.width),
                    "height": .double(element.frame.height),
                    "screen": .int(screens),
                ]))
            }
            return true
        }

        guard readScreen() else { return axUnavailable() }
        for _ in 0..<pages {
            guard pageDrag(direction: direction, distance: 1) else { return hidUnavailable() }
            if !readScreen() { return axUnavailable() }
            if items.count == 0 { atEnd = true; break }
        }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        return ([
            "items": .array(items),
            "new_count": .int(items.count),
            "screens_read": .int(screens),
            "at_end": .bool(atEnd),
            "elapsed_ms": .int(elapsed),
            "hint": .string("Items are text visible on the collected screens; tap them by center coordinates if needed."),
        ], nil)
    }

    private func readValue(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        guard let elements = walk(cmd) else { return axUnavailable() }
        let hit: AXElement?
        if let ref = cmd.ref {
            let parts = ref.split(separator: ":")
            if parts.count == 3, let pid = Int32(parts[1]), let objectID = UInt64(parts[2]) {
                hit = elements.first { $0.pid == pid && $0.objectID == objectID }
            } else {
                hit = nil
            }
        } else if let wanted = cmd.elementId, !wanted.isEmpty {
            let contains = (cmd.matchMode ?? "exact").lowercased() == "contains"
            hit = elements.first { element in
                if let type = cmd.elementType, !type.isEmpty,
                   typeName(element.type).localizedCaseInsensitiveCompare(type) != .orderedSame {
                    return false
                }
                let fields = [element.label, element.identifier]
                return contains
                    ? fields.contains { $0.localizedCaseInsensitiveContains(wanted) }
                    : fields.contains { $0.caseInsensitiveCompare(wanted) == .orderedSame }
            }
        } else {
            return (nil, JSONRPCError(code: -32602, message: "read_value needs element_id or ref", data: nil))
        }
        guard let hit else {
            return (nil, JSONRPCError(code: -32602, message: "No matching CoreDevice AX element", data: nil))
        }
        let limit = min(max(cmd.maxLength ?? 8192, 1), 65536)
        func cut(_ value: String) -> (String, Bool) {
            guard value.utf16.count > limit else { return (value, false) }
            return (String(value.prefix(limit)), true)
        }
        let (label, labelCut) = cut(hit.label)
        let (value, valueCut) = cut(hit.value)
        return ([
            "element_type": .string(typeName(hit.type)),
            "label": .string(label),
            "value": .string(value),
            "label_length": .int(hit.label.utf16.count),
            "value_length": .int(hit.value.utf16.count),
            "truncated": .bool(labelCut || valueCut),
        ], nil)
    }

    private func screenText(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        guard let data = CoreDeviceScreenshot.shared.take(.jpeg),
              let image = UIImage(data: data),
              let cg = image.cgImage else {
            return (nil, JSONRPCError(
                code: -32000,
                message: "CoreDevice screenshot is unavailable for OCR: \(CoreDeviceScreenshot.shared.lastFailure ?? "unknown")",
                data: nil
            ))
        }
        noteShape(pixelWidth: cg.width, pixelHeight: cg.height)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = (cmd.matchMode ?? "").lowercased() == "fast" ? .fast : .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        if let filter = cmd.elementId, !filter.isEmpty { request.customWords = [filter] }
        guard Self.visionLock.wait(timeout: .now() + 12) == .success else {
            return (nil, JSONRPCError(code: -32000, message: "OCR is busy with another request", data: nil))
        }
        defer { Self.visionLock.signal() }
        do {
            try VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:]).perform([request])
        } catch {
            return (nil, JSONRPCError(code: -32000, message: "OCR failed: \(error.localizedDescription)", data: nil))
        }
        let minConfidence = Float(cmd.scale ?? 0.3)
        var items: [JSONValue] = []
        for observation in request.results ?? [] {
            guard let top = observation.topCandidates(1).first,
                  top.confidence >= minConfidence else { continue }
            if let filter = cmd.elementId, !filter.isEmpty,
               !top.string.localizedCaseInsensitiveContains(filter) { continue }
            let box = observation.boundingBox
            let x = box.minX * Double(screen.width)
            let width = box.width * Double(screen.width)
            let height = box.height * Double(screen.height)
            let y = (1 - box.maxY) * Double(screen.height)
            items.append(.object([
                "label": .string(top.string),
                "confidence": .double(Double(top.confidence)),
                "x": .double(x.rounded()),
                "y": .double(y.rounded()),
                "width": .double(width.rounded()),
                "height": .double(height.rounded()),
                "center_x": .double((x + width / 2).rounded()),
                "center_y": .double((y + height / 2).rounded()),
                "element_type": .string("OCRText"),
                "source": .string("ocr"),
                "exists": .bool(true),
            ]))
        }
        return ([
            "count": .int(items.count),
            "items": .array(items),
            "coordinate_space": .string("points"),
            "hint": .string("OCR of the current CoreDevice screenshot. Coordinates go stale after scrolling."),
        ], nil)
    }

    /// `gesture {fingers: [[{x, y, t}, …], …]}`: the live control page's
    /// multi-point drag path. Indigo carries one or two contacts; 3–5 finger
    /// paths are rejected explicitly instead of silently falling back.
    private func gesture(_ params: [String: JSONValue]?) -> ([String: JSONValue]?, JSONRPCError?) {
        guard case .array(let rawFingers)? = params?["fingers"],
              (1...5).contains(rawFingers.count) else {
            return (nil, JSONRPCError(code: -32602,
                                      message: "gesture needs fingers: 1 to 5 paths, each [{x, y, t}, …].",
                                      data: ["outcome": .string("not_sent"), "retry_safe": .bool(true)]))
        }
        guard rawFingers.count <= 2 else {
            return (nil, JSONRPCError(code: -32601,
                                      message: "3–5 finger gestures are not implemented in the CoreDevice engine yet.",
                                      data: ["outcome": .string("not_sent")]))
        }
        let manual = params?["manual"]?.boolValue == true
        let frame = inputFrame(space: params?["space"]?.stringValue)
        let size = frame.interface
        var paths: [[CoreDeviceInput.TouchSample]] = []
        for raw in rawFingers {
            guard case .array(let samples) = raw, (1...400).contains(samples.count) else {
                return (nil, JSONRPCError(code: -32602, message: "Each finger is a path of 1 to 400 points.",
                                          data: ["outcome": .string("not_sent")]))
            }
            var path: [CoreDeviceInput.TouchSample] = []
            var lastT = 0.0
            for sample in samples {
                guard case .object(let object) = sample,
                      let x = object["x"]?.doubleValue,
                      let y = object["y"]?.doubleValue else {
                    return (nil, JSONRPCError(code: -32602, message: "Each point is {x, y, t}.",
                                              data: ["outcome": .string("not_sent")]))
                }
                let px: Double
                let py: Double
                if manual {
                    px = min(max(x, 1), Double(size.width) - 1)
                    py = min(max(y, 1), Double(size.height) - 1)
                } else {
                    guard x >= 0, x <= Double(size.width),
                          y >= 0, y <= Double(size.height) else {
                        return (nil, JSONRPCError(code: -32602,
                                                  message: "Gesture point (\(Int(x)), \(Int(y))) is outside the screen.",
                                                  data: ["outcome": .string("not_sent")]))
                    }
                    px = x
                    py = y
                }
                let t = min(max(object["t"]?.doubleValue ?? lastT, lastT), 10)
                let at = frame.toDisplay(CGPoint(x: px, y: py))
                path.append(CoreDeviceInput.TouchSample(x: at.x, y: at.y, t: t))
                lastT = t
            }
            paths.append(path)
        }
        let ok: Bool
        if paths.count == 1 {
            ok = CoreDeviceInput.shared.gesturePath(paths[0],
                                                    width: Double(frame.display.width),
                                                    height: Double(frame.display.height))
        } else {
            ok = CoreDeviceInput.shared.gesturePath2(paths[0], paths[1],
                                                     width: Double(frame.display.width),
                                                     height: Double(frame.display.height))
        }
        guard ok else {
            return hidUnavailable()
        }
        let end = paths.flatMap { $0 }.map(\.t).max() ?? 0
        return ([
            "message": .string("Performed a \(paths.count)-finger gesture over \(String(format: "%.2g", end))s (CoreDevice)"),
            "backend": .string("coredevice"),
        ], nil)
    }

    private func pressHome() -> ([String: JSONValue]?, JSONRPCError?) {
        guard CoreDeviceInput.shared.button(usagePage: 0x0C, usage: 0x40, holdMs: 80) else {
            return hidUnavailable()
        }
        return (["message": .string("Pressed Home (CoreDevice)"), "backend": .string("coredevice")], nil)
    }

    private func appSwitcher() -> ([String: JSONValue]?, JSONRPCError?) {
        guard CoreDeviceInput.shared.button(usagePage: Self.consumerPage, usage: Self.homeUsage, holdMs: 40) else {
            return hidUnavailable()
        }
        usleep(90_000)
        guard CoreDeviceInput.shared.button(usagePage: Self.consumerPage, usage: Self.homeUsage, holdMs: 40) else {
            return hidUnavailable()
        }
        return ([
            "message": .string("Opened the app switcher with a double Home press (CoreDevice)"),
            "backend": .string("coredevice"),
        ], nil)
    }

    private func notificationCenter() -> ([String: JSONValue]?, JSONRPCError?) {
        edgeSwipe(xFraction: 0.5, label: "Notification Center")
    }

    private func controlCenter() -> ([String: JSONValue]?, JSONRPCError?) {
        edgeSwipe(xFraction: 0.92, label: "Control Center")
    }

    private func edgeSwipe(xFraction: Double, label: String) -> ([String: JSONValue]?, JSONRPCError?) {
        let frame = inputFrame(space: nil)
        let x = Double(frame.interface.width) * xFraction
        let from = frame.toDisplay(CGPoint(x: x, y: 1))
        let to = frame.toDisplay(CGPoint(x: x, y: Double(frame.interface.height) * 0.52))
        guard CoreDeviceInput.shared.drag(
            fromX: from.x, fromY: from.y,
            toX: to.x, toY: to.y,
            width: Double(frame.display.width), height: Double(frame.display.height),
            duration: 0.28
        ) else {
            return hidUnavailable()
        }
        return ([
            "message": .string("Opened \(label) (CoreDevice)"),
            "backend": .string("coredevice"),
        ], nil)
    }

    /// Turns the *device* (the orientation service) and reports what happened.
    /// The service has no query, so the plan starts from what its last reply
    /// said, every step's reply is read back and decides the next step, and the
    /// answer is the last reply — never the request. The app in front decides
    /// whether its interface follows (the Home Screen does not), which is read
    /// from a screenshot and reported separately.
    private func rotate(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let service = CoreDeviceOrientation.shared
        let requested = (cmd.orientation ?? "").lowercased()
        if ["face_up", "face_down"].contains(requested) {
            return (nil, JSONRPCError(
                code: -32601,
                message: "CoreDevice does not expose face-up or face-down rotation.",
                data: ["outcome": .string("not_sent")]
            ))
        }
        _ = interfaceState(probe: true)
        let startKnown = service.known
        let target: String
        if requested.isEmpty {
            let landscape = startKnown.map { $0.hasPrefix("landscape") } ?? interfaceState().orientation.hasPrefix("landscape")
            target = landscape ? "portrait" : "landscapeRight"
        } else {
            target = Self.normalizedOrientation(requested)
        }
        let order = Self.orientationOrder
        guard let targetIndex = order.firstIndex(of: target) else {
            return (nil, JSONRPCError(
                code: -32602,
                message: "rotate orientation must be portrait, landscape_left, landscape_right or portrait_upside_down",
                data: ["outcome": .string("not_sent")]
            ))
        }
        var steps = 0
        var reached = startKnown == target
        var lastState: CoreDeviceOrientationState?
        // Without a reply to start from, assume the first step from portrait
        // and let the reply correct it.
        var current = startKnown.flatMap { order.firstIndex(of: $0) } ?? 0
        var flipped = false
        var previousDistance = Self.cyclicDistance(current, targetIndex)
        while !reached, steps < 6 {
            let ahead = (targetIndex - current + 4) % 4
            // The orientation order is counter-clockwise: +1 is a left step,
            // +3 a right one, +2 either way.
            var direction: CoreDeviceRotationDirection = ahead == 1 ? .left : .right
            if flipped { direction = direction == .left ? .right : .left }
            guard let state = service.rotate(direction) else {
                if let lastState {
                    return (rotateReply(target: target, state: lastState, steps: steps), nil)
                }
                return (nil, JSONRPCError(
                    code: -32000,
                    message: "CoreDevice rotation is unavailable: \(CoreDeviceInput.shared.status().reason ?? "tunnel or devicecontrol service unavailable")",
                    data: ["outcome": .string("not_sent")]
                ))
            }
            if state.locked {
                return (nil, JSONRPCError(
                    code: -32000,
                    message: "Unable to rotate device: Orientation Lock is enabled.",
                    data: ["outcome": .string("not_sent"), "locked": .bool(true)]
                ))
            }
            steps += 1
            lastState = state
            guard let index = order.firstIndex(of: state.orientation) else { break }
            reached = state.orientation == target
            // A step that did not bring it closer (the Home Screen makes the
            // service step from portrait, not from upside-down): try the
            // other direction next.
            let distance = Self.cyclicDistance(index, targetIndex)
            if !reached, distance >= previousDistance { flipped.toggle() }
            previousDistance = distance
            current = index
            // The service acknowledges before its spring animation ends; a
            // step sent into the middle of one is coalesced.
            if !reached { usleep(400_000) }
        }
        // The interface follows the device after the animation: read its
        // shape back (the evidence) once it settled.
        usleep(steps > 0 ? 800_000 : 0)
        guard let state = lastState ?? startKnown.map({ CoreDeviceOrientationState(orientation: $0, nonFlatOrientation: $0, locked: false) }) else {
            return (nil, JSONRPCError(code: -32000, message: "Rotation returned no state.", data: nil))
        }
        _ = readDisplayLandscape()
        var result = rotateReply(target: target, state: state, steps: steps)
        if steps == 0 {
            // Nothing was sent: the last reply of this session says it is
            // there. A rotation by someone else since then is not visible.
            result["message"] = .string("Already in the requested orientation (as of the last reply from the device)")
            result["verified"] = .bool(false)
        }
        return (result, nil)
    }

    private func rotateReply(target: String, state: CoreDeviceOrientationState, steps: Int) -> [String: JSONValue] {
        let after = interfaceState()
        let deviceOK = state.orientation == target
        let targetLandscape = target.hasPrefix("landscape")
        let interfaceTurned = after.orientation.hasPrefix("landscape") == targetLandscape
        var message: String
        if !deviceOK {
            message = "The device did not reach \(target); it reports \(state.orientation)."
        } else if interfaceTurned || target == "portraitUpsideDown" {
            message = "Rotated device (CoreDevice)"
        } else {
            message = "The device turned to \(target), but the app in front stays \(after.orientation) (the Home Screen never turns on iPhone)."
        }
        var result: [String: JSONValue] = [
            "message": .string(message),
            "orientation": .string(after.orientation),
            "device_orientation": .string(state.orientation),
            "requested_orientation": .string(target),
            "service_orientation": .string(state.orientation),
            "non_flat_orientation": .string(state.nonFlatOrientation),
            "rotated": .bool(deviceOK),
            "interface_turned": .bool(interfaceTurned),
            "steps": .int(steps),
            "verified": .bool(true),
            "point_width": .double(Double(after.size.width)),
            "point_height": .double(Double(after.size.height)),
            "display_width": .double(Double(displaySize.width)),
            "display_height": .double(Double(displaySize.height)),
            "locked": .bool(state.locked),
            "backend": .string("coredevice"),
        ]
        if !deviceOK { result["outcome"] = .string("unknown") }
        return result
    }

    private static let orientationOrder = ["portrait", "landscapeLeft", "portraitUpsideDown", "landscapeRight"]

    private static func cyclicDistance(_ a: Int, _ b: Int) -> Int {
        let d = (b - a + 4) % 4
        return min(d, 4 - d)
    }

    private static func normalizedOrientation(_ value: String) -> String {
        switch value {
        case "portrait_upside_down": return "portraitUpsideDown"
        case "landscape_left": return "landscapeLeft"
        case "landscape_right": return "landscapeRight"
        default: return value
        }
    }

    private func isLocked() -> ([String: JSONValue]?, JSONRPCError?) {
        (["locked": .bool(LockStateMonitor.shared().isLocked)], nil)
    }

    private func lock() -> ([String: JSONValue]?, JSONRPCError?) {
        let monitor = LockStateMonitor.shared()
        if monitor.isLocked { return (["message": .string("Screen locked")], nil) }
        guard CoreDeviceInput.shared.button(
            usagePage: Self.consumerPage, usage: Self.powerUsage, holdMs: 5
        ) else { return hidUnavailable() }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if monitor.isLocked { return (["message": .string("Screen locked")], nil) }
            usleep(100_000)
        }
        return (nil, JSONRPCError(code: -32000, message: "Lock failed: the device did not report a locked state.", data: nil))
    }

    private func unlock() -> ([String: JSONValue]?, JSONRPCError?) {
        let monitor = LockStateMonitor.shared()
        if !monitor.isLocked { return (["message": .string("Screen unlocked")], nil) }
        guard CoreDeviceInput.shared.button(
            usagePage: Self.consumerPage, usage: Self.powerUsage, holdMs: 5
        ) else { return hidUnavailable() }
        usleep(350_000)
        if monitor.isLocked {
            _ = CoreDeviceInput.shared.button(
                usagePage: Self.consumerPage, usage: Self.homeUsage, holdMs: 80
            )
            usleep(700_000)
        }
        if monitor.isLocked {
            _ = CoreDeviceInput.shared.button(
                usagePage: Self.consumerPage, usage: Self.homeUsage, holdMs: 80
            )
            usleep(700_000)
        }
        if !monitor.isLocked { return (["message": .string("Screen unlocked")], nil) }
        return (nil, JSONRPCError(
            code: -32000,
            message: "Unlock failed: the screen woke, but the passcode must be entered by hand.",
            data: ["outcome": .string("not_sent")]
        ))
    }

    private func power(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let duration = min(max(cmd.duration ?? 0.005, 0.005), 5)
        guard CoreDeviceInput.shared.button(
            usagePage: Self.consumerPage,
            usage: Self.powerUsage,
            holdMs: Int(duration * 1000)
        ) else { return hidUnavailable() }
        return ([
            "message": .string("Pressed the power button (CoreDevice)"),
            "duration": .double(duration),
            "locked": .bool(LockStateMonitor.shared().isLocked),
            "outcome": .string("sent"),
            "backend": .string("coredevice"),
        ], nil)
    }

    private func actionButton(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        guard CoreDeviceCapabilities.current().hasActionButton else {
            return (nil, JSONRPCError(
                code: -32601,
                message: "This iPhone has no Action Button.",
                data: ["outcome": .string("not_sent")]
            ))
        }
        let duration = min(max(cmd.duration ?? 0.5, 0.05), 5)
        guard CoreDeviceInput.shared.button(
            usagePage: Self.actionButtonPage,
            usage: Self.actionButtonUsage,
            holdMs: Int(duration * 1000)
        ) else { return hidUnavailable() }
        return ([
            "message": .string("Pressed the Action Button (CoreDevice)"),
            "duration": .double(duration),
            "outcome": .string("sent"),
            "backend": .string("coredevice"),
        ], nil)
    }

    private func volume(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        guard let direction = cmd.direction?.lowercased(), direction == "up" || direction == "down" else {
            return (nil, JSONRPCError(code: -32602, message: "volume needs direction 'up' or 'down'", data: nil))
        }
        let usage = direction == "up" ? Self.volumeUpUsage : Self.volumeDownUsage
        guard CoreDeviceInput.shared.button(
            usagePage: Self.consumerPage, usage: usage, holdMs: 30
        ) else { return hidUnavailable() }
        return ([
            "message": .string("Pressed volume \(direction) (CoreDevice)"),
            "direction": .string(direction),
            "outcome": .string("sent"),
            "backend": .string("coredevice"),
        ], nil)
    }

    /// The buttons on the phone's frame, by the names the control page's
    /// shell uses. Usages are the ones Device Hub's chrome declares.
    private static let hardwareButtons: [String: (page: UInt64, usage: UInt64)] = [
        "power": (consumerPage, powerUsage),
        "volume_up": (consumerPage, volumeUpUsage),
        "volume_down": (consumerPage, volumeDownUsage),
        "home": (consumerPage, homeUsage),
        "action": (actionButtonPage, actionButtonUsage),
        "brightness_up": (consumerPage, brightnessUpUsage),
        "brightness_down": (consumerPage, brightnessDownUsage),
    ]

    /// `button{button, phase}`: one frame button, pressed the way a finger
    /// does it. phase "down" and "up" follow a pointer on the page's shell,
    /// so a hold is as long as the person holds; "press" (the default) is a
    /// down, `duration` seconds, and an up.
    private func hardwareButton(_ params: [String: JSONValue]?) -> ([String: JSONValue]?, JSONRPCError?) {
        let name = (params?["button"]?.stringValue ?? params?["name"]?.stringValue ?? "")
            .lowercased().replacingOccurrences(of: "-", with: "_")
        if name == "mute" || name == "ring_silent" { return ringSwitch(params) }
        guard let button = Self.hardwareButtons[name] else {
            return (nil, JSONRPCError(
                code: -32602,
                message: "button needs button: power, volume_up, volume_down, action, home, mute, brightness_up or brightness_down",
                data: nil))
        }
        if name == "action", !CoreDeviceCapabilities.current().hasActionButton {
            return (nil, JSONRPCError(code: -32601, message: "This iPhone has no Action Button.",
                                      data: ["outcome": .string("not_sent")]))
        }
        let phase = (params?["phase"]?.stringValue ?? "press").lowercased()
        let input = CoreDeviceInput.shared
        var result: [String: JSONValue] = [
            "button": .string(name), "phase": .string(phase),
            "outcome": .string("sent"), "backend": .string("coredevice"),
        ]
        switch phase {
        case "down":
            guard input.buttonDown(usagePage: button.page, usage: button.usage) else { return hidUnavailable() }
        case "up":
            // Not held any more means the watchdog already let go: the
            // button is up either way, which is what was asked for.
            result["released"] = .bool(input.buttonUp(usagePage: button.page, usage: button.usage))
        case "press":
            let duration = min(max(params?["duration"]?.doubleValue ?? 0.03, 0.005), 5)
            guard input.button(usagePage: button.page, usage: button.usage,
                               holdMs: Int(duration * 1000)) else { return hidUnavailable() }
            result["duration"] = .double(duration)
        default:
            return (nil, JSONRPCError(code: -32602, message: "button phase must be down, up or press", data: nil))
        }
        return (result, nil)
    }

    /// `button{button:"mute"}`: the Ring/Silent switch (HID 0x0B / 0x2E). A
    /// switch stays where it is put, so "down" (Silent) and "up" (Ring) are
    /// each one event that is never registered as held, and the watchdog
    /// leaves them alone. "press" is a short down+up for the case where iOS
    /// treats the usage as a toggle. How iOS reads this from a synthetic
    /// source is unverified on hardware.
    private func ringSwitch(_ params: [String: JSONValue]?) -> ([String: JSONValue]?, JSONRPCError?) {
        let phase = (params?["phase"]?.stringValue ?? "press").lowercased()
        let input = CoreDeviceInput.shared
        let page = Self.actionButtonPage, usage = Self.ringSwitchUsage
        var result: [String: JSONValue] = [
            "button": .string("mute"), "phase": .string(phase),
            "outcome": .string("sent"), "backend": .string("coredevice"),
        ]
        switch phase {
        case "down":
            guard input.buttonEvent(usagePage: page, usage: usage, down: true) else { return hidUnavailable() }
        case "up":
            guard input.buttonEvent(usagePage: page, usage: usage, down: false) else { return hidUnavailable() }
        case "press":
            let duration = min(max(params?["duration"]?.doubleValue ?? 0.1, 0.005), 5)
            guard input.button(usagePage: page, usage: usage, holdMs: Int(duration * 1000)) else { return hidUnavailable() }
            result["duration"] = .double(duration)
        default:
            return (nil, JSONRPCError(code: -32602, message: "button phase must be down, up or press", data: nil))
        }
        return (result, nil)
    }

    /// `touch{phase, x, y}`: one finger, driven as the page's pointer moves
    /// (begin / move / end; cancel lifts it where it is). Points are screen
    /// points, like `tap`. Viewers' touch trails are not drawn: the CoreDevice
    /// `tap` does not report one either.
    private func liveTouch(_ params: [String: JSONValue]?) -> ([String: JSONValue]?, JSONRPCError?) {
        let phase = (params?["phase"]?.stringValue ?? "").lowercased()
        let input = CoreDeviceInput.shared
        let x = params?["x"]?.doubleValue
        let y = params?["y"]?.doubleValue
        // One touch keeps the frame it began in: a turn in the middle of a
        // drag must not move the rest of it to another space. `space:"display"`
        // (the page) never needs a conversion or a probe.
        let frame: InputFrame
        if phase == "begin" {
            frame = inputFrame(space: params?["space"]?.stringValue)
            touchFrameLock.lock(); touchFrame = frame; touchFrameLock.unlock()
        } else {
            touchFrameLock.lock(); let held = touchFrame; touchFrameLock.unlock()
            frame = held ?? inputFrame(space: params?["space"]?.stringValue)
        }
        let size = frame.interface
        func clamped(_ x: Double, _ y: Double) -> (Double, Double) {
            let c = (min(max(x, 1), Double(size.width) - 1), min(max(y, 1), Double(size.height) - 1))
            let d = frame.toDisplay(CGPoint(x: c.0, y: c.1))
            return (d.x, d.y)
        }
        let outcome: CoreDeviceInput.TouchResult
        switch phase {
        case "begin", "move":
            guard let x, let y else {
                return (nil, JSONRPCError(code: -32602, message: "touch \(phase) needs x and y", data: nil))
            }
            let (px, py) = clamped(x, y)
            outcome = phase == "begin"
                ? input.touchBegin(x: px, y: py, width: Double(frame.display.width), height: Double(frame.display.height))
                : input.touchMove(x: px, y: py)
        case "end":
            let point = x.flatMap { x in y.map { clamped(x, $0) } }
            outcome = input.touchEnd(x: point?.0, y: point?.1, nudge: true)
        case "cancel":
            outcome = input.touchEnd(x: nil, y: nil, nudge: false)
        default:
            return (nil, JSONRPCError(code: -32602, message: "touch phase must be begin, move, end or cancel", data: nil))
        }
        switch outcome {
        case .unavailable:
            return hidUnavailable()
        case .noTouch:
            // The watchdog (or a newer begin) already lifted it: nothing is
            // down, which is where the caller wanted it.
            return (["phase": .string(phase), "outcome": .string("ignored"),
                     "backend": .string("coredevice")], nil)
        case .sent:
            if phase == "end" { noteTouchEnd() }
            return (["phase": .string(phase), "outcome": .string("sent"),
                     "backend": .string("coredevice")], nil)
        }
    }

    private func systemScreenshot() -> ([String: JSONValue]?, JSONRPCError?) {
        // XCDeviceEvent is a device-level event, not a UI-test session; when
        // XCTest is linked in this build it is the same Snapshot key
        // the hardware shortcut sends and does not show the automation banner.
        if DeviceKeys.available() {
            do {
                try DeviceKeys.sendPage(0x0C, usage: 0x65, duration: 0.005)
                return ([
                    "invoked": .bool(true),
                    "acknowledged": .bool(true),
                    "saved_verified": .bool(false),
                    "gesture": .string("XCDeviceEvent snapshot"),
                    "hint": .string("Check Photos or the screenshot preview before saying it was saved."),
                    "backend": .string("coredevice"),
                ], nil)
            } catch {
                // Fall through to the HID chord below.
            }
        }
        guard CoreDeviceInput.shared.buttonChord([
            (usagePage: Self.consumerPage, usage: Self.powerUsage),
            (usagePage: Self.consumerPage, usage: Self.volumeUpUsage),
        ], holdMs: 60) else { return hidUnavailable() }
        return ([
            "invoked": .bool(true),
            "acknowledged": .bool(true),
            "saved_verified": .bool(false),
            "gesture": .string("power+volume_up"),
            "hint": .string("Check Photos or the screenshot preview before saying it was saved."),
            "backend": .string("coredevice"),
        ], nil)
    }

    private func keepAwake(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let action = (cmd.action ?? "").lowercased()
        let seconds = cmd.seconds ?? (action == "stop" ? 0 : 1800)
        var result: [String: JSONValue] = [:]
        keepAwakeQueue.sync {
            if seconds <= 0 {
                stopKeepAwakeLocked()
            } else {
                keepAwakeUntil = ProcessInfo.processInfo.systemUptime + min(max(seconds, 5), 3600)
                keepAwakeBeats = 0
                keepAwakeSkippedLocked = 0
                if keepAwakeTimer == nil {
                    let timer = DispatchSource.makeTimerSource(queue: keepAwakeQueue)
                    timer.schedule(deadline: .now() + 10, repeating: 10)
                    timer.setEventHandler { [weak self] in self?.keepAwakeBeat() }
                    timer.resume()
                    keepAwakeTimer = timer
                }
                keepAwakeBeat()
            }
            result = keepAwakeStateLocked()
        }
        return (result, nil)
    }

    private func keepAwakeBeat() {
        guard ProcessInfo.processInfo.systemUptime < keepAwakeUntil else {
            stopKeepAwakeLocked()
            return
        }
        if LockStateMonitor.shared().isLocked {
            keepAwakeSkippedLocked += 1
            return
        }
        if CoreDeviceInput.shared.key(usage: 0x68) {
            keepAwakeBeats += 1
        }
    }

    private func stopKeepAwakeLocked() {
        keepAwakeTimer?.cancel()
        keepAwakeTimer = nil
        keepAwakeUntil = 0
    }

    private func keepAwakeStateLocked() -> [String: JSONValue] {
        let remaining = max(0, keepAwakeUntil - ProcessInfo.processInfo.systemUptime)
        return [
            "active": .bool(remaining > 0),
            "remaining_ms": .int(Int(remaining * 1000)),
            "beats": .int(keepAwakeBeats),
            "skipped_locked": .int(keepAwakeSkippedLocked),
            "capability": .bool(true),
        ]
    }

    private func logs(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let count = max(1, min(cmd.maxElements ?? 80, 500))
        let all = LoopCtrlUITests.logBuffer.dump().split(separator: "\n").map(String.init)
        let tail: [String]
        if let needle = cmd.text, !needle.isEmpty {
            tail = Array(all.filter { $0.localizedCaseInsensitiveContains(needle) }.suffix(count))
        } else {
            tail = Array(all.suffix(count))
        }
        return ([
            "lines": .array(tail.map { .string($0) }),
            "count": .int(tail.count),
            "total": .int(all.count),
            "hint": .string("Most recent last. Pass text:\"<method>\" to filter."),
        ], nil)
    }

    private func reset() -> ([String: JSONValue]?, JSONRPCError?) {
        CoreDeviceAX.shared.close()
        CoreDeviceOrientation.shared.close()
        CoreDeviceScreenshot.shared.close()
        CoreDevicePasteboard.shared.close()
        CoreDeviceKeyboard.shared.close()
        keepAwakeQueue.sync { stopKeepAwakeLocked() }
        return ([
            "reset": .bool(true),
            "hint": .string("CoreDevice clients closed; the next action reconnects."),
        ], nil)
    }

    private func pressKey(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let name = (cmd.action ?? cmd.text ?? "").lowercased()
        let usage: UInt64?
        switch name {
        case "enter", "return": usage = 0x28
        case "delete", "backspace": usage = 0x2A
        case "escape", "esc": usage = 0x29
        case "tab": usage = 0x2B
        case "space": usage = 0x2C
        case "home": return pressHome()
        default: usage = nil
        }
        guard let usage, CoreDeviceInput.shared.key(usage: usage) else {
            return (nil, JSONRPCError(code: -32602, message: "key '\(name)' is not mapped in the CoreDevice engine", data: nil))
        }
        return (["message": .string("Pressed \(name) (CoreDevice)"), "backend": .string("coredevice")], nil)
    }

    private func command(_ usage: UInt64) -> Bool {
        if CoreDeviceKeyboard.shared.sendChord([0xE3, usage]) {
            return true
        }
        // Indigo fallback for images where Universal HID is unavailable.
        guard CoreDeviceInput.shared.keyDown(usage: 0xE3) else { return false }
        usleep(20_000)
        guard CoreDeviceInput.shared.keyDown(usage: usage) else {
            _ = CoreDeviceInput.shared.keyUp(usage: 0xE3)
            return false
        }
        usleep(20_000)
        _ = CoreDeviceInput.shared.keyUp(usage: usage)
        usleep(20_000)
        return CoreDeviceInput.shared.keyUp(usage: 0xE3)
    }

    private struct KeyStroke {
        let usage: UInt64
        let shift: Bool
    }

    private func sendKeyStroke(_ stroke: KeyStroke) -> Bool {
        guard stroke.shift else {
            return CoreDeviceInput.shared.keyDown(usage: stroke.usage)
                && CoreDeviceInput.shared.keyUp(usage: stroke.usage)
        }
        guard CoreDeviceInput.shared.keyDown(usage: 0xE1) else { return false }
        let pressed = CoreDeviceInput.shared.keyDown(usage: stroke.usage)
            && CoreDeviceInput.shared.keyUp(usage: stroke.usage)
        let released = CoreDeviceInput.shared.keyUp(usage: 0xE1)
        return pressed && released
    }

    private func deleteBackward(_ count: Int) -> Bool {
        for _ in 0..<count {
            guard CoreDeviceInput.shared.key(usage: 0x2A) else { return false }
            usleep(8_000)
        }
        return true
    }

    /// US keyboard strokes for plain ASCII. Non-ASCII (Chinese, emoji) falls
    /// back to the pasteboard path; HID key events avoid keyboard-specific
    /// handling of Command-V.
    private static func keyStrokes(for text: String) -> [KeyStroke]? {
        var out: [KeyStroke] = []
        for ch in text {
            guard let stroke = keyStroke(for: ch) else { return nil }
            out.append(stroke)
        }
        return out
    }

    private static func keyStroke(for ch: Character) -> KeyStroke? {
        guard let ascii = ch.asciiValue else { return nil }
        switch ascii {
        case 0x61...0x7A: return KeyStroke(usage: UInt64(ascii - 0x61) + 0x04, shift: false)
        case 0x41...0x5A: return KeyStroke(usage: UInt64(ascii - 0x41) + 0x04, shift: true)
        case 0x31...0x39: return KeyStroke(usage: UInt64(ascii - 0x31) + 0x1E, shift: false)
        case 0x30: return KeyStroke(usage: 0x27, shift: false)
        case 0x20: return KeyStroke(usage: 0x2C, shift: false)
        case 0x0A, 0x0D: return KeyStroke(usage: 0x28, shift: false)
        case 0x09: return KeyStroke(usage: 0x2B, shift: false)
        // Backspace as a keyboard sends it (BS or DEL): the page's Backspace
        // key arrives as "\b", possibly between ordinary characters.
        case 0x08, 0x7F: return KeyStroke(usage: 0x2A, shift: false)
        case 0x2D: return KeyStroke(usage: 0x2D, shift: false)
        case 0x3D: return KeyStroke(usage: 0x2E, shift: false)
        case 0x5B: return KeyStroke(usage: 0x2F, shift: false)
        case 0x5D: return KeyStroke(usage: 0x30, shift: false)
        case 0x5C: return KeyStroke(usage: 0x31, shift: false)
        case 0x3B: return KeyStroke(usage: 0x33, shift: false)
        case 0x27: return KeyStroke(usage: 0x34, shift: false)
        case 0x60: return KeyStroke(usage: 0x35, shift: false)
        case 0x2C: return KeyStroke(usage: 0x36, shift: false)
        case 0x2E: return KeyStroke(usage: 0x37, shift: false)
        case 0x2F: return KeyStroke(usage: 0x38, shift: false)
        case 0x21: return KeyStroke(usage: 0x1E, shift: true)
        case 0x40: return KeyStroke(usage: 0x1F, shift: true)
        case 0x23: return KeyStroke(usage: 0x20, shift: true)
        case 0x24: return KeyStroke(usage: 0x21, shift: true)
        case 0x25: return KeyStroke(usage: 0x22, shift: true)
        case 0x5E: return KeyStroke(usage: 0x23, shift: true)
        case 0x26: return KeyStroke(usage: 0x24, shift: true)
        case 0x2A: return KeyStroke(usage: 0x25, shift: true)
        case 0x28: return KeyStroke(usage: 0x26, shift: true)
        case 0x29: return KeyStroke(usage: 0x27, shift: true)
        case 0x5F: return KeyStroke(usage: 0x2D, shift: true)
        case 0x2B: return KeyStroke(usage: 0x2E, shift: true)
        case 0x7B: return KeyStroke(usage: 0x2F, shift: true)
        case 0x7D: return KeyStroke(usage: 0x30, shift: true)
        case 0x7C: return KeyStroke(usage: 0x31, shift: true)
        case 0x3A: return KeyStroke(usage: 0x33, shift: true)
        case 0x22: return KeyStroke(usage: 0x34, shift: true)
        case 0x7E: return KeyStroke(usage: 0x35, shift: true)
        case 0x3C: return KeyStroke(usage: 0x36, shift: true)
        case 0x3E: return KeyStroke(usage: 0x37, shift: true)
        case 0x3F: return KeyStroke(usage: 0x38, shift: true)
        default: return nil
        }
    }

    private func typeText(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let text = cmd.text ?? ""
        let clear = cmd.clear == true
        guard !text.isEmpty || clear else {
            return (nil, JSONRPCError(code: -32602, message: "type needs text (or clear:true)", data: nil))
        }
        if let x = cmd.x, let y = cmd.y {
            let tap = ActionCommand(method: "tap", params: ["x": .double(x), "y": .double(y)])
            if let error = self.tap(tap, long: false).1 { return (nil, error) }
            usleep(250_000)
        }
        let focused = waitForTextInput()
        if clear {
            // Hardware Command-A is not delivered reliably through every
            // keyboard input view (notably the search field with a third-party
            // keyboard). Backspace is a plain HID key and works there; extra
            // deletes on an empty field are harmless.
            guard deleteBackward(100) else { return hidUnavailable() }
        }
        if !text.isEmpty {
            if let strokes = Self.keyStrokes(for: text) {
                for stroke in strokes {
                    guard sendKeyStroke(stroke) else { return hidUnavailable() }
                    usleep(12_000)
                }
            } else {
                let previous = CoreDevicePasteboard.shared.get()
                guard CoreDevicePasteboard.shared.set(text) else {
                    return (nil, JSONRPCError(code: -32000,
                                              message: "CoreDevice pasteboard is unavailable: \(CoreDeviceInput.shared.status().reason ?? "unknown")",
                                              data: nil))
                }
                guard command(0x19) else { return hidUnavailable() } // Command-V
                usleep(350_000)
                if let previous, previous != text {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) {
                        _ = CoreDevicePasteboard.shared.set(previous)
                    }
                }
            }
        }
        if cmd.submit == true {
            guard CoreDeviceInput.shared.key(usage: 0x28) else { return hidUnavailable() } // Return
            usleep(120_000)
        }
        let nonASCII = text.unicodeScalars.contains { $0.value > 0x7F }
        var out: [String: JSONValue] = [
            "message": .string(clear ? "Cleared then typed \(text) (CoreDevice)" : "Typed \(text) (CoreDevice)"),
            "backend": .string("coredevice"),
            "verified": .bool(!nonASCII),
        ]
        if nonASCII {
            out["warning"] = .string("Non-ASCII text uses the CoreDevice pasteboard. Some third-party keyboards do not insert Command-V; check the field before relying on it.")
        } else if focused == false {
            out["verified"] = .bool(false)
            out["warning"] = .string("No focused text field or keyboard was found on screen after waiting; the text may not have been entered.")
        }
        return (out, nil)
    }

    /// A tap that focuses a field returns before the field has focus and the
    /// keyboard is up, and text sent into that gap is lost. When a finger
    /// lifted a moment ago, wait (bounded) until the tree shows a focused text
    /// entry or the keyboard's keys. Typing that follows typing, or a tap long
    /// ago, goes straight in. Returns whether an input was seen; nil when it
    /// was not waited for or the tree cannot be read.
    private func waitForTextInput() -> Bool? {
        touchEndLock.lock()
        let since = ProcessInfo.processInfo.systemUptime - lastTouchEnd
        touchEndLock.unlock()
        guard since < 1.5 else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 1.2
        while true {
            guard let walked = CoreDeviceAX.shared.walkDetailed(maxElements: 400, budget: 0.6,
                                                                retryRootOnly: false, settle: false) else {
                // No tree (a cellular-only link): a fixed pause covers a usual focus.
                usleep(useconds_t(max(0, 0.5 - since) * 1_000_000))
                return nil
            }
            if walked.elements.contains(where: { e in
                e.type == 19 || e.type == 20 || (e.focused && [15, 45, 49, 50, 52].contains(e.type))
            }) { return true }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            usleep(120_000)
        }
    }

    private func clearText(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let type = ActionCommand(method: "type", params: ["clear": .bool(true)])
        return typeText(type)
    }

    private func launchApp(_ cmd: ActionCommand, activate: Bool) -> ([String: JSONValue]?, JSONRPCError?) {
        // `name` (or `text`) works as the manual says: resolved here, so the
        // caller needs no resolve_app round trip first.
        var resolvedFrom: String?
        var bundleID = cmd.bundleId ?? ""
        if bundleID.isEmpty, let name = (cmd.button ?? cmd.text)?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            if let hit = resolveInstalledApp(name) {
                bundleID = hit
                resolvedFrom = name
            } else {
                return (nil, JSONRPCError(code: -32602,
                                          message: "No app named \"\(name)\" resolved; call resolve_app{text:\"\(name)\"} and pass bundle_id",
                                          data: ["outcome": .string("not_sent"), "retry_safe": .bool(true)]))
            }
        }
        guard !bundleID.isEmpty else {
            return (nil, JSONRPCError(code: -32602, message: "\(activate ? "activate_app" : "launch_app") needs bundle_id or name", data: nil))
        }
        // Launching our own bundle id with killExisting would SIGKILL the process
        // serving this call, and a cold launch comes up without its server, so
        // treat it as an activate (bring to front).
        let isSelf = bundleID == Bundle.main.bundleIdentifier
        guard CoreDeviceAppService.launch(bundleID: bundleID, killExisting: !activate && !isSelf) else {
            return (nil, JSONRPCError(code: -32000,
                                      message: "CoreDevice appservice could not \(activate ? "activate" : "launch") \(bundleID)",
                                      data: nil))
        }
        var out: [String: JSONValue] = [
            "message": .string("\(activate ? "Activated" : "Launched") \(bundleID) (CoreDevice)"),
            "bundle_id": .string(bundleID),
            "backend": .string("coredevice"),
        ]
        if let resolvedFrom { out["resolved"] = .string(resolvedFrom) }
        return (out, nil)
    }

    /// A display name to the bundle id of an app on this phone: the offline
    /// table and what earlier launches learned, installed apps first.
    private func resolveInstalledApp(_ name: String) -> String? {
        let terms = name.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for term in terms.isEmpty ? [name] : terms {
            // A Chinese name is looked up in the China store when nothing offline knows it.
            let country = term.unicodeScalars.contains { $0.value > 0x2E80 } ? "cn" : "us"
            guard let apps = resolveOne(term: term, country: country, limit: 5, storeOnly: false).0?["apps"]?.arrayValue else { continue }
            let objects = apps.compactMap { value -> [String: JSONValue]? in
                if case .object(let o) = value { return o }
                return nil
            }
            if let installed = objects.first(where: { $0["installed_here"]?.boolValue == true }),
               let id = installed["bundle_id"]?.stringValue { return id }
            if let first = objects.first?["bundle_id"]?.stringValue, !first.isEmpty { return first }
        }
        return nil
    }

    private func terminateApp(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        guard let bundleID = cmd.bundleId, !bundleID.isEmpty else {
            return (nil, JSONRPCError(code: -32602, message: "terminate_app needs bundle_id", data: nil))
        }
        let pid = CoreDeviceAppService.processID(forBundleID: bundleID)
            ?? UInt32(max(0, ForegroundApp.processID(forBundleID: bundleID)))
        guard pid > 0 else {
            return (["message": .string("\(bundleID) wasn't running")], nil)
        }
        guard CoreDeviceAppService.signal(pid: pid, signal: 9) else {
            return (nil, JSONRPCError(
                code: -32000,
                message: "CoreDevice appservice could not terminate \(bundleID) (pid \(pid))",
                data: nil
            ))
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        var current = CoreDeviceAppService.processID(forBundleID: bundleID)
            ?? UInt32(max(0, ForegroundApp.processID(forBundleID: bundleID)))
        while current == pid, ProcessInfo.processInfo.systemUptime < deadline {
            usleep(100_000)
            current = CoreDeviceAppService.processID(forBundleID: bundleID)
                ?? UInt32(max(0, ForegroundApp.processID(forBundleID: bundleID)))
        }
        if current == pid {
            return (nil, JSONRPCError(
                code: -32000,
                message: "terminate_app sent SIGKILL but \(bundleID) is still running (pid \(pid)).",
                data: nil
            ))
        }
        return (["message": .string("Terminated \(bundleID) (pid \(pid))")], nil)
    }

    private func listApps(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let includeSystem = cmd.elementType?.lowercased() == "all"
        var source = "coredevice"
        var entries: [(bundleID: String, name: String, lastOpened: Double?)] = []
        if let apps = CoreDeviceAppService.listApps(includeSystem: includeSystem), !apps.isEmpty {
            entries = apps.map { ($0.bundleID, $0.name, nil) }
        } else {
            let enumerated = ForegroundApp.installedAppsUserOnly(!includeSystem) ?? []
            if enumerated.isEmpty {
                source = "opened_history"
                entries = AppMemory.shared.openedApps().compactMap { entry in
                    guard let bundleID = entry["bundle_id"] as? String, !bundleID.isEmpty else { return nil }
                    return (
                        bundleID,
                        entry["name"] as? String ?? Self.builtInApp(bundleID)?["name"] ?? bundleID,
                        entry["last_opened"] as? Double
                    )
                }
            } else {
                source = "system"
                entries = enumerated.compactMap { entry in
                    guard let bundleID = entry["bundle_id"] as? String, !bundleID.isEmpty else { return nil }
                    return (bundleID, entry["name"] as? String ?? bundleID, nil)
                }
            }
        }
        let filter = cmd.text?.lowercased()
        var items: [JSONValue] = []
        for entry in entries {
            if let filter, !filter.isEmpty,
               !entry.name.lowercased().contains(filter),
               !entry.bundleID.lowercased().contains(filter) {
                continue
            }
            var item: [String: JSONValue] = [
                "bundle_id": .string(entry.bundleID),
                "name": .string(entry.name),
            ]
            if let lastOpened = entry.lastOpened {
                item["last_opened"] = .string(
                    ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: lastOpened))
                )
            }
            items.append(.object(item))
        }
        return ([
            "count": .int(items.count),
            "source": .string(source),
            "apps": .array(items),
            "hint": .string("An empty list is not proof an app is missing; resolve_app + launch_app is the reliable check."),
        ], nil)
    }

    private func resolveApp(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        guard let raw = cmd.text, !raw.isEmpty else {
            return (nil, JSONRPCError(code: -32602, message: "resolve_app needs text", data: nil))
        }
        let country = cmd.country ?? "us"
        let storeOnly = cmd.country != nil
        let limit = min(max(Int(cmd.distance ?? 5), 1), 25)
        let terms = raw.split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let unique = Array(Set(terms)).sorted()
        if unique.count > 1 {
            return resolveMany(Array(unique.prefix(6)), country: country, limit: limit, storeOnly: storeOnly)
        }
        return resolveOne(term: unique.first ?? raw, country: country, limit: limit, storeOnly: storeOnly)
    }

    private func resolveMany(_ terms: [String], country: String, limit: Int,
                             storeOnly: Bool) -> ([String: JSONValue]?, JSONRPCError?) {
        var results = [([String: JSONValue]?, JSONRPCError?)](repeating: (nil, nil), count: terms.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: terms.count) { index in
            let result = resolveOne(term: terms[index], country: country, limit: limit, storeOnly: storeOnly)
            lock.lock(); results[index] = result; lock.unlock()
        }
        var apps: [JSONValue] = []
        var seen = Set<String>()
        for (index, result) in results.enumerated() {
            guard let list = result.0?["apps"]?.arrayValue else { continue }
            for value in list {
                guard case .object(var object) = value,
                      let bundleID = object["bundle_id"]?.stringValue,
                      !bundleID.isEmpty, seen.insert(bundleID).inserted else { continue }
                object["matched_term"] = .string(terms[index])
                apps.append(.object(object))
            }
        }
        return ([
            "count": .int(apps.count),
            "terms": .array(terms.map { .string($0) }),
            "country": .string(country),
            "apps": .array(Array(apps.prefix(limit * 2))),
            "hint": .string("matched_term says which search found each app. launch_app confirms it is installed."),
        ], nil)
    }

    private func resolveOne(term: String, country: String, limit: Int,
                            storeOnly: Bool) -> ([String: JSONValue]?, JSONRPCError?) {
        var order: [String] = []
        var seen = Set<String>()
        for entry in AppMemory.shared.lookup(term) {
            if let bundleID = entry["bundle_id"] as? String, seen.insert(bundleID).inserted {
                order.append(bundleID)
            }
        }
        for entry in lookupBuiltInApps(term) {
            if let bundleID = entry["bundle_id"], seen.insert(bundleID).inserted {
                order.append(bundleID)
            }
        }
        var offline: [(verified: Bool, object: JSONValue)] = []
        for bundleID in order {
            let learned = AppMemory.shared.entry(for: bundleID)
            let builtIn = Self.builtInApp(bundleID)
            let verified = (learned?["installed"] as? Bool) == true
            let name = (learned?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? builtIn?["name"] ?? learned?["store_name"] as? String ?? ""
            var object: [String: JSONValue] = [
                "name": .string(name),
                "bundle_id": .string(bundleID),
                "source": .string(verified ? "opened_here" : (builtIn != nil ? "built-in" : "learned")),
            ]
            if let installed = learned?["installed"] as? Bool {
                object["installed_here"] = .bool(installed)
            }
            offline.append((verified, .object(object)))
        }
        offline = offline.filter { $0.verified } + offline.filter { !$0.verified }
        if !offline.isEmpty, !storeOnly {
            return ([
                "count": .int(min(offline.count, limit)),
                "term": .string(term),
                "source": .string("offline"),
                "apps": .array(Array(offline.prefix(limit).map(\.object))),
                "hint": .string("Offline matches map names to bundle IDs; launch_app proves the app is installed."),
            ], nil)
        }
        guard var components = URLComponents(string: "https://itunes.apple.com/search") else {
            return (nil, .serverError("Invalid App Store search URL"))
        }
        components.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "country", value: country),
            URLQueryItem(name: "entity", value: "software"),
            URLQueryItem(name: "limit", value: "\(limit)"),
        ]
        guard let url = components.url else {
            return (nil, .serverError("Invalid App Store search term"))
        }
        var payload: Data?
        var networkError: Error?
        let semaphore = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: url) { data, _, error in
            payload = data
            networkError = error
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + 10) != .success {
            task.cancel()
            return (nil, .serverError("App Store search timed out"))
        }
        if let networkError {
            return (nil, .serverError("App Store search failed: \(networkError.localizedDescription)"))
        }
        guard let payload,
              let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else {
            return (nil, .serverError("App Store search returned no parseable results"))
        }
        var apps: [JSONValue] = []
        for result in results {
            guard let bundleID = result["bundleId"] as? String,
                  let name = result["trackName"] as? String else { continue }
            AppMemory.shared.recordResolved(bundleId: bundleID, name: name, query: term, country: country)
            apps.append(.object([
                "name": .string(name),
                "bundle_id": .string(bundleID),
                "developer": .string(result["artistName"] as? String ?? ""),
                "category": .string(result["primaryGenreName"] as? String ?? ""),
                "rating": .double(result["averageUserRating"] as? Double ?? 0),
                "rating_count": .int(result["userRatingCount"] as? Int ?? 0),
                "price": .string(result["formattedPrice"] as? String ?? ""),
                "version": .string(result["version"] as? String ?? ""),
                "track_id": .int(result["trackId"] as? Int ?? 0),
            ]))
        }
        return ([
            "count": .int(apps.count),
            "term": .string(term),
            "country": .string(country),
            "source": .string("app_store"),
            "apps": .array(apps),
            "hint": .string("This is App Store identity, not proof the app is installed here; launch_app confirms it."),
        ], nil)
    }

    private func screenshot(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let wantPNG = (cmd.format ?? "jpeg").lowercased() == "png"
        guard let data = CoreDeviceScreenshot.shared.take(wantPNG ? .png : .jpeg) else {
            return (nil, JSONRPCError(code: -32000,
                                      message: "CoreDevice screencapture is unavailable: \(CoreDeviceScreenshot.shared.lastFailure ?? CoreDeviceInput.shared.status().reason ?? "unknown")",
                                      data: nil))
        }
        let image = UIImage(data: data)
        let pixelWidth = Double(image?.cgImage?.width ?? Int(image?.size.width ?? 0))
        let pixelHeight = Double(image?.cgImage?.height ?? Int(image?.size.height ?? 0))
        noteShape(pixelWidth: Int(pixelWidth), pixelHeight: Int(pixelHeight))
        // The picture is the interface: its shape is the orientation, its
        // points are the display's long and short side turned with it.
        let iface = interfaceState()
        let pointWidth = Double(iface.size.width)
        let pointHeight = Double(iface.size.height)
        let effectiveScale = pointWidth > 0 ? pixelWidth / pointWidth : Double(scale)
        return ([
            "format": .string(wantPNG ? "png" : "jpeg"),
            "encoding": .string("base64"),
            "data": .string(data.base64EncodedString()),
            "bytes": .double(Double(data.count)),
            "pixel_width": .double(pixelWidth),
            "pixel_height": .double(pixelHeight),
            "point_width": .double(pointWidth),
            "point_height": .double(pointHeight),
            "scale": .double(effectiveScale),
            "device_scale": .double(Double(scale)),
            "device_name": .string(UIDevice.current.name),
            "orientation": .string(iface.orientation),
            "device_orientation": .string(CoreDeviceOrientation.shared.known ?? "unknown"),
            "width": .double(pointWidth),
            "height": .double(pointHeight),
            "scope": .string("screen"),
            "backend": .string("coredevice"),
        ], nil)
    }

    private func clipboard(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        let action = (cmd.action ?? "get").lowercased()
        switch action {
        case "get":
            guard let text = CoreDevicePasteboard.shared.get() else {
                return (nil, JSONRPCError(code: -32000, message: "CoreDevice pasteboard is unavailable", data: nil))
            }
            return (["text": .string(text), "backend": .string("coredevice")], nil)
        case "set":
            guard let text = cmd.text else {
                return (nil, JSONRPCError(code: -32602, message: "clipboard set needs text", data: nil))
            }
            guard CoreDevicePasteboard.shared.set(text) else {
                return (nil, JSONRPCError(code: -32000, message: "CoreDevice pasteboard is unavailable", data: nil))
            }
            return (["message": .string("Clipboard set (CoreDevice)"), "backend": .string("coredevice")], nil)
        default:
            return (nil, JSONRPCError(code: -32602, message: "clipboard action is get or set", data: nil))
        }
    }

    private func openURL(_ cmd: ActionCommand) -> ([String: JSONValue]?, JSONRPCError?) {
        guard let raw = cmd.url ?? cmd.text, let url = URL(string: raw) else {
            return (nil, JSONRPCError(code: -32602, message: "open_url needs a valid url", data: nil))
        }
        if ForegroundApp.open(url) {
            return (["message": .string("Opened \(raw)"), "backend": .string("coredevice")], nil)
        }
        var opened = false
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:]) { ok in
                opened = ok
                done.signal()
            }
        }
        _ = done.wait(timeout: .now() + 3)
        guard opened else {
            return (nil, JSONRPCError(code: -32000, message: "Could not open \(raw)", data: nil))
        }
        return (["message": .string("Opened \(raw)"), "backend": .string("coredevice")], nil)
    }

    private func wait(_ cmd: ActionCommand, params: [String: JSONValue]?) -> ([String: JSONValue]?, JSONRPCError?) {
        guard let raw = cmd.text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            let duration = min(max(cmd.duration ?? 1.0, 0), 60)
            usleep(useconds_t(duration * 1_000_000))
            return (["message": .string("Waited \(duration)s")], nil)
        }
        let untilAbsent = params?["until"]?.stringValue?.lowercased() == "absent"
        let source = (params?["source"]?.stringValue ?? "any").lowercased()
        guard source == "any" || source == "tree" else {
            return (nil, JSONRPCError(code: -32602,
                                      message: "CoreDevice wait supports source 'any' or 'tree'; OCR is not available.",
                                      data: nil))
        }
        let timeout = min(max(params?["timeout"]?.doubleValue ?? 10, 0.5), 60)
        let needle = Self.squash(raw)
        let start = ProcessInfo.processInfo.systemUptime
        var rounds = 0
        var lastSeen: [String] = []
        while true {
            rounds += 1
            guard let texts = walkTexts() else { return axUnavailable() }
            lastSeen = texts
            let hit = texts.first { Self.squash($0).contains(needle) }
            let elapsed = ((ProcessInfo.processInfo.systemUptime - start) * 100).rounded() / 100
            if untilAbsent ? (hit == nil) : (hit != nil) {
                var out: [String: JSONValue] = [
                    "met": .bool(true),
                    "until": .string(untilAbsent ? "absent" : "present"),
                    "text": .string(raw),
                    "elapsed": .double(elapsed),
                    "rounds": .int(rounds),
                    "source": .string("tree"),
                    "message": .string(untilAbsent ? "'\(raw)' is no longer on screen." : "'\(raw)' is on screen."),
                ]
                if let hit { out["matched"] = .string(hit) }
                return (out, nil)
            }
            if ProcessInfo.processInfo.systemUptime - start >= timeout {
                let sample = lastSeen.prefix(12).map { "'\($0)'" }.joined(separator: ", ")
                return (nil, JSONRPCError(code: -32000,
                                          message: (untilAbsent ? "'\(raw)' was still on screen" : "'\(raw)' did not appear")
                                            + " within \(Int(timeout.rounded()))s (\(rounds) looks, source tree)."
                                            + (sample.isEmpty ? "" : " On screen at the last look: \(sample)."),
                                          data: ["met": .bool(false), "elapsed": .double(elapsed), "rounds": .int(rounds)]))
            }
            usleep(350_000)
        }
    }

    private func waitFor(_ cmd: ActionCommand, params: [String: JSONValue]?) -> ([String: JSONValue]?, JSONRPCError?) {
        let present = Self.stringArray(params?["present"])
        let absent = Self.stringArray(params?["absent"])
        let foreground = params?["foreground"]?.stringValue
        guard !present.isEmpty || !absent.isEmpty || foreground != nil else {
            return (nil, JSONRPCError(code: -32602,
                                      message: "CoreDevice wait_for needs present and/or absent text conditions.",
                                      data: nil))
        }
        let timeout = min(max(params?["timeout"]?.doubleValue ?? 10, 0.5), 60)
        let start = ProcessInfo.processInfo.systemUptime
        var rounds = 0
        var lastSeen: [String] = []
        while true {
            rounds += 1
            guard let texts = walkTexts() else { return axUnavailable() }
            lastSeen = texts
            let missing = present.filter { needle in
                !texts.contains { Self.squash($0).contains(Self.squash(needle)) }
            }
            let lingering = absent.filter { needle in
                texts.contains { Self.squash($0).contains(Self.squash(needle)) }
            }
            let currentForeground = currentBundleID()
            let foregroundOK = foreground == nil || currentForeground == foreground
            let elapsed = ((ProcessInfo.processInfo.systemUptime - start) * 100).rounded() / 100
            if missing.isEmpty, lingering.isEmpty, foregroundOK {
                return ([
                    "met": .bool(true),
                    "elapsed": .double(elapsed),
                    "rounds": .int(rounds),
                    "foreground": currentForeground.map { .string($0) } ?? .null,
                    "message": .string("All wait_for conditions hold."),
                ], nil)
            }
            if ProcessInfo.processInfo.systemUptime - start >= timeout {
                var why: [String] = []
                if !missing.isEmpty { why.append("still missing: " + missing.joined(separator: ", ")) }
                if !lingering.isEmpty { why.append("still on screen: " + lingering.joined(separator: ", ")) }
                if !foregroundOK {
                    why.append("foreground is \(currentForeground ?? "unknown"), wanted \(foreground ?? "")")
                }
                let sample = lastSeen.prefix(12).map { "'\($0)'" }.joined(separator: ", ")
                return (nil, JSONRPCError(code: -32000,
                                          message: "wait_for conditions not met within \(Int(timeout.rounded()))s "
                                            + "(\(rounds) looks) — " + why.joined(separator: "; ") + "."
                                            + (sample.isEmpty ? "" : " On screen at the last look: \(sample)."),
                                          data: ["met": .bool(false), "elapsed": .double(elapsed), "rounds": .int(rounds)]))
            }
            usleep(350_000)
        }
    }

    // MARK: - Helpers

    private func walkTexts(maxElements: Int = 1200, budget: TimeInterval = 1.5) -> [String]? {
        guard let elements = CoreDeviceAX.shared.walk(maxElements: maxElements, budget: budget) else {
            return nil
        }
        return elements.flatMap { element in
            [element.label, element.value].filter { !$0.isEmpty }
        }
    }

    private static func squash(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace }
    }

    private static func stringArray(_ value: JSONValue?) -> [String] {
        guard case .array(let items)? = value else { return [] }
        return items.compactMap {
            if case .string(let text) = $0 { return text }
            return nil
        }
    }

    /// Methods that need HID input.
    private static let inputMethods: Set<String> = [
        "tap", "double_tap", "long_press", "swipe", "drag", "gesture", "tap_element", "find_and_tap",
        "page", "page_down", "page_up", "scroll", "scroll_to_element", "scroll_to", "type", "clear_text", "key",
        "home", "app_switcher", "button", "hw_button", "touch", "volume", "power", "power_button",
    ]
    private var lastRedial = Date.distantPast

    /// A failed dial holds input back for a minute (`cooldown`), even when the
    /// tunnel is fine again a second later: an agent then saw every tap refused
    /// while the tree still answered. An input action dials once at most every
    /// 5 s instead of waiting. Not on cellular alone, where a new dial needs
    /// the off → connect → on sequence and cannot succeed here.
    private func redialIfCoolingDown() {
        let status = CoreDeviceInput.shared.status()
        guard status.state == "cooldown", !status.cellularBlocked, !status.cellularOnly,
              Date().timeIntervalSince(lastRedial) > 5 else { return }
        lastRedial = Date()
        let after = CoreDeviceInput.shared.dial()
        CoreDeviceInput.onDebug?("input action found the link cooling down — dialled now: \(after.state)")
    }

    private func hidUnavailable() -> ([String: JSONValue]?, JSONRPCError?) {
        let status = CoreDeviceInput.shared.status()
        if status.state == "blocked" {
            return (nil, JSONRPCError(code: -32000, message: CoreDeviceInput.blockedMessage,
                                      data: ["outcome": .string("not_sent"), "retry_safe": .bool(true),
                                             "code": .string("input_blocked_camera_or_microphone")]))
        }
        return (nil, JSONRPCError(code: -32000,
                           message: "CoreDevice HID is unavailable: \(status.reason ?? "unknown"). Nothing was sent; "
                               + (status.cellularBlocked || status.cellularOnly
                                  ? "on cellular alone the link needs Wi-Fi or the cellular sequence (coredevice docs)."
                                  : "retry once in a few seconds, or call coredevice{action:\"connect\"} first."),
                           data: ["outcome": .string("not_sent"), "retry_safe": .bool(true),
                                  "code": .string("hid_unavailable"), "state": .string(status.state)]))
    }

    private func axUnavailable() -> ([String: JSONValue]?, JSONRPCError?) {
        let reason = CoreDeviceAX.shared.lastFailure
            ?? CoreDeviceInput.shared.status().reason
            ?? "tunnel or AX service unavailable"
        return (nil, JSONRPCError(code: -32000, message: "CoreDevice AX unavailable: \(reason)", data: nil))
    }

    private func notImplemented(_ method: String) -> ([String: JSONValue]?, JSONRPCError?) {
        (nil, JSONRPCError(code: -32601,
                           message: "\(method) is not implemented in the CoreDevice engine yet. It stays XCTest-only in Compatibility mode.",
                           data: ["outcome": .string("not_sent")]))
    }

    private static let builtInApps: [[String: String]] = {
        let bundle = Bundle(for: CoreDeviceActionHandler.self)
        guard let url = bundle.url(forResource: "AppBundles", withExtension: "plist"),
              let data = try? Data(contentsOf: url),
              let root = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil
              ) as? [String: Any],
              let apps = root["apps"] as? [[String: String]] else {
            return []
        }
        return apps
    }()

    private static func builtInApp(_ bundleID: String) -> [String: String]? {
        builtInApps.first { $0["bundle_id"] == bundleID }
    }

    private func lookupBuiltInApps(_ term: String) -> [[String: String]] {
        let needle = term.lowercased()
        return Self.builtInApps.filter { app in
            (app["name"]?.lowercased().contains(needle) ?? false)
                || (app["query"]?.lowercased().contains(needle) ?? false)
                || app["bundle_id"]?.lowercased() == needle
        }
    }

    private func runSteps(_ params: [String: JSONValue]?) -> ([String: JSONValue]?, JSONRPCError?) {
        guard case .array(let rawSteps)? = params?["steps"], !rawSteps.isEmpty else {
            return (nil, JSONRPCError(code: -32602, message: "run_steps needs 1-20 steps", data: nil))
        }
        let steps = Array(rawSteps.prefix(20))
        let start = ProcessInfo.processInfo.systemUptime
        var results: [JSONValue] = []
        var failedStep: Int?
        var notSent: [JSONValue] = []

        func pending(from startIndex: Int) -> [JSONValue] {
            steps.dropFirst(startIndex).enumerated().map { offset, value in
                let method = value.objectValue?["method"]?.stringValue ?? "unknown"
                return .object([
                    "i": .int(startIndex + offset),
                    "method": .string(method),
                ])
            }
        }

        for (index, raw) in steps.enumerated() {
            guard case .object(let step) = raw,
                  let method = step["method"]?.stringValue else {
                failedStep = index
                notSent = pending(from: index)
                break
            }
            let stepParams = step["params"]?.objectValue
            let (result, error) = dispatch(method: method, params: stepParams)
            var record: [String: JSONValue] = [
                "i": .int(index),
                "method": .string(method),
                "ok": .bool(error == nil),
            ]
            if let result { record["result"] = .object(result) }
            if let error {
                record["error"] = .object([
                    "code": .int(error.code),
                    "message": .string(error.message),
                ])
                results.append(.object(record))
                failedStep = index
                notSent = pending(from: index + 1)
                break
            }
            if let expect = step["expect"]?.objectValue {
                if let present = expect["present"]?.stringValue {
                    let texts = walkTexts() ?? []
                    if !texts.contains(where: { Self.squash($0).contains(Self.squash(present)) }) {
                        record["ok"] = .bool(false)
                        record["expect"] = .string("missing: \(present)")
                        results.append(.object(record))
                        failedStep = index
                        break
                    }
                }
                if let absent = expect["absent"]?.stringValue {
                    let texts = walkTexts() ?? []
                    if texts.contains(where: { Self.squash($0).contains(Self.squash(absent)) }) {
                        record["ok"] = .bool(false)
                        record["expect"] = .string("still present: \(absent)")
                        results.append(.object(record))
                        failedStep = index
                        break
                    }
                }
                if let expected = expect["foreground"]?.stringValue,
                   currentBundleID() != expected {
                    record["ok"] = .bool(false)
                    record["expect"] = .string("foreground is not \(expected)")
                    results.append(.object(record))
                    failedStep = index
                    break
                }
            }
            results.append(.object(record))
        }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        var out: [String: JSONValue] = [
            "completed": .bool(failedStep == nil),
            "steps": .array(results),
            "not_sent": .array(notSent),
            "elapsed_ms": .int(elapsed),
        ]
        if let failedStep { out["failed_step"] = .int(failedStep) }
        return (out, nil)
    }

    /// The AX automation type as a name. 1 and 6 are the values this service
    /// reports for the app root and alerts; 9 and up follow XCUIElementType
    /// (XCUIElementTypes.h), which the values measured on a phone (Button 9,
    /// Key 20, PickerWheel 39, Icon 44, StaticText 48, Cell 75) match across
    /// the range. 2…8 are left out: the header's numbering there does not agree
    /// with what the service reports.
    private static let automationNames: [Int: String] = [
        1: "Application", 6: "Alert",
        9: "Button", 10: "RadioButton", 11: "RadioGroup", 12: "CheckBox",
        13: "DisclosureTriangle", 14: "PopUpButton", 15: "ComboBox", 16: "MenuButton",
        17: "ToolbarButton", 18: "Popover", 19: "Keyboard", 20: "Key",
        21: "NavigationBar", 22: "TabBar", 23: "TabGroup", 24: "Toolbar",
        25: "StatusBar", 26: "Table", 27: "TableRow", 28: "TableColumn",
        29: "Outline", 30: "OutlineRow", 31: "Browser", 32: "CollectionView",
        33: "Slider", 34: "PageIndicator", 35: "ProgressIndicator", 36: "ActivityIndicator",
        37: "SegmentedControl", 38: "Picker", 39: "PickerWheel", 40: "Switch",
        41: "Toggle", 42: "Link", 43: "Image", 44: "Icon",
        45: "SearchField", 46: "ScrollView", 47: "ScrollBar", 48: "StaticText",
        49: "TextField", 50: "SecureTextField", 51: "DatePicker", 52: "TextView",
        53: "Menu", 54: "MenuItem", 55: "MenuBar", 56: "MenuBarItem",
        57: "Map", 58: "WebView", 59: "IncrementArrow", 60: "DecrementArrow",
        61: "Timeline", 62: "RatingIndicator", 63: "ValueIndicator", 64: "SplitGroup",
        65: "Splitter", 66: "RelevanceIndicator", 67: "ColorWell", 68: "HelpTag",
        69: "Matte", 70: "DockItem", 71: "Ruler", 72: "RulerMarker",
        73: "Grid", 74: "LevelIndicator", 75: "Cell", 76: "LayoutArea",
        77: "LayoutItem", 78: "Handle", 79: "Stepper", 80: "Tab",
        81: "TouchBar", 82: "StatusItem",
    ]

    private func typeName(_ type: Int) -> String {
        Self.automationNames[type] ?? "Element"
    }
}
