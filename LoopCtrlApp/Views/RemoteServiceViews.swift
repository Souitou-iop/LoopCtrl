import PhotosUI
import SwiftUI
import UIKit

// MARK: - Home card

/// 「远程服务」 on the home screen, under the address card: not connected,
/// connecting, connected (server, organisation, latency) or being operated,
/// with 断开 right there while someone is driving the phone.
struct RemoteServiceCard: View {
    @EnvironmentObject var store: RemoteServiceStore
    let onAdd: () -> Void

    var body: some View {
        Group {
            if let connection = store.primary {
                content(connection, store.machine(connection.id))
            } else {
                emptyState
            }
        }
        .card()
        .animation(.default, value: store.primary.map { store.machine($0.id) })
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                RemoteBadge(tint: .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.rs(.title)).font(.headline)
                    Text(L10n.rs(.subtitleEmpty))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            Button(action: onAdd) {
                Label(L10n.rs(.addConnection), systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .padding(16)
    }

    @ViewBuilder
    private func content(_ c: RemoteConnection, _ m: RemoteConnectionMachine) -> some View {
        switch m.phase {
        case .operated(let name, let since, _):
            // 断开 sits outside the link, so a tap on it never navigates.
            VStack(alignment: .leading, spacing: 14) {
                NavigationLink { RemoteServiceView() } label: {
                HStack(spacing: 12) {
                    RemoteBadge(tint: .orange, systemImage: "hand.tap.fill")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: L10n.rs(.operating), name))
                            .font(.headline)
                        Text(verbatim: "\(c.serverDisplay) · \(String(format: L10n.rs(.operatingSince), since.formatted(date: .omitted, time: .shortened)))")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(Color(.tertiaryLabel))
                }
                .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button(role: .destructive) {
                    store.disconnect(c.id)
                } label: {
                    Label(L10n.rs(.disconnect), systemImage: "xmark.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .primaryAction(.red)
            }
            .padding(16)
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.6), lineWidth: 1.5))
        default:
            NavigationLink { RemoteServiceView() } label: { row(c, m) }
                .buttonStyle(.plain)
        }
    }

    private func row(_ c: RemoteConnection, _ m: RemoteConnectionMachine) -> some View {
        HStack(spacing: 12) {
            RemoteBadge(tint: tint(m))
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.rs(.title))
                    .font(.caption.weight(.medium))
                    .foregroundColor(.secondary)
                Text(verbatim: c.serverDisplay)
                    .font(.headline)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: subtitle(c, m))
                    .font(.subheadline)
                    .foregroundColor(isFailed(m) ? .orange : .secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            status(m)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func status(_ m: RemoteConnectionMachine) -> some View {
        switch m.phase {
        case .connected:
            Circle().fill(Color.green).frame(width: 10, height: 10)
        case .enrolling, .connecting, .reconnecting:
            ProgressView()
        default:
            EmptyView()
        }
    }

    private func subtitle(_ c: RemoteConnection, _ m: RemoteConnectionMachine) -> String {
        switch m.phase {
        case .connected:
            // Latency here, not beside the domain, so the domain keeps its width.
            return m.latencyMS.map { "\(c.organization) · \(String(format: L10n.rs(.latency), $0))" } ?? c.organization
        case .enrolling, .connecting: return L10n.rs(.connecting)
        case .reconnecting(let attempt, _): return String(format: L10n.rs(.reconnecting), attempt)
        case .failed(let error): return RemoteServiceText.error(error)
        case .idle: return "\(c.organization) · \(L10n.rs(.disconnectedState))"
        case .operated: return c.organization
        }
    }

    private func isFailed(_ m: RemoteConnectionMachine) -> Bool {
        if case .failed = m.phase { return true }
        return false
    }

    private func tint(_ m: RemoteConnectionMachine) -> Color {
        switch m.phase {
        case .connected, .operated: return .green
        case .failed: return .orange
        case .idle: return .secondary
        default: return .accentColor
        }
    }
}

/// The round server badge used by the card and lists.
struct RemoteBadge: View {
    var tint: Color = .accentColor
    var systemImage = "server.rack"
    var size: CGFloat = 40

    var body: some View {
        Image(systemName: systemImage)
            .font(.body.weight(.medium))
            .foregroundColor(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.12), in: Circle())
    }
}

// MARK: - Add connection

/// 「添加连接」: paste, scan, pick from Photos or type in; then the
/// confirmation screen.
struct AddConnectionSheet: View {
    @EnvironmentObject var store: RemoteServiceStore
    @Environment(\.dismiss) private var dismiss
    /// An invite that arrived as a link: go straight to its confirmation.
    var initialInvite: RemoteInvite?

    @State private var confirming: RemoteInvite?
    @State private var showConfirm = false
    @State private var error: String?
    @State private var showScanner = false
    @State private var photoItem: PhotosPickerItem?
    @State private var manualOpen = false
    @State private var manualServer = ""
    @State private var manualCode = ""
    @State private var manualAccessID = ""
    @State private var manualAccessSecret = ""
    @State private var scenario = MockRemoteServiceClient.Scenario.success

    var body: some View {
        NavigationStack {
            List {
                Section {
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in accept(strings.first ?? "") }
                    }
                    .labelStyle(.titleAndIcon)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } header: {
                    Text(L10n.rs(.pasteInvite))
                } footer: {
                    Text(L10n.rs(.pasteFooter))
                }

                Section {
                    Button {
                        error = nil
                        showScanner = true
                    } label: {
                        OptionRow(title: L10n.rs(.scanQR), detail: L10n.rs(.scanQRDetail), systemImage: "qrcode.viewfinder")
                    }
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        OptionRow(title: L10n.rs(.pickPhoto), detail: L10n.rs(.pickPhotoDetail), systemImage: "photo.on.rectangle")
                    }
                }

                Section {
                    DisclosureGroup(isExpanded: $manualOpen) {
                        TextField(L10n.rs(.serverAddress), text: $manualServer, prompt: Text(verbatim: "relay.example.com"))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField(L10n.rs(.connectionCode), text: $manualCode, prompt: Text(verbatim: "7K3M-9QX2"))
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced))
                        TextField(L10n.rs(.accessClientID), text: $manualAccessID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.footnote, design: .monospaced))
                        SecureField(L10n.rs(.accessClientSecret), text: $manualAccessSecret)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.footnote, design: .monospaced))
                        Button(L10n.rs(.continueButton)) { acceptManual() }
                            .disabled(manualServer.isEmpty || manualCode.isEmpty)
                    } label: {
                        OptionRow(title: L10n.rs(.manualEntry), detail: nil, systemImage: "keyboard")
                    }
                } footer: {
                    if manualOpen { Text(L10n.rs(.manualFooter)) }
                }

                if let error {
                    Section { NoticeLabel(text: error) }
                }

                if store.mock != nil {
                    Section {
                        Button(L10n.rs(.demoWithOperators)) { accept(Self.demoLink) }
                        Button(L10n.rs(.demoTextForm)) { accept(Self.demoText) }
                        Picker(L10n.rs(.mockScenario), selection: $scenario) {
                            ForEach(MockRemoteServiceClient.Scenario.allCases) { s in
                                Text(RemoteServiceText.scenario(s)).tag(s)
                            }
                        }
                    } header: {
                        Text(L10n.rs(.demoSection))
                    } footer: {
                        Text(L10n.rs(.mockFooter))
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(L10n.rs(.addTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.rs(.cancel)) { dismiss() }
                }
            }
            .navigationDestination(isPresented: $showConfirm) {
                if let confirming {
                    InviteConfirmView(invite: confirming) { dismiss() }
                }
            }
            .sheet(isPresented: $showScanner) {
                ScannerSheet { payload in
                    showScanner = false
                    accept(payload)
                }
            }
            .onChange(of: photoItem) { item in
                guard let item else { return }
                Task { await decodePhoto(item) }
            }
            .onChange(of: scenario) { store.mock?.scenario = $0 }
            .onAppear {
                if let mock = store.mock { scenario = mock.scenario }
                if let initialInvite, confirming == nil {
                    confirming = initialInvite
                    showConfirm = true
                }
            }
        }
    }

    private func accept(_ text: String) {
        switch store.parse(text) {
        case .success(let invite):
            error = nil
            confirming = invite
            showConfirm = true
        case .failure(let e):
            error = RemoteServiceText.parse(e)
        }
    }

    private func acceptManual() {
        do {
            let invite = try RemoteInvite.manual(server: manualServer, code: manualCode,
                                                 accessClientID: manualAccessID, accessClientSecret: manualAccessSecret,
                                                 allowInsecureLoopback: RemoteServiceStore.allowInsecureLoopback)
            error = nil
            confirming = invite
            showConfirm = true
        } catch let e as RemoteInvite.ParseError {
            error = RemoteServiceText.parse(e)
        } catch {}
    }

    private func decodePhoto(_ item: PhotosPickerItem) async {
        defer { photoItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self) else { return }
        let payloads = await QRImageDecoder.payloads(in: data)
        // The first one that is an invite; else say what the first was.
        if let invite = payloads.lazy.compactMap({ try? store.parse($0).get() }).first {
            error = nil
            confirming = invite
            showConfirm = true
        } else if let first = payloads.first {
            accept(first)
        } else {
            error = L10n.rs(.noQRInPhoto)
        }
    }

    /// A pinned, operator-carrying invite for the demo relay (mock only).
    static var demoLink: String {
        let exp = Int(Date().addingTimeInterval(10 * 60).timeIntervalSince1970)
        return "loopctrl://connect?v=1&server=relay.example.com&code=7K3M-9QX2"
            + "&op=\(MockRemoteServiceClient.demoOperator.keyID)"
            + "&pin=\(RemoteInvite.base64url(MockRemoteServiceClient.demoSPKI))&exp=\(exp)"
    }

    static let demoText = "LoopCtrl 连接邀请 · 服务器 relay.example.com · 连接码 7K3M-9QX2 · 10 分钟内有效"
}

private struct OptionRow: View {
    let title: String
    let detail: String?
    let systemImage: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.medium))
                .foregroundColor(.accentColor)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundColor(.primary)
                if let detail {
                    Text(detail).font(.caption).foregroundColor(.secondary)
                }
            }
        }
    }
}

private struct ScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onScan: (String) -> Void
    @State private var delivered = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                QRCodeScannerView { payload in
                    guard !delivered else { return }
                    delivered = true
                    onScan(payload)
                }
                .ignoresSafeArea()
                if QRCodeScannerView.isAvailable {
                    Text(L10n.rs(.scanHint))
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 40)
                }
            }
            .navigationTitle(L10n.rs(.scanQR))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.rs(.cancel)) { dismiss() }
                }
            }
        }
    }
}

// MARK: - Confirmation

/// The key screen: who this phone is about to trust. The server domain comes
/// from the invite, never from the server; the organisation is the server's
/// word and says so; operators are checked against the invite's fingerprints
/// and a mismatch refuses to connect.
struct InviteConfirmView: View {
    @EnvironmentObject var store: RemoteServiceStore
    @EnvironmentObject var admin: RunnerAdmin
    @Environment(\.dismiss) private var dismiss
    let invite: RemoteInvite
    let onFinished: () -> Void
    /// Lets the floating glass buttons morph into each other (iOS 26).
    @Namespace private var glassNamespace

    private enum Stage: Equatable {
        case loading
        case failed(RemoteServiceError)
        case ready(RemoteServerInfo, OperatorCheck)
        case enrolling(String?, RemoteServerInfo, OperatorCheck)
        case enrollFailed(RemoteServiceError, RemoteServerInfo, OperatorCheck)
        case done(RemoteServerInfo, OperatorCheck)
    }

    @State private var stage = Stage.loading

    var body: some View {
        ScrollViewReader { proxy in
        List {
            serverSection
            switch stage {
            case .loading:
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(L10n.rs(.checking)).foregroundColor(.secondary)
                    }
                }
            case .failed(let error):
                Section {
                    NoticeLabel(text: RemoteServiceText.error(error))
                    Button(L10n.rs(.retry)) { Task { await load() } }
                }
            // One branch for every stage that has the server's answer: a
            // different branch would be new views to SwiftUI, so the sections
            // would be rebuilt and the list would jump on each stage change.
            case .ready(let info, let check), .enrollFailed(_, let info, let check),
                 .enrolling(_, let info, let check), .done(let info, let check):
                details(info, check)
                if case .enrollFailed(let error, _, _) = stage {
                    Section { NoticeLabel(text: RemoteServiceText.error(error)) }
                }
                if progressScrollKey > 0 {
                    progressSection(enrollingID)
                }
            }
        }
        // 连接 adds the steps below the fold: bring the last one into view
        // (a Section id only scrolls to the section's top).
        // Once, when 连接 adds the steps, after the section has been laid out
        // (scrolling while it is still being inserted stops short).
        .onChange(of: progressScrollKey) { key in
            guard key == 1 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                withAnimation(Self.stageAnimation) { proxy.scrollTo(EnrollmentStep.preApprove, anchor: .center) }
            }
        }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(L10n.rs(.confirmTitle))
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) { buttons }
        // The buttons float as glass over the list; iOS 26's bottom scroll
        // edge effect would lay an opaque band behind them instead.
        .bottomScrollEdgeEffectHidden()
        // The enrolment steps advance in the store, outside setStage.
        .animation(Self.stageAnimation, value: store.machines)
        .task { if stage == .loading { await load() } }
    }

    private func load() async {
        setStage(.loading)
        do {
            let (info, check) = try await store.preview(invite)
            setStage(.ready(info, check))
        } catch {
            setStage(.failed(error as? RemoteServiceError ?? .serverUnreachable))
        }
    }

    // MARK: Sections

    private var serverSection: some View {
        Section {
            VStack(spacing: 10) {
                Image(systemName: lockSymbol)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundColor(invite.isHTTPS ? .green : .orange)
                Text(verbatim: invite.serverDisplay)
                    .font(.title.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .textSelection(.enabled)
                Text(lockText)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Text(verbatim: codeLine)
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
    }

    private var lockSymbol: String {
        if !invite.isHTTPS { return "lock.open.fill" }
        return invite.spkiPin != nil ? "lock.shield.fill" : "lock.fill"
    }

    private var lockText: String {
        if !invite.isHTTPS { return L10n.rs(.insecureDebug) }
        return invite.spkiPin != nil ? L10n.rs(.pinnedLock) : L10n.rs(.httpsLock)
    }

    private var codeLine: String {
        var at = invite.expiresAt
        switch stage {
        case .ready(let info, _), .enrolling(_, let info, _), .enrollFailed(_, let info, _), .done(let info, _):
            at = info.codeExpiresAt ?? at
        case .loading, .failed:
            break
        }
        guard let at else { return invite.displayCode }
        let f = RelativeDateTimeFormatter()
        f.locale = RemoteServiceText.locale
        let expires = f.localizedString(for: at, relativeTo: Date())
        return String(format: L10n.rs(.codeExpires), invite.displayCode, expires)
    }

    @ViewBuilder
    private func details(_ info: RemoteServerInfo, _ check: OperatorCheck) -> some View {
        if case .mismatch = check {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label(L10n.rs(.mismatchTitle), systemImage: "xmark.octagon.fill")
                        .font(.headline)
                        .foregroundColor(.red)
                    Text(L10n.rs(.mismatchBody))
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }
            Section {
                ForEach(info.operators) { op in
                    OperatorRow(op: op, state: invite.operatorKeyIDs.contains(op.keyID) ? .matched : .mismatched)
                }
            } header: {
                Text(L10n.rs(.operatorsSection))
            }
        } else {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: info.organization).font(.headline)
                    Text(L10n.rs(.providedByServer)).font(.caption).foregroundColor(.secondary)
                }
                .padding(.vertical, 2)
            } header: {
                Text(L10n.rs(.organization))
            }

            Section {
                ForEach(check.operators) { op in
                    OperatorRow(op: op, state: check.preApproved.isEmpty ? .unverified : .matched)
                }
            } header: {
                Text(L10n.rs(.operatorsSection))
            } footer: {
                if case .unverified = check {
                    Label(L10n.rs(.checkFingerprintFooter), systemImage: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                }
            }

            Section {
                ForEach(info.capabilities, id: \.self) { raw in
                    if let cap = RemoteServiceText.capability(raw) {
                        Label(cap.0, systemImage: cap.1)
                    }
                }
            } header: {
                Text(L10n.rs(.capabilitiesSection))
            } footer: {
                Label(check.preApproved.isEmpty ? L10n.rs(.relayPromiseUnverified) : L10n.rs(.relayPromise),
                      systemImage: "lock.rectangle.stack")
                    .font(.footnote)
                    .padding(.top, 6)
            }
        }
    }

    private func progressSection(_ id: String?) -> some View {
        let phase = id.map { store.machine($0).phase }
        return Section {
            ForEach(EnrollmentStep.allCases, id: \.self) { step in
                StepRow(title: Self.stepTitle(step), state: stepState(step, phase))
            }
        }
    }

    private var enrollingID: String? {
        if case .enrolling(let id, _, _) = stage { return id }
        return nil
    }

    /// 0 before 连接, 1 while connecting, 2 when connected.
    private var progressScrollKey: Int {
        switch stage {
        case .enrolling: return 1
        case .done: return 2
        default: return 0
        }
    }

    private enum StepState { case waiting, running, done, failed }

    private func stepState(_ step: EnrollmentStep, _ phase: RemoteConnectionMachine.Phase?) -> StepState {
        if case .done = stage { return .done }
        switch phase {
        case .enrolling(let current):
            return step.rawValue < current.rawValue ? .done : step == current ? .running : .waiting
        case .connected, .operated, .connecting:
            return .done
        case .failed:
            return .failed
        default:
            return step == .createKey ? .running : .waiting
        }
    }

    private static func stepTitle(_ step: EnrollmentStep) -> String {
        switch step {
        case .createKey: return L10n.rs(.stepCreateKey)
        case .redeemCode: return L10n.rs(.stepRedeem)
        case .openRelay: return L10n.rs(.stepOpenRelay)
        case .preApprove: return L10n.rs(.stepPreApprove)
        }
    }

    private struct StepRow: View {
        let title: String
        let state: StepState

        var body: some View {
            HStack(spacing: 12) {
                Group {
                    switch state {
                    case .waiting: Image(systemName: "circle").foregroundColor(Color(.tertiaryLabel))
                    case .running: ProgressView()
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    case .failed: Image(systemName: "xmark.circle.fill").foregroundColor(.red)
                    }
                }
                .id(state)
                .transition(.scale(scale: 0.4).combined(with: .opacity))
                .frame(width: 22)
                Text(title).foregroundColor(state == .waiting ? .secondary : .primary)
            }
        }
    }

    // MARK: Buttons

    static let stageAnimation = Animation.spring(response: 0.42, dampingFraction: 0.82)

    /// Every stage change animates: sections slide in, the buttons morph.
    private func setStage(_ next: Stage) {
        if case .done = next {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else if case .enrollFailed = next {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
        withAnimation(Self.stageAnimation) { stage = next }
    }

    /// What the one prominent button says now. It stays the same view
    /// through 连接 → 正在连接 → 已连接, so it resizes and recolours smoothly
    /// instead of being swapped for another button.
    private struct Primary: Equatable {
        enum Kind: Equatable { case connect, connecting, done }
        let kind: Kind
        var title: String {
            switch kind {
            case .connect: return L10n.rs(.connect)
            case .connecting: return L10n.rs(.connecting)
            case .done: return L10n.rs(.connectedDone)
            }
        }
        var symbol: String { kind == .done ? "checkmark" : "link" }
        var tint: Color { kind == .done ? .green : .accentColor }
    }

    private var primary: Primary? {
        switch stage {
        case .ready(_, let check), .enrollFailed(_, _, let check):
            if case .mismatch = check { return nil }
            return Primary(kind: .connect)
        case .enrolling: return Primary(kind: .connecting)
        case .done: return Primary(kind: .done)
        case .loading, .failed: return nil
        }
    }

    private var showsCancel: Bool {
        switch stage {
        case .enrolling, .done: return false
        default: return true
        }
    }

    /// Floating, right-aligned capsules over the list (Liquid Glass on iOS 26,
    /// where neighbouring glass shapes also merge and split as they change).
    private var buttons: some View {
        FloatingGlassGroup {
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                if showsCancel {
                    FloatingCapsuleButton(prominent: false, tint: .primary, glassID: "cancel",
                                          namespace: glassNamespace, role: .cancel) {
                        onFinished()
                    } label: {
                        Text(L10n.rs(.cancel))
                    }
                }
                if let primary {
                    FloatingCapsuleButton(prominent: true, tint: primary.tint, glassID: "primary",
                                          namespace: glassNamespace) {
                        primaryTapped()
                    } label: {
                        HStack(spacing: 8) {
                            if primary.kind == .connecting {
                                ProgressView()
                                    .tint(.white)
                                    .transition(.scale(scale: 0.3).combined(with: .opacity))
                            } else {
                                Image(systemName: primary.symbol)
                                    .id(primary.symbol)
                                    .transition(.scale(scale: 0.3).combined(with: .opacity))
                            }
                            Text(primary.title)
                                .id(primary.title)
                                .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                                        removal: .move(edge: .top).combined(with: .opacity)))
                        }
                        .fontWeight(.semibold)
                        .clipped()
                    }
                    // Not .disabled while connecting: that would grey it out.
                    .allowsHitTesting(primary.kind != .connecting)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .animation(Self.stageAnimation, value: primary)
        .animation(Self.stageAnimation, value: showsCancel)
    }

    private func primaryTapped() {
        switch stage {
        case .ready(_, let check), .enrollFailed(_, _, let check):
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            Task { await enroll(check) }
        case .done:
            onFinished()
        default:
            break
        }
    }

    private func enroll(_ check: OperatorCheck) async {
        switch stage {
        case .ready(let info, _), .enrollFailed(_, let info, _): await run(info, check)
        default: break
        }
    }

    private func run(_ info: RemoteServerInfo, _ check: OperatorCheck) async {
        setStage(.enrolling(nil, info, check))
        // Poll the store for the new connection's id so the steps can follow it.
        let before = Set(store.machines.keys)
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                if let id = store.machines.keys.first(where: { !before.contains($0) }),
                   case .enrolling(nil, _, _) = stage {
                    setStage(.enrolling(id, info, check))
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        defer { watcher.cancel() }
        do {
            let id = try await store.enroll(invite, check: check, admin: admin)
            setStage(.enrolling(id, info, check))
            try? await Task.sleep(nanoseconds: 300_000_000)
            setStage(.done(info, check))
        } catch {
            setStage(.enrollFailed(error as? RemoteServiceError ?? .serverUnreachable, info, check))
        }
    }
}

/// An operator: name, the full key in groups, and how it compares with the invite.
struct OperatorRow: View {
    enum State { case matched, unverified, mismatched, preApproved, pending, asksFirst }
    let op: RemoteOperator
    let state: State

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "person.crop.circle")
                    .foregroundColor(.secondary)
                Text(verbatim: op.name).font(.body.weight(.semibold))
                Spacer(minLength: 8)
                badge
            }
            Text(verbatim: PairRequestText.groupedFingerprint(op.fingerprint))
                .font(.system(.title3, design: .monospaced).weight(.semibold))
            Text(verbatim: op.groupedKeyID)
                .font(.system(.caption2, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var badge: some View {
        switch state {
        case .matched: StateChip(text: "✓ " + L10n.rs(.matchesInvite), tone: .good)
        case .unverified: StateChip(text: L10n.rs(.checkFingerprint), tone: .warning)
        case .mismatched: StateChip(text: L10n.rs(.mismatchTitle), tone: .bad)
        case .preApproved: StateChip(text: L10n.rs(.preApproved), tone: .good)
        case .pending: StateChip(text: L10n.rs(.preApprovalPending), tone: .warning)
        case .asksFirst: StateChip(text: L10n.rs(.notPreApproved), tone: .idle)
        }
    }
}

// MARK: - Settings › 远程服务

/// The connection list (one active in v1), adding one, and — with the mock
/// relay — buttons that drive every state.
struct RemoteServiceView: View {
    @EnvironmentObject var store: RemoteServiceStore
    @EnvironmentObject var admin: RunnerAdmin
    @State private var showAdd = false
    @State private var mockToast: String?
    /// Batch mode: rows get selection circles and a bottom bar of actions.
    @State private var editMode = EditMode.inactive
    @State private var selection = Set<String>()
    /// Connections waiting for the 解除绑定 confirmation (one from a swipe,
    /// several from batch mode).
    @State private var pendingUnbind: [String] = []

    private var selecting: Bool { editMode.isEditing }
    private var activeIDs: [String] { store.connections.filter { store.machine($0.id).isActive }.map(\.id) }

    var body: some View {
        List(selection: $selection) {
            Section {
                ForEach(store.connections) { c in
                    NavigationLink {
                        RemoteConnectionDetailView(connectionID: c.id)
                    } label: {
                        ConnectionRow(connection: c, machine: store.machine(c.id))
                    }
                    .tag(c.id)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        swipeButtons(c)
                    }
                }
                if !selecting {
                    Button {
                        showAdd = true
                    } label: {
                        Label(L10n.rs(.addConnection), systemImage: "plus.circle")
                    }
                }
            } header: {
                Text(L10n.rs(.connectionsSection))
            } footer: {
                Text(L10n.rs(.subtitleEmpty))
                    .onLongPressGesture(minimumDuration: 2) { toggleHiddenMock() }
            }

            if !selecting {
                if let mock = store.mock {
                    MockControls(mock: mock)
                }
                if let mockToast {
                    Section { Text(mockToast).foregroundColor(.secondary) }
                }
            }
        }
        .listStyle(.insetGrouped)
        .environment(\.editMode, $editMode)
        .animation(.default, value: selecting)
        .animation(.default, value: store.connections.map(\.id))
        .navigationTitle(selecting && !selection.isEmpty
                         ? String(format: L10n.rs(.selectedCount), selection.count) : L10n.rs(.title))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        // An alert, centred: a confirmation dialog would pop over from the
        // whole list and point at whichever row happens to be under it.
        .alert(unbindTitle, isPresented: Binding(
            get: { !pendingUnbind.isEmpty }, set: { if !$0 { pendingUnbind = [] } })) {
            Button(L10n.rs(.unbind), role: .destructive) { unbind(pendingUnbind) }
            Button(L10n.rs(.cancel), role: .cancel) {}
        } message: {
            Text(unbindMessage)
        }
        .onChange(of: store.connections.map(\.id)) { ids in
            selection.formIntersection(ids)
            if ids.isEmpty { editMode = .inactive }
        }
        .sheet(isPresented: $showAdd) {
            AddConnectionSheet()
        }
    }

    // MARK: Swipe

    /// Like Mail and Notes: the destructive action outermost.
    @ViewBuilder private func swipeButtons(_ c: RemoteConnection) -> some View {
        Button {
            pendingUnbind = [c.id]
        } label: {
            Label(L10n.rs(.unbind), systemImage: "trash.fill")
        }
        .tint(.red)
        if store.machine(c.id).isActive {
            Button {
                withAnimation { store.disconnect(c.id) }
            } label: {
                Label(L10n.rs(.disconnect), systemImage: "pause.fill")
            }
            .tint(.orange)
        } else {
            Button {
                withAnimation { store.connect(c.id) }
            } label: {
                Label(L10n.rs(.connect), systemImage: "play.fill")
            }
            .tint(.green)
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            if selecting {
                Button(L10n.rs(.done)) { endSelecting() }
                    .fontWeight(.semibold)
            } else {
                Menu {
                    Button {
                        withAnimation { editMode = .active }
                    } label: {
                        Label(L10n.rs(.selectConnections), systemImage: "checkmark.circle")
                    }
                    Divider()
                    Button {
                        withAnimation { activeIDs.forEach(store.disconnect) }
                    } label: {
                        Label(L10n.rs(.disconnectAll), systemImage: "pause.circle")
                    }
                    .disabled(activeIDs.isEmpty)
                    Button(role: .destructive) {
                        pendingUnbind = store.connections.map(\.id)
                    } label: {
                        Label(L10n.rs(.unbindAll), systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel(L10n.rs(.more))
                .disabled(store.connections.isEmpty)
            }
        }
        ToolbarItemGroup(placement: .bottomBar) {
            if selecting {
                let allSelected = selection.count == store.connections.count
                Button(allSelected ? L10n.rs(.deselectAll) : L10n.rs(.selectAll)) {
                    selection = allSelected ? [] : Set(store.connections.map(\.id))
                }
                Spacer()
                Button(L10n.rs(.disconnect)) {
                    withAnimation { selection.filter { store.machine($0).isActive }.forEach(store.disconnect) }
                }
                .disabled(!selection.contains { store.machine($0).isActive })
                Button(L10n.rs(.unbind), role: .destructive) {
                    pendingUnbind = store.connections.map(\.id).filter(selection.contains)
                }
                .tint(.red)
                .disabled(selection.isEmpty)
            }
        }
    }

    private func endSelecting() {
        withAnimation {
            editMode = .inactive
            selection.removeAll()
        }
    }

    // MARK: Unbind

    private var unbindTitle: String {
        pendingUnbind.count > 1 ? String(format: L10n.rs(.unbindManyConfirm), pendingUnbind.count)
                                : L10n.rs(.unbindConfirm)
    }

    private var unbindMessage: String {
        if pendingUnbind.count == 1, let c = store.connections.first(where: { $0.id == pendingUnbind[0] }) {
            return String(format: L10n.rs(.unbindBody), c.serverDisplay)
        }
        return L10n.rs(.unbindManyBody)
    }

    private func unbind(_ ids: [String]) {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        withAnimation { store.unbind(ids, admin: admin) }
        selection.subtract(ids)
        if selecting && store.connections.isEmpty { endSelecting() }
    }

    /// The hidden switch for the mock relay. Takes effect on the next launch
    /// (the store picks its client once).
    private func toggleHiddenMock() {
        let d = UserDefaults.standard
        let on = !d.bool(forKey: MockRemoteServiceClient.enabledKey)
        d.set(on, forKey: MockRemoteServiceClient.enabledKey)
        mockToast = on ? L10n.rs(.mockEnabled) : L10n.rs(.mockDisabled)
    }
}

private struct ConnectionRow: View {
    let connection: RemoteConnection
    let machine: RemoteConnectionMachine

    var body: some View {
        HStack(spacing: 12) {
            RemoteBadge(tint: tone == .good ? .green : .secondary, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: connection.serverDisplay)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .truncationMode(.middle)
                Text(verbatim: connection.organization).font(.caption).foregroundColor(.secondary)
            }
            Spacer(minLength: 8)
            // The domain shrinks or truncates first; the state stays readable,
            // also when selection circles take room in batch mode.
            StateChip(text: RemoteServiceView.phaseText(machine), tone: tone)
                .fixedSize()
        }
    }

    private var tone: StateChip.Tone { RemoteServiceView.phaseTone(machine) }
}

extension RemoteServiceView {
    static func phaseText(_ m: RemoteConnectionMachine) -> String {
        switch m.phase {
        case .idle: return L10n.rs(.disconnectedState)
        case .enrolling, .connecting: return L10n.rs(.connecting)
        case .reconnecting(let attempt, _): return String(format: L10n.rs(.reconnecting), attempt)
        case .connected: return m.latencyMS.map { String(format: L10n.rs(.latency), $0) } ?? L10n.rs(.connectedDone)
        case .operated(let name, _, _): return String(format: L10n.rs(.operating), name)
        case .failed: return L10n.rs(.failedState)
        }
    }

    static func phaseTone(_ m: RemoteConnectionMachine) -> StateChip.Tone {
        switch m.phase {
        case .idle: return .idle
        case .enrolling, .connecting, .reconnecting: return .busy
        case .connected: return .good
        case .operated: return .warning
        case .failed: return .bad
        }
    }
}

private struct MockControls: View {
    @EnvironmentObject var store: RemoteServiceStore
    let mock: MockRemoteServiceClient
    @State private var scenario = MockRemoteServiceClient.Scenario.success

    private var active: RemoteConnection? { store.connections.first { store.machine($0.id).isActive } }

    var body: some View {
        Section {
            Picker(L10n.rs(.mockScenario), selection: $scenario) {
                ForEach(MockRemoteServiceClient.Scenario.allCases) { s in
                    Text(RemoteServiceText.scenario(s)).tag(s)
                }
            }
            if let active {
                let operatorName = active.operators.first?.name ?? MockRemoteServiceClient.demoOperator.name
                Button(L10n.rs(.simulateOperator)) {
                    mock.simulateOperatorStarted(connectionID: active.id, name: operatorName)
                }
                Button(L10n.rs(.simulateOperatorEnd)) { mock.simulateOperatorEnded(connectionID: active.id) }
                Button(L10n.rs(.simulateDrop)) { mock.simulateDrop(connectionID: active.id) }
                Button(L10n.rs(.simulateServerClose), role: .destructive) {
                    mock.simulateServerClosed(connectionID: active.id)
                }
            }
        } header: {
            Text(L10n.rs(.mockSection))
        } footer: {
            Text(L10n.rs(.mockFooter))
        }
        .onAppear { scenario = mock.scenario }
        .onChange(of: scenario) { mock.scenario = $0 }
    }
}

/// One connection: who, since when, which operators, the log, and the two
/// ways out (断开 keeps the key, 解除绑定 deletes it).
struct RemoteConnectionDetailView: View {
    @EnvironmentObject var store: RemoteServiceStore
    @EnvironmentObject var admin: RunnerAdmin
    @Environment(\.dismiss) private var dismiss
    let connectionID: String
    @State private var confirmUnbind = false
    @State private var currentSPKI: Data?
    @State private var loadingSPKI = false
    @State private var syncing = false

    var body: some View {
        if let c = store.connections.first(where: { $0.id == connectionID }) {
            list(c, store.machine(c.id))
        } else {
            Color.clear.onAppear { dismiss() }
        }
    }

    private func list(_ c: RemoteConnection, _ m: RemoteConnectionMachine) -> some View {
        List {
            Section {
                HStack {
                    Text(L10n.rs(.title))
                    Spacer()
                    StateChip(text: RemoteServiceView.phaseText(m), tone: RemoteServiceView.phaseTone(m))
                }
                if case .failed(let error) = m.phase {
                    NoticeLabel(text: RemoteServiceText.error(error))
                }
                HStack(spacing: 12) {
                    DetailTitle(title: L10n.rs(.server),
                                systemImage: c.serverURL.scheme == "https" ? "lock.fill" : "lock.open")
                    Spacer(minLength: 8)
                    Text(verbatim: c.serverDisplay).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                }
                VStack(alignment: .leading, spacing: 2) {
                    DetailValueRow(title: L10n.rs(.organization), systemImage: "building.2", value: c.organization)
                    Text(L10n.rs(.providedByServer)).font(.caption2).foregroundColor(.secondary)
                        .padding(.leading, DetailRow.indent)
                }
                if let page = c.controlPageURL {
                    ControlPageRow(url: page)
                }
                DetailCopyRow(title: L10n.rs(.deviceID), systemImage: "iphone", value: c.deviceID)
                if let since = m.connectedSince {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        DetailValueRow(title: L10n.rs(.connectedFor), systemImage: "clock",
                                       value: Self.duration(context.date.timeIntervalSince(since)))
                    }
                }
                DetailValueRow(title: L10n.rs(.reconnects24h), systemImage: "arrow.triangle.2.circlepath",
                               value: "\(m.reconnectCount(now: Date()))")
            }

            Section {
                ForEach(c.operators) { op in
                    OperatorRow(op: op, state: operatorState(op, c))
                }
                if !c.preApprovalSynced {
                    Button {
                        Task {
                            syncing = true
                            await store.syncPreApprovals(c.id, admin: admin)
                            syncing = false
                        }
                    } label: {
                        HStack { Text(L10n.rs(.syncNow)); if syncing { Spacer(); ProgressView() } }
                    }
                    .disabled(syncing)
                }
            } header: {
                Text(L10n.rs(.operators))
            } footer: {
                if !c.preApprovalSynced { Text(L10n.rs(.preApprovalPendingFooter)) }
            }

            Section {
                if m.isActive {
                    Button(role: .destructive) { store.disconnect(c.id) } label: {
                        Label(L10n.rs(.disconnect), systemImage: "pause.circle")
                    }
                } else {
                    Button { store.connect(c.id) } label: {
                        Label(L10n.rs(.connect), systemImage: "play.circle")
                    }
                }
                Button(role: .destructive) { confirmUnbind = true } label: {
                    Label(L10n.rs(.unbind), systemImage: "trash")
                }
            } footer: {
                Text(L10n.rs(.disconnectFooter))
            }

            Section {
                let entries = store.entries(for: c.id).prefix(30)
                if entries.isEmpty {
                    Text(L10n.rs(.noLog)).foregroundColor(.secondary)
                }
                ForEach(Array(entries)) { entry in
                    LogEntryRow(entry: entry)
                }
            } header: {
                Text(L10n.rs(.recentLog))
            }

            Section {
                if let pin = c.spkiPin {
                    SPKIRow(title: L10n.rs(.pinnedSPKI), digest: pin)
                }
                if let currentSPKI {
                    SPKIRow(title: L10n.rs(.certificateSPKI), digest: currentSPKI)
                    if let pin = c.spkiPin {
                        Label(pin == currentSPKI ? L10n.rs(.spkiMatches) : L10n.rs(.spkiDiffers),
                              systemImage: pin == currentSPKI ? "checkmark.seal" : "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundColor(pin == currentSPKI ? .green : .orange)
                    }
                } else {
                    Button {
                        Task {
                            loadingSPKI = true
                            currentSPKI = await store.currentSPKI(c.id)
                            loadingSPKI = false
                        }
                    } label: {
                        HStack { Text(L10n.rs(.loadSPKI)); if loadingSPKI { Spacer(); ProgressView() } }
                    }
                }
            } header: {
                Text(L10n.rs(.advanced))
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(c.serverDisplay)
        .navigationBarTitleDisplayMode(.inline)
        .animation(.default, value: m)
        .confirmationDialog(L10n.rs(.unbindConfirm), isPresented: $confirmUnbind, titleVisibility: .visible) {
            Button(L10n.rs(.unbind), role: .destructive) {
                withAnimation { store.unbind([c.id], admin: admin) }
            }
            Button(L10n.rs(.cancel), role: .cancel) {}
        } message: {
            Text(String(format: L10n.rs(.unbindBody), c.serverDisplay))
        }
    }

    private func operatorState(_ op: RemoteOperator, _ c: RemoteConnection) -> OperatorRow.State {
        guard c.preApprovedKeyIDs.contains(op.keyID) else { return .asksFirst }
        return c.preApprovalSynced ? .preApproved : .pending
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        f.unitsStyle = .abbreviated
        var calendar = Calendar.current
        calendar.locale = RemoteServiceText.locale
        f.calendar = calendar
        return f.string(from: max(0, seconds)) ?? "—"
    }
}

/// The relay's address for this phone's control page: open it in any
/// browser, pair, and drive the phone (docs/remote-control.md).
///
/// On the same grid as the rows above and below it: the address sits under the
/// title's left edge (as the 「由服务器提供」 note does), and copy sits on
/// the title line at the trailing edge, which is where every other row in this
/// list puts its value. Nothing floats under the icon.
private struct ControlPageRow: View {
    let url: URL
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 12) {
                DetailTitle(title: L10n.rs(.controlPage), systemImage: "safari")
                Spacer(minLength: 8)
                Button {
                    UIPasteboard.general.url = url
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .frame(width: 20)
                }
            }
            .buttonStyle(.borderless)
            Text(verbatim: url.absoluteString)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
                .padding(.leading, DetailRow.indent)
        }
    }
}

/// Where a row's second line starts: the title's left edge, past the icon
/// column. `Label` lets every symbol set its own width, so titles sat at a
/// different x on each row and the second lines could not line up with their
/// titles — the crooked look. The rows here draw the icon in a fixed column
/// at one shared size, and the indent is exactly that column: one number for
/// the 「由服务器提供」 note and the control address, and one title axis.
private enum DetailRow {
    static let iconWidth: CGFloat = 24
    static let iconSpacing: CGFloat = 10
    /// SF Symbols ship at different natural sizes even at one font size
    /// (13–17 pt for the six symbols here), so each glyph is scaled to fit
    /// this box instead of being trusted at its natural size. 18 pt puts the
    /// drawn glyphs at the same ~17 pt the 最近操作记录 rows render at; the
    /// symbol's own optical padding would make a 17 pt box draw small.
    static let iconSize: CGFloat = 18
    static var indent: CGFloat { iconWidth + iconSpacing }
}

/// A row title in the fixed icon column: every icon fills the same box, so
/// all six render at one size, and every title starts at DetailRow.indent.
private struct DetailTitle: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: DetailRow.iconSpacing) {
            Image(systemName: systemImage)
                .resizable()
                .scaledToFit()
                .frame(width: DetailRow.iconSize, height: DetailRow.iconSize)
                .foregroundColor(.accentColor)
                .frame(width: DetailRow.iconWidth)
            Text(title)
        }
    }
}

/// A detail row: fixed icon column, title, right-aligned value.
private struct DetailValueRow: View {
    let title: String
    let systemImage: String
    let value: String

    var body: some View {
        HStack(spacing: 12) {
            DetailTitle(title: title, systemImage: systemImage)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

/// The same row for a value worth copying, e.g. the device ID.
private struct DetailCopyRow: View {
    let title: String
    let systemImage: String
    let value: String
    @State private var copied = false

    var body: some View {
        HStack(spacing: 12) {
            DetailTitle(title: title, systemImage: systemImage)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .font(.system(.body, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Button {
                UIPasteboard.general.string = value
                copied = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .frame(width: 20)
            }
            // .borderless keeps the tap on the button, not the whole row.
            .buttonStyle(.borderless)
            .accessibilityLabel(copied ? L10n.ui(.copied) : value)
        }
    }
}

private struct SPKIRow: View {
    let title: String
    let digest: Data

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline)
            Text(verbatim: "sha256/" + digest.base64EncodedString())
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
            Text(verbatim: digest.map { String(format: "%02x", $0) }.joined())
                .font(.system(.caption2, design: .monospaced))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }
}

private struct LogEntryRow: View {
    let entry: RemoteServiceStore.LogEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .foregroundColor(color)
                .frame(width: 20)
            Text(entry.text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text(entry.date.formatted(date: .omitted, time: .standard))
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
        }
    }

    private var symbol: String {
        switch entry.kind {
        case .connected, .enrolled: return "link"
        case .disconnected, .unbound: return "link.badge.plus"
        case .operatorStarted: return "hand.tap.fill"
        case .operatorEnded: return "hand.raised"
        case .action: return "cursorarrow.click"
        case .reconnect: return "arrow.triangle.2.circlepath"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var color: Color {
        switch entry.kind {
        case .error: return .orange
        case .operatorStarted: return .orange
        case .connected, .enrolled, .reconnect: return .green
        default: return .secondary
        }
    }
}

// MARK: - Authorization page

/// Operators pre-approved through the remote service, in the Authorization
/// page next to the clients holding a key.
struct RelayPreApprovalSection: View {
    @EnvironmentObject var admin: RunnerAdmin
    @EnvironmentObject var store: RemoteServiceStore

    /// The runner's list when it reports one; otherwise what this app sent.
    private var rows: [(id: String, name: String, keyID: String, server: String, synced: Bool)] {
        let servers = Dictionary(store.connections.map { ($0.id, $0.serverDisplay) }, uniquingKeysWith: { a, _ in a })
        if !admin.relayPreApprovals.isEmpty {
            return admin.relayPreApprovals.map {
                ($0.id, $0.name, $0.keyID, servers[$0.connectionID] ?? $0.connectionID, true)
            }
        }
        return store.connections.flatMap { c in
            c.operators.filter { c.preApprovedKeyIDs.contains($0.keyID) }
                .map { (c.id + $0.keyID, $0.name, $0.keyID, c.serverDisplay, c.preApprovalSynced) }
        }
    }

    var body: some View {
        if !rows.isEmpty {
            Section {
                ForEach(rows, id: \.id) { row in
                    HStack(spacing: 12) {
                        SourceStyle.badge(PeerSource.relay.rawValue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: row.name).lineLimit(1)
                            Text(verbatim: "\(SourceStyle.name(PeerSource.relay.rawValue)) · \(row.server) · \(PairRequestText.groupedFingerprint(String(row.keyID.prefix(8))))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        StateChip(text: row.synced ? L10n.rs(.preApproved) : L10n.rs(.preApprovalPending),
                                  tone: row.synced ? .good : .warning)
                    }
                }
            } header: {
                Text(L10n.rs(.relayOperatorsSection))
            } footer: {
                Text(L10n.rs(.relayOperatorsFooter))
            }
        }
    }
}
