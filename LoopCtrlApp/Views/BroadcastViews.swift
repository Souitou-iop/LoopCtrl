import ReplayKit
import SwiftUI
import UIKit

/// The system broadcast (docs/remote-control.md, "System broadcast"): the
/// row on the home card that starts and stops it, and the hidden picker both
/// it and the runner press. iOS starts a broadcast only from its own picker
/// button, so the app keeps one out of sight, limited to LoopCtrl's extension.
enum SystemBroadcast {
    /// What the stream draws from: "broadcast", "device" or "capture"
    /// (screenshots), as published by ScreenStream.
    static var source: String {
        UserDefaults.standard.string(forKey: InProcessRunnerControl.sourceKey) ?? "capture"
    }

    static var extensionID: String? {
        Bundle.main.bundleIdentifier.map { $0 + ".broadcast" }
    }

    /// Open the system sharing sheet (the same request the runner makes for
    /// `system_broadcast {action:"start"}`).
    static func press() {
        NotificationCenter.default.post(name: InProcessRunnerControl.pressBroadcastPicker, object: nil)
    }
}

/// Home card row: a button that starts the broadcast while idle, the state
/// while one runs (a tap then opens the sheet, where it can be stopped).
struct BroadcastRow: View {
    @State private var source = SystemBroadcast.source

    var body: some View {
        VStack(spacing: 0) {
            Divider().padding(.leading, 16)
            Button { SystemBroadcast.press() } label: {
                HStack {
                    if source == "broadcast" {
                        Text(L10n.ui(.broadcastToggle)).foregroundColor(.primary)
                        Spacer()
                        Label(L10n.ui(.broadcastRunning), systemImage: "record.circle")
                            .foregroundColor(.red)
                    } else {
                        Text(L10n.ui(.broadcastStart)).foregroundColor(.accentColor)
                        Spacer()
                        Image(systemName: "record.circle").foregroundColor(.accentColor)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        // The stream's own source, not UIScreen.isCaptured: that flag is also
        // true for CoreDevice and Device Hub captures, which are not this
        // broadcast.
        .onReceive(NotificationCenter.default.publisher(for: InProcessRunnerControl.stateChanged)) { _ in
            source = SystemBroadcast.source
        }
    }
}

/// The one hidden picker, kept in the root view so it exists whatever screen
/// is showing; it presses itself on `pressBroadcastPicker`.
struct BroadcastPickerHost: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        v.preferredExtension = SystemBroadcast.extensionID
        v.showsMicrophoneButton = false
        context.coordinator.observe(v)
        return v
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        private weak var picker: RPSystemBroadcastPickerView?
        private var token: NSObjectProtocol?

        func observe(_ picker: RPSystemBroadcastPickerView) {
            self.picker = picker
            token = NotificationCenter.default.addObserver(
                forName: InProcessRunnerControl.pressBroadcastPicker, object: nil, queue: .main) { [weak self] _ in
                self?.press()
            }
        }

        deinit { token.map(NotificationCenter.default.removeObserver) }

        /// The picker's button may sit deeper than its first level of
        /// subviews, depending on the iOS version; press the first one found.
        private func press() {
            guard let picker else { return }
            func button(in v: UIView) -> UIButton? {
                if let b = v as? UIButton { return b }
                for sub in v.subviews { if let b = button(in: sub) { return b } }
                return nil
            }
            button(in: picker)?.sendActions(for: .touchUpInside)
        }
    }
}
