import Foundation
import UIKit

/// `system_broadcast {action: "start"|"stop"|"status"}`: start iOS screen
/// sharing for LoopCtrl's broadcast extension from a remote page or agent.
///
/// iOS starts a broadcast only from its own picker, and only after a tap on
/// the picker sheet's start button. The runner lives in the LoopCtrl process
/// and can drive the screen, so it does both: bring LoopCtrl to the front,
/// have the app press its hidden picker (`InProcessRunnerControl.pressBroadcastPicker`),
/// find the sheet's start button (accessibility tree first, OCR second) and
/// tap it, then go back to the app that was in front.
enum SystemBroadcastStarter {
    /// Labels of the picker sheet's start button across iOS versions and the
    /// languages the app ships.
    static let startLabels = ["开始共享", "開始共享", "开始直播", "開始直播", "Start Sharing", "Start Broadcast"]

    static var source: String {
        UserDefaults.standard.string(forKey: InProcessRunnerControl.sourceKey) ?? "capture"
    }

    typealias Dispatch = (String, [String: JSONValue]) -> ([String: JSONValue]?, JSONRPCError?)

    static func handle(_ params: [String: JSONValue]?,
                       foreground: () -> String?,
                       dispatch: (String, [String: JSONValue]) -> ([String: JSONValue]?, JSONRPCError?))
        -> ([String: JSONValue]?, JSONRPCError?) {
        let action = (params?["action"]?.stringValue ?? "status").lowercased()
        switch action {
        case "status":
            return (["running": .bool(source == "broadcast"), "source": .string(source)], nil)
        case "stop":
            guard source == "broadcast" else {
                return (["running": .bool(false), "message": .string("No system broadcast is running")], nil)
            }
            ScreenStream.shared.stopBroadcast()
            // The extension can only end with an error, so iOS puts up "the
            // broadcast stopped because…" — clear it, or it covers the phone
            // (and the next sharing sheet).
            let deadline = Date().addingTimeInterval(2.5)
            var cleared = false
            while !cleared && Date() < deadline {
                usleep(500_000)
                cleared = dismissStoppedAlert(dispatch: dispatch)
            }
            return (["running": .bool(false), "alert_dismissed": .bool(cleared),
                     "message": .string("System broadcast stopped")], nil)
        case "start":
            return start(foreground: foreground, dispatch: dispatch)
        default:
            return (nil, JSONRPCError(code: -32602, message: "system_broadcast action must be start, stop or status", data: nil))
        }
    }

    private static func start(foreground: () -> String?, dispatch: Dispatch)
        -> ([String: JSONValue]?, JSONRPCError?) {
        if source == "broadcast" {
            return (["running": .bool(true), "message": .string("System broadcast already running")], nil)
        }
        guard let own = Bundle.main.bundleIdentifier else {
            return (nil, JSONRPCError(code: -32000, message: "No bundle identifier", data: nil))
        }
        let previous = foreground()
        if previous != own {
            // The engine's own activation: XCTest's needs an automation
            // session the CoreDevice engine does not hold.
            _ = dispatch("activate_app", ["bundle_id": .string(own)])
            // The picker only presents from a foreground scene.
            waitUntil(4) { UIApplicationStateReader.isActive }
        }
        // A press that lands while the scene is still coming forward is
        // ignored by iOS (seen 1 in 4 from another app): press again while no
        // sheet has shown up.
        let started = Date()
        var pressedAt = Date.distantPast
        var tapped = false
        while !tapped && Date().timeIntervalSince(started) < 13 {
            if Date().timeIntervalSince(pressedAt) > 4 {
                pressedAt = Date()
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: InProcessRunnerControl.pressBroadcastPicker, object: nil)
                }
            }
            usleep(300_000)
            tapped = tapStartButton(dispatch: dispatch)
        }
        guard tapped else {
            return (nil, JSONRPCError(code: -32000,
                                      message: "The screen sharing sheet did not show a start button. Open LoopCtrl and tap its 系统录屏 row on the phone.",
                                      data: ["outcome": .string("not_started")]))
        }
        // iOS counts down 3-2-1 after the tap, then launches the extension,
        // which connects to the runner: ~7 s measured.
        waitUntil(12) { source == "broadcast" }
        let running = source == "broadcast"
        // Back to the app that was in front. SpringBoard is not trusted: its
        // status bar can make the lookup say so with an app in front, and
        // pressing Home then would throw the user out of that app.
        var returnedTo: String?
        if let previous, previous != own, previous != "com.apple.springboard" {
            _ = dispatch("activate_app", ["bundle_id": .string(previous)])
            returnedTo = previous
        }
        return ([
            "running": .bool(running),
            "returned_to": returnedTo.map(JSONValue.string) ?? .null,
            "message": .string(running ? "System broadcast started"
                                       : "Tapped start; the extension has not connected yet (check `system_broadcast {action:\"status\"}`)"),
        ], nil)
    }

    /// One look for the sheet's start button: the accessibility tree, then
    /// the screen's text.
    /// The sheet belongs to a system process, so the tree usually lacks it;
    /// OCR at the accurate level (the fast level reads no Chinese) finds it.
    private static func tapStartButton(dispatch: Dispatch) -> Bool {
        for label in startLabels {
            let (found, error) = dispatch("find_element", ["element_id": .string(label)])
            guard error == nil, let ref = found?["ref"]?.stringValue else { continue }
            let (_, tapError) = dispatch("tap", ["ref": .string(ref), "manual": .bool(true), "settle": .bool(false)])
            if tapError == nil { return true }
        }
        let (ocr, _) = dispatch("screen_text", [:])
        guard case .array(let items)? = ocr?["items"] else { return false }
        let seen = items.compactMap { item -> String? in
            if case .object(let o) = item { return o["label"]?.stringValue }
            return nil
        }
        if seen.contains(where: isStoppedAlertText) {
            _ = tapText(in: items, matching: dismissLabels, dispatch: dispatch)
            return false
        }
        ScreenStream.onLog?("system_broadcast: looking for the start button, OCR saw \(seen.prefix(12))")
        for case .object(let item) in items {
            guard let text = item["label"]?.stringValue,
                  startLabels.contains(where: { text.contains($0) }),
                  let x = item["center_x"]?.doubleValue, let y = item["center_y"]?.doubleValue else { continue }
            let (_, error) = dispatch("tap", ["x": .double(x), "y": .double(y), "manual": .bool(true), "settle": .bool(false)])
            return error == nil
        }
        return false
    }

    /// iOS's "LoopCtrl's broadcast stopped because: …" alert.
    static let dismissLabels = ["好", "OK"]
    private static func isStoppedAlertText(_ text: String) -> Bool {
        text.contains("直播已停止") || text.contains("廣播已停止") || text.localizedCaseInsensitiveContains("broadcast has stopped")
            || text.localizedCaseInsensitiveContains("stopped broadcasting")
    }

    /// Tap the alert's OK when it is up; true once it is gone or never was.
    private static func dismissStoppedAlert(dispatch: Dispatch) -> Bool {
        let (ocr, _) = dispatch("screen_text", [:])
        guard case .array(let items)? = ocr?["items"] else { return false }
        let texts = items.compactMap { item -> String? in
            if case .object(let o) = item { return o["label"]?.stringValue }
            return nil
        }
        guard texts.contains(where: isStoppedAlertText) else { return false }
        return tapText(in: items, matching: dismissLabels, dispatch: dispatch)
    }

    /// Tap the first OCR box whose whole text is one of `labels`.
    private static func tapText(in items: [JSONValue], matching labels: [String], dispatch: Dispatch) -> Bool {
        for case .object(let item) in items {
            guard let text = item["label"]?.stringValue?.trimmingCharacters(in: .whitespaces),
                  labels.contains(text),
                  let x = item["center_x"]?.doubleValue, let y = item["center_y"]?.doubleValue else { continue }
            return dispatch("tap", ["x": .double(x), "y": .double(y), "manual": .bool(true), "settle": .bool(false)]).1 == nil
        }
        return false
    }

    private static func waitUntil(_ seconds: Double, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() && Date() < deadline { usleep(150_000) }
    }
}

/// UIApplication's state, read from the main thread without blocking it for
/// long.
private enum UIApplicationStateReader {
    static var isActive: Bool {
        if Thread.isMainThread { return UIApplication.shared.applicationState == .active }
        var active = false
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            active = UIApplication.shared.applicationState == .active
            done.signal()
        }
        _ = done.wait(timeout: .now() + 0.5)
        return active
    }
}
