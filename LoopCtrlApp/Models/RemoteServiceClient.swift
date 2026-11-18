import CryptoKit
import Foundation

/// The seam between the 远程服务 screens and whatever carries the relay
/// traffic: `RelayRemoteServiceClient` (the relay API in
/// docs/relay-enrollment.md) or `MockRemoteServiceClient` (screens only).
///
/// The relay is untrusted. It learns this phone's public key and forwards
/// bytes; pairing and the end-to-end envelope stay between the operator's
/// client and the runner, exactly as on the LAN. Errors are always
/// `RemoteServiceError`, so each has its own message on screen.
protocol RemoteServiceClient: AnyObject {
    /// What the relay says about an invite, before anything is redeemed:
    /// organisation, operators, capabilities and the certificate it presented.
    /// Throws `invalidCode`, `expiredCode`, `tlsFailure`, `pinMismatch`,
    /// `serverUnreachable`.
    func preview(_ invite: RemoteInvite) async throws -> RemoteServerInfo

    /// Redeem the one-time code with this phone's long-lived key, signing
    /// the code to prove it holds it. The code is spent; from now on the
    /// phone authenticates with that key.
    func redeem(_ invite: RemoteInvite, deviceKey: Curve25519.Signing.PrivateKey, deviceName: String) async throws -> RemoteEnrollment

    /// Open the relay channel for an enrolled connection. Events arrive until
    /// `close` or a terminal event (`closedByServer`, `failed`).
    func open(_ connection: RemoteConnection, deviceKey: Curve25519.Signing.PrivateKey) -> AsyncStream<RemoteChannelEvent>

    func close(connectionID: String)

    /// Tell the relay this phone is gone, so it drops the device record.
    /// Best effort: unbinding locally never waits on it.
    func unbind(_ connection: RemoteConnection, deviceKey: Curve25519.Signing.PrivateKey) async throws

    /// SHA-256 of the SubjectPublicKeyInfo the relay presents right now.
    func currentSPKI(_ connection: RemoteConnection) async throws -> Data
}

/// What redeeming a code returns.
struct RemoteEnrollment: Equatable {
    /// The relay's name for this phone.
    let deviceID: String
    let organization: String
    let operators: [RemoteOperator]
    /// The certificate the enrolment went over; pinned from then on when the
    /// invite carried no pin.
    let spkiSHA256: Data?
    /// Where a browser reaches this phone through the relay.
    var publicURL: URL? = nil
}

enum RemoteChannelEvent: Equatable {
    case established(latencyMS: Int?)
    case latency(Int)
    case operatorStarted(String)
    case operatorEnded
    /// The address the relay serves this phone at, from the tunnel's hello.
    case publicURL(URL)
    /// One thing an operator did, for the operation log.
    case action(String)
    /// The channel dropped; the client is retrying.
    case lost
    case failed(RemoteServiceError)
}

/// A relay this phone is enrolled with. No secrets: the device key lives in
/// the Keychain (`RemoteDeviceKeyStore`), the rest in UserDefaults.
struct RemoteConnection: Identifiable, Codable, Equatable {
    let id: String
    let serverURL: URL
    var organization: String
    var deviceID: String
    var operators: [RemoteOperator]
    /// Key IDs pre-approved on the runner (the invite's `op`, confirmed).
    var preApprovedKeyIDs: [String]
    /// Whether the runner has the pre-approvals yet (it may not have been
    /// running when the invite was confirmed).
    var preApprovalSynced: Bool
    /// From the invite, or the certificate seen at enrolment.
    var spkiPin: Data?
    let enrolledAt: Date
    /// Reconnect on launch: it was connected when the app last ran.
    var autoConnect: Bool
    /// Where a browser reaches this phone through the relay: the control
    /// page is `remote` under it. Nil until the relay names it.
    var publicURL: URL? = nil

    var controlPageURL: URL? { publicURL.map { $0.appendingPathComponent("remote") } }

    var serverDisplay: String { RemoteInvite.serverName(serverURL) }
}

/// The phone's long-lived relay credential: an Ed25519 key per connection,
/// generated here, never exported, deleted on 解除绑定.
enum RemoteDeviceKeyStore {
    private static func account(_ connectionID: String) -> String { "relay-device-\(connectionID)" }

    static func create(connectionID: String) -> Curve25519.Signing.PrivateKey {
        let key = Curve25519.Signing.PrivateKey()
        KeychainStore.save(key.rawRepresentation, account: account(connectionID))
        return key
    }

    static func load(connectionID: String) -> Curve25519.Signing.PrivateKey? {
        KeychainStore.load(account: account(connectionID))
            .flatMap { try? Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
    }

    static func delete(connectionID: String) {
        KeychainStore.clear(account: account(connectionID))
    }
}

/// The Cloudflare Access service token of one connection (a relay published
/// behind Access): one Keychain item per connection, deleted with it.
extension RemoteAccessToken {
    private static func account(_ connectionID: String) -> String { "relay-access-\(connectionID)" }

    static func save(id: String, secret: String, connectionID: String) {
        guard let blob = try? JSONSerialization.data(withJSONObject: ["id": id, "secret": secret]) else { return }
        KeychainStore.save(blob, account: account(connectionID))
    }

    static func headers(connectionID: String) -> [String: String] {
        guard let blob = KeychainStore.load(account: account(connectionID)),
              let obj = (try? JSONSerialization.jsonObject(with: blob)) as? [String: String] else { return [:] }
        return headers(id: obj["id"], secret: obj["secret"])
    }

    static func delete(connectionID: String) {
        KeychainStore.clear(account: account(connectionID))
    }
}
