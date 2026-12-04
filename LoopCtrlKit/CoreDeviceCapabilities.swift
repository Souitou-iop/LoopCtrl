import Foundation
import UIKit

/// What the CoreDevice engine can do on this phone right now.
///
/// Device Hub gates every control on a device capability instead of a version
/// check. LoopCtrl follows the same rule: the remote page gets this table in
/// `device_info.actions` and disables what the current engine cannot do.
struct CoreDeviceCapabilities {
    let status: CoreDeviceInput.Status
    let hasActionButton: Bool
    let supportsSiri: Bool
    let orientationControl: Bool
    let screenRecording: Bool
    let audioOutput: Bool
    let appList: Bool
    let processControl: Bool
    let lockState: Bool
    let screenshot: Bool
    let actions: [String: Bool]
    let reasons: [String: String]
    let tags: [String]
    let device: [String: JSONValue]

    static func current() -> CoreDeviceCapabilities {
        let status = CoreDeviceInput.shared.status()
        let ready = status.state != "unavailable"
        let hasActionButton = DeviceModel.hasActionButton
        let supportsSiri = DeviceModel.isPhone
        var actions: [String: Bool] = [
            "tap": ready,
            "double_tap": ready,
            "long_press": ready,
            "swipe": ready,
            "drag": ready,
            "gesture": ready,
            "home": ready,
            "app_switcher": ready,
            "notification_center": ready,
            "control_center": ready,
            "rotate": ready,
            "power": ready,
            "volume": ready,
            "action_button": ready && hasActionButton,
            "button": ready,
            "mute": ready && !hasActionButton,
            "brightness": ready,
            "touch": ready,
            "system_screenshot": ready,
            "lock": ready,
            "unlock": ready,
            "is_locked": true,
            "type": ready,
            "clear_text": ready,
            "launch_app": ready,
            "activate_app": ready,
            "terminate_app": ready,
            "resolve_app": true,
            "list_apps": true,
            "open_url": ready,
            "clipboard": ready,
            "screenshot": ready,
            "page_source": ready,
            "find_element": ready,
            "read_value": ready,
            "page": ready,
            "scroll": ready,
            "scroll_to_element": ready,
            "collect": ready,
            "screen_text": ready,
            "keep_awake": ready,
            "logs": true,
            "system_metrics": true,
            "wait": ready,
            "wait_for": ready,
            "run_steps": true,
            "system_broadcast": ready,
            "audio_stream": ready,
            "audio_capabilities": true,
            "phone_muted": ready,
        ]
        // The tree needs the AX service, which does not answer on a cellular-only
        // link (input and the display stream do). Clients read this before
        // calling instead of waiting out a failed call.
        let tree = CoreDeviceAX.shared.availability
        let treeReady = ready && tree.available
        for key in ["page_source", "find_element", "read_value", "scroll_to_element", "collect"] {
            actions[key] = treeReady
        }
        var reasons: [String: String] = [:]
        if ready, !tree.available {
            let why = tree.reason ?? "The accessibility tree is unavailable."
            for key in ["page_source", "find_element", "read_value", "scroll_to_element", "collect"] {
                reasons[key] = why
            }
        }
        if !ready {
            let why = status.reason ?? "CoreDevice is unavailable"
            for key in actions.keys where actions[key] == false {
                reasons[key] = why
            }
        }
        if !hasActionButton {
            reasons["action_button"] = "This iPhone has no Action Button."
        }
        if hasActionButton {
            reasons["mute"] = "This iPhone has an Action Button instead of a Ring/Silent switch."
        }

        var tags = [
            "envelope_v1", "stream_ticket", "control_engine", "coredevice",
            "coredevice_ax", "no_automation_overlay", "find_element_ref",
            "coredevice_type", "coredevice_launch_app", "coredevice_screenshot",
            "coredevice_clipboard", "coredevice_open_url",
            "clear_text", "open_url", "wait_for", "logs_history",
            "screenshot_jpeg", "reset", "nonui_lane", "system_metrics",
            "clipboard", "keep_awake", "system_screenshot", "action_observe",
            "quiet_window", "volume_buttons", "resolve_app", "page", "collect",
            "scroll_to_element", "read_value", "screen_text", "list_apps",
            "terminate_app", "double_tap", "run_steps", "app_switcher",
            "notification_center", "control_center", "rotate", "power",
            "action_button", "is_locked", "lock", "unlock", "button", "button_phases", "touch_stream", "input_space", "coredevice_link",
            "brightness_keys", "coredevice_tree", "system_broadcast",
            "audio_stream", "audio_capabilities",
        ]
        if !treeReady { tags.removeAll { $0 == "coredevice_tree" } }
        if !hasActionButton { tags.removeAll { $0 == "action_button" } }
        // Only the phones that have the switch say so: the page swaps the
        // Action Button rail item for the Ring/Silent one on this tag.
        if !hasActionButton { tags.append("ring_switch") }
        if !ready {
            let blocked: Set<String> = [
                "coredevice", "coredevice_ax", "no_automation_overlay",
                "coredevice_type", "coredevice_launch_app", "coredevice_screenshot",
                "coredevice_clipboard", "coredevice_open_url",
                "find_element_ref", "clear_text", "open_url", "wait_for",
                "system_metrics", "clipboard", "keep_awake", "system_screenshot",
                "volume_buttons", "page", "collect", "scroll_to_element",
                "read_value", "screen_text", "list_apps", "terminate_app",
                "double_tap", "run_steps", "app_switcher", "notification_center",
                "control_center", "rotate", "power", "action_button", "is_locked",
                "lock", "unlock", "button_phases", "touch_stream", "input_space", "brightness_keys",
                "system_broadcast", "audio_stream", "phone_muted",
            ]
            tags.removeAll { blocked.contains($0) }
        }

        let device: [String: JSONValue] = [
            "model_identifier": .string(DeviceModel.identifier),
            "has_action_button": .bool(hasActionButton),
            "has_ring_switch": .bool(!hasActionButton),
            "supports_siri": .bool(supportsSiri),
            "orientation_control": .bool(ready),
            "screen_recording": .bool(false),
            "audio_output": .bool(ready),
            "audio_stream": .bool(ready),
            "audioStream": .bool(ready),
            "audio_mode": .string("CoreDeviceSystemAudio"),
            "list_apps": .bool(true),
            "process_control": .bool(ready),
            "lock_state": .bool(true),
            "screenshot": .bool(ready),
            "tree": .bool(treeReady),
        ]

        return CoreDeviceCapabilities(
            status: status,
            hasActionButton: hasActionButton,
            supportsSiri: supportsSiri,
            orientationControl: ready,
            screenRecording: false,
            audioOutput: ready,
            appList: true,
            processControl: ready,
            lockState: true,
            screenshot: ready,
            actions: actions,
            reasons: reasons,
            tags: tags,
            device: device
        )
    }
}

private enum DeviceModel {
    static var identifier: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }

    static var isPhone: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
    }

    /// iPhone 15 Pro / Pro Max and every iPhone 16/17 model have an Action
    /// Button. Keep this conservative: an unknown model simply disables the
    /// button instead of sending a key that does nothing.
    static var hasActionButton: Bool {
        let parts = identifier.dropFirst("iPhone".count).split(separator: ",")
        guard parts.count == 2, let major = Int(parts[0]), let minor = Int(parts[1]) else {
            return false
        }
        if major >= 17 { return true }
        if major == 16 { return minor == 1 || minor == 2 }
        return false
    }
}
