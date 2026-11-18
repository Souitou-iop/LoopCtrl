import Foundation

/// The in-process RPC bridge from the app to the runner.
///
/// The runner is not a separate app: its test bundle runs inside this process
/// (InProcessRunner), so there is no key, no pairing and no HTTP hop. Calls are
/// posted through `InProcessRunnerControl.rpc` and answered by the test bundle.
final class RunnerClient {
    enum Failure: LocalizedError, Equatable {
        /// Nothing answers: the runner isn't running.
        case notRunning
        case server(String)

        var errorDescription: String? {
            switch self {
            case .notRunning: return "The runner is not running."
            case .server(let message): return message
            }
        }
    }

    /// The runner shares this process and answers without a key.
    var isPaired: Bool { true }

    /// One JSON-RPC call, answered by the test bundle in this process.
    func call(_ method: String, _ params: [String: Any] = [:],
              timeout: TimeInterval = 15) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: params)
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            let once = NSLock()
            var finished = false
            func finish(_ result: Result<Data, Error>) {
                once.lock(); defer { once.unlock() }
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }
            let reply: (Data?, String?) -> Void = { data, error in
                if let data { finish(.success(data)); return }
                finish(.failure(error == InProcessRunnerControl.notRunningError
                                ? Failure.notRunning : Failure.server(error ?? "RPC error")))
            }
            // Nobody observes it until the test has started: no runner yet.
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(Failure.notRunning))
            }
            NotificationCenter.default.post(name: InProcessRunnerControl.rpc, object: nil,
                                            userInfo: ["method": method, "params": body, "reply": reply])
        }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
}
