import Foundation

/// Serialized by the session's native queue. Contains no credentials.
public final class SyncRetryState {
    private struct State: Codable {
        var status = "pending"
        var reason = ""
        var attempts = 0
        var nextRetryAtMs: Double = 0
    }
    private let root: URL
    private let checkpoint: () throws -> Void
    public init(root: URL, checkpoint: @escaping () throws -> Void = {
        // Production checkpoints do not inject test failures.
    }) {
        self.root = root; self.checkpoint = checkpoint
    }
    private var file: URL { root.appendingPathComponent("sync-state.json") }
    private func read() throws -> State {
        guard FileManager.default.fileExists(atPath: file.path) else { return State() }
        let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
        guard ["pending", "confirmed", "waiting_retry", "action_required"].contains(state.status),
              (0...10).contains(state.attempts), state.nextRetryAtMs >= 0 else { throw StoreError.invalid }
        return state
    }
    public func snapshot() throws -> [String: Any] {
        let state = try read()
        return ["status": state.status, "reason": state.reason, "attempts": state.attempts,
                "nextRetryAtMs": state.nextRetryAtMs]
    }
    private func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let temporary = root.appendingPathComponent("sync-state.tmp")
        try JSONEncoder().encode(state).write(to: temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        try handle.synchronize(); try handle.close()
        try checkpoint()
        guard rename(temporary.path, file.path) == 0 else { throw StoreError.invalid }
    }
    public func failure(status: Int, nowMs: Double = Date().timeIntervalSince1970 * 1000,
                        retryAfterSeconds: Double? = nil) throws {
        var state = try read()
        if state.status == "action_required" { return }
        state.attempts = min(10, state.attempts + 1)
        let blocked = (200...299).contains(status) || [400, 401, 403, 404, 409, 413, 422].contains(status)
        state.status = blocked ? "action_required" : "waiting_retry"
        if [401, 403].contains(status) {
            state.reason = "credentials"
        } else if (200...299).contains(status) {
            state.reason = "invalid_receipt"
        } else if blocked {
            state.reason = "http_error"
        } else {
            state.reason = "transport"
        }
        let requested = retryAfterSeconds.flatMap { $0.isFinite ? min(86400, max(0, $0)) : nil } ?? 0
        state.nextRetryAtMs = blocked ? 0 : nowMs + max(
            min(21600000, pow(2, Double(state.attempts)) * 30000),
            [429, 503].contains(status) ? requested * 1000 : 0)
        try save(state)
    }
    public func reset(confirmed: Bool = false) throws {
        var state = State(); state.status = confirmed ? "confirmed" : "pending"
        try save(state)
    }
}
