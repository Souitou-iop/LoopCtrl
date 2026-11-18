import Foundation

/// Which engine serves UI automation.
///
/// - `auto`: try CoreDevice on iOS 27+ (no Automation Mode overlay), fall
///   back to XCTest when its local tunnel is not reachable.
/// - `coreDevice`: strict no-overlay; only on iOS 27+.
/// - `xctest`: the existing XCUITest runner, including its overlay.
///
/// The in-process runner can recheck auto while UI authorization is still
/// pending. Once UI automation is initialized, switching needs a fresh process.
enum ControlEngine: String, CaseIterable {
    case auto
    case coreDevice = "coredevice"
    case xctest

    static let defaultsKey = "controlEngine"
    static let environmentKey = "LOOPCTRL_CONTROL_ENGINE"

    static var stored: ControlEngine {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let value = ControlEngine(rawValue: raw) else { return .auto }
            return value
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    /// CoreDevice input/display/AX is an iOS 27+ path.
    static var coreDeviceSupported: Bool {
        if #available(iOS 27.0, *) { return true }
        return false
    }

    static var supportsNoOverlay: Bool {
        coreDeviceSupported
    }

    /// What this process actually bootstrapped with, when known.
    static var applied: ControlEngine? {
        guard let raw = ProcessInfo.processInfo.environment[environmentKey] else { return nil }
        return ControlEngine(rawValue: raw)
    }

    /// What this process should actually use.
    static func resolved() -> ControlEngine {
        switch stored {
        case .xctest:
            return .xctest
        case .coreDevice:
            return coreDeviceSupported ? .coreDevice : .xctest
        case .auto:
            return coreDeviceSupported ? .coreDevice : .xctest
        }
    }

    /// Resolve `auto` with a real tunnel probe before UI authorization.
    ///
    /// `resolved()` is the preferred mode used by the UI; this method is the
    /// safe choice for the process that is about to decide whether to start
    /// XCTest. A missing tunnel must not strand the app on a dead CoreDevice
    /// path, so auto falls back to the compatibility engine.
    static func resolvedForRunner() -> ControlEngine {
        switch stored {
        case .xctest:
            return .xctest
        case .coreDevice:
            return coreDeviceSupported ? .coreDevice : .xctest
        case .auto:
            guard supportsNoOverlay else { return .xctest }
            return CoreDeviceInput.shared.probeTunnel() ? .coreDevice : .xctest
        }
    }

    var isCoreDevice: Bool { self == .coreDevice }
}
