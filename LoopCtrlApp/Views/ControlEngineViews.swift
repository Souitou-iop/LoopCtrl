import SwiftUI
import UIKit

/// Everything about how the phone is driven, in one place: which engine, what
/// the CoreDevice link is doing right now, and the way back when it is down.
/// Reached from the engine row on the home card and from Settings.
struct ControlEngineView: View {
    @ObservedObject var link: CoreDeviceLink
    @State private var stored = ControlEngine.stored
    @State private var confirmQuit = false

    /// A choice made after this process bootstrapped XCTest only takes effect
    /// in the next one.
    private var restartNeeded: Bool {
        guard let applied = ControlEngine.applied else { return false }
        switch stored {
        case .auto: return false
        case .coreDevice: return ControlEngine.supportsNoOverlay && applied != .coreDevice
        case .xctest: return applied != .xctest
        }
    }

    var body: some View {
        List {
            Section {
                option(.auto, title: L10n.ui(.engineAuto), detail: L10n.ui(.engineAutoDetail))
                option(.coreDevice, title: L10n.ui(.engineNoOverlay),
                       detail: ControlEngine.supportsNoOverlay
                           ? L10n.ui(.engineNoOverlayDetail) : L10n.ui(.engineUnavailableOld))
                    .disabled(!ControlEngine.supportsNoOverlay)
                option(.xctest, title: L10n.ui(.engineCompatibility), detail: L10n.ui(.engineCompatibilityDetail))
            } footer: {
                if restartNeeded {
                    Text(L10n.ui(.engineRestartNeeded)).foregroundColor(.orange)
                }
            }

            if restartNeeded {
                Section {
                    Button(role: .destructive) { confirmQuit = true } label: {
                        Label(L10n.ui(.quitToApply), systemImage: "power")
                    }
                }
            }

            if let snapshot = link.snapshot {
                linkSection(snapshot)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(L10n.ui(.controlEngineLabel))
        .navigationBarTitleDisplayMode(.inline)
        .animation(.default, value: link.snapshot)
        .animation(.default, value: restartNeeded)
        .onAppear { link.startPolling(every: 2) }
        .confirmationDialog(L10n.ui(.quitConfirm), isPresented: $confirmQuit, titleVisibility: .visible) {
            Button(L10n.ui(.quitToApply), role: .destructive) {
                loopctrlLog("Quit from the control engine screen to apply \(stored.rawValue)")
                exit(0)
            }
        }
    }

    private func option(_ engine: ControlEngine, title: String, detail: String) -> some View {
        Button {
            stored = engine
            ControlEngine.stored = engine
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundColor(.primary)
                    Text(detail).font(.footnote).foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                if stored == engine {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundColor(.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(stored == engine ? .isSelected : [])
    }

    @ViewBuilder private func linkSection(_ snapshot: CoreDeviceLink.Snapshot) -> some View {
        Section {
            HStack {
                Text(L10n.ui(.linkStatus))
                Spacer(minLength: 8)
                if link.connecting {
                    StateChip(text: L10n.ui(.linkConnecting), tone: .busy)
                } else {
                    StateChip(text: LinkText.state(snapshot), tone: LinkText.tone(snapshot))
                }
            }
            if !snapshot.connected, !snapshot.cellularBlocked, snapshot.reason?.hasPrefix("tunnel:") == true {
                NoticeLabel(text: L10n.ui(.linkTunnelOff))
            }
            if !snapshot.connected, let reason = snapshot.reason {
                Text(verbatim: reason)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            if !snapshot.connected, !snapshot.cellularBlocked, snapshot.state != "unavailable" {
                Button {
                    Task { await link.connect() }
                } label: {
                    Label(L10n.ui(.linkReconnect), systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(link.connecting)
            }
            // Only where it matters: no Wi-Fi, so a new session needs the
            // cellular sequence. Kept while connected too — that is when to
            // learn that this session can't simply be dialled again.
            if snapshot.cellularBlocked || (link.network.cellular && !link.network.wifi) {
                NavigationLink {
                    CellularLinkView(link: link)
                } label: {
                    Label(L10n.ui(.cellularLink), systemImage: "antenna.radiowaves.left.and.right")
                }
            }
        } header: {
            Text(L10n.ui(.linkSection))
        }
    }
}

/// How a link snapshot reads on a chip or a status row.
enum LinkText {
    static func state(_ s: CoreDeviceLink.Snapshot) -> String {
        if s.connected { return L10n.ui(.linkConnected) }
        if s.cellularBlocked { return L10n.ui(.linkCellularBlocked) }
        switch s.state {
        case "idle": return L10n.ui(.linkStandby)
        case "unavailable": return L10n.ui(.notPaired)
        default: return L10n.ui(.linkDisconnected)
        }
    }

    static func tone(_ s: CoreDeviceLink.Snapshot) -> StateChip.Tone {
        if s.connected { return .good }
        return s.state == "idle" ? .idle : .warning
    }
}

/// The way to a CoreDevice session on cellular data with no Wi-Fi.
///
/// iOS refuses a new dial of the loopback while cellular data is the network,
/// and keeps a session that is already up. So: loopback VPN on (first, while
/// there is still a network — Shadowrocket cannot start without one),
/// cellular off, connect, cellular on. The screen follows the steps by
/// itself — it watches the network and dials as soon as it can — and the
/// connect step is a Shortcuts action, so a shortcut can do all of it.
struct CellularLinkView: View {
    @ObservedObject var link: CoreDeviceLink
    @State private var showShortcutSetup = false

    static let shortcutName = "LoopCtrl Cellular"
    static let intentName = "Connect CoreDevice Link"

    private enum Step: Int { case vpn, off, connect, on, done }

    private var connected: Bool { link.snapshot?.connected == true }
    /// Nothing but cellular data: the situation the dial is refused in.
    private var cellularOnly: Bool { link.network.cellular && !link.network.wifi }

    private var step: Step {
        if connected { return link.network.cellular || link.network.wifi ? .done : .on }
        // Before the first network report nothing is known: wait at step
        // one rather than dial into a refusal.
        guard link.network.known else { return .vpn }
        if cellularOnly { return link.network.vpn ? .off : .vpn }
        return .connect
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 0) {
                    row(.vpn, L10n.ui(.cellStepVPN), "lock.shield")
                    Divider().padding(.leading, 54)
                    row(.off, L10n.ui(.cellStepOff), "antenna.radiowaves.left.and.right.slash")
                    Divider().padding(.leading, 54)
                    row(.connect, L10n.ui(.cellStepConnect), "cable.connector")
                    Divider().padding(.leading, 54)
                    row(.on, L10n.ui(.cellStepOn), "antenna.radiowaves.left.and.right")
                }
                .padding(.vertical, 4)
                .card()

                if step == .connect, !link.connecting, let failure = link.failure {
                    NoticeLabel(text: failure)
                }

                primaryButton

                Button {
                    runShortcut()
                } label: {
                    Label(L10n.ui(.cellShortcutRun), systemImage: "square.2.layers.3d")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button(L10n.ui(.cellShortcutHow)) { showShortcutSetup = true }
                    .font(.footnote)
            }
            .frame(maxWidth: 340)
            .padding()
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(L10n.ui(.cellularLink))
        .navigationBarTitleDisplayMode(.inline)
        .animation(.default, value: step)
        .animation(.default, value: link.connecting)
        .onAppear { link.startPolling(every: 2) }
        // Dial the moment the network allows it: when cellular data goes off
        // and whenever this screen opens in a state that can connect.
        .task(id: step) {
            guard step == .connect, !link.connecting else { return }
            await link.establish()
        }
        .sheet(isPresented: $showShortcutSetup) { ShortcutSetupSheet() }
    }

    private func row(_ which: Step, _ title: String, _ icon: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundColor(step == which ? .accentColor : .secondary)
                .frame(width: 26)
            Text(title)
                .foregroundColor(step.rawValue < which.rawValue ? .secondary : .primary)
            Spacer(minLength: 8)
            if step.rawValue > which.rawValue {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            } else if step == which, which == .connect, link.connecting {
                ProgressView()
            } else if step == which {
                Circle().fill(Color.accentColor).frame(width: 8, height: 8).padding(.trailing, 6)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var primaryButton: some View {
        switch step {
        case .vpn, .off, .on:
            Button {
                openSettings(cellular: step != .vpn)
            } label: {
                Label(L10n.ui(.cellOpenSettings), systemImage: "gear")
                    .font(.headline).frame(maxWidth: .infinity)
            }
            .primaryAction(.accentColor)
        case .connect:
            Button {
                Task { await link.establish() }
            } label: {
                Label(link.connecting ? L10n.ui(.linkConnecting) : L10n.ui(.linkReconnect),
                      systemImage: "arrow.triangle.2.circlepath")
                    .font(.headline).frame(maxWidth: .infinity)
            }
            .primaryAction(.accentColor)
            .disabled(link.connecting)
        case .done:
            Label(L10n.ui(.linkConnected), systemImage: "checkmark.circle.fill")
                .font(.headline)
                .foregroundColor(.green)
                .frame(maxWidth: .infinity, minHeight: 50)
        }
    }

    /// Straight to Settings (its first page has the VPN switch) or to
    /// Settings › Cellular, where the scheme is honoured. No fallback: the
    /// app's own Settings page has neither switch, and Control Center is
    /// always one swipe away.
    private func openSettings(cellular: Bool) {
        guard let url = URL(string: cellular ? "App-prefs:MOBILE_DATA_SETTINGS_ID" : "App-prefs:") else { return }
        UIApplication.shared.open(url)
    }

    private func runShortcut() {
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [URLQueryItem(name: "name", value: Self.shortcutName)]
        guard let url = components.url else { return }
        UIApplication.shared.open(url) { opened in
            if !opened { showShortcutSetup = true }
        }
    }
}

/// How to build the shortcut that does the whole sequence in one tap: four
/// actions, the third one is LoopCtrl's own.
private struct ShortcutSetupSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    CopyRow(title: L10n.ui(.cellShortcutName), systemImage: "character.cursor.ibeam",
                            value: CellularLinkView.shortcutName)
                }
                Section {
                    action(1, L10n.ui(.cellShortcutVPN), "lock.shield")
                    action(2, L10n.ui(.cellShortcutSetOff), "antenna.radiowaves.left.and.right.slash")
                    action(3, CellularLinkView.intentName, "cable.connector")
                    action(4, L10n.ui(.cellShortcutSetOn), "antenna.radiowaves.left.and.right")
                }
                Section {
                    Button {
                        if let url = URL(string: "shortcuts://create-shortcut") {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label(L10n.ui(.cellShortcutCreate), systemImage: "plus.square.on.square")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(L10n.ui(.cellShortcutHow))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(L10n.t(.doneButton)) { dismiss() }.fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func action(_ number: Int, _ title: String, _ icon: String) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: "\(number)")
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 18)
            Label(title, systemImage: icon)
        }
    }
}
