import AppIntents
import Foundation

/// "Connect CoreDevice Link" in Shortcuts: the middle step of the cellular
/// sequence (loopback VPN on → cellular data off → connect → cellular data on), so a shortcut
/// can do all three with one tap or from an automation. Starts the service
/// when it isn't running, then dials until a session is up.
///
/// Opens the app: starting the service bootstraps XCTest, which wants the
/// foreground, and the shortcut's next action runs on regardless.
@available(iOS 16.0, *)
struct ConnectCoreDeviceIntent: AppIntent {
    static var title: LocalizedStringResource = "Connect CoreDevice Link"
    static var description = IntentDescription(
        "Starts LoopCtrl's service if it isn't running and connects its CoreDevice link. On cellular data, run it between Set Cellular Data Off and Set Cellular Data On.")
    static var openAppWhenRun = true

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let link = CoreDeviceLink()
        guard await link.establish() else {
            throw Failure(message: link.failure ?? "The CoreDevice link did not come up.")
        }
        return .result()
    }
}
