import Foundation

public struct RecoveryIssue: Codable {
    public let resource: String
    public let reason: String
    public let observedAt: String
}

extension EvidenceStore {
    public func warningHistory(owner: String) throws -> [[String: String]] {
        try sessions(owner: owner).flatMap { $0.events }
            .filter { $0.type == "recovery_warning" }
            .sorted { $0.declaredAt > $1.declaredAt }
            .map { ["reason": $0.reason, "observedAt": $0.declaredAt] }
    }

    public func hasUnattributedDiagnostics() throws -> Bool {
        try recoveryIssues().contains { $0.reason == "metadata_unreadable" }
    }

    func reportSessionWarning(_ record: Evidence, reason: String) throws {
        if FileManager.default.fileExists(atPath: try transitionURL(record.session).path) {
            try reportRecoveryIssue(record.session, reason: "signed_transition_uncertain")
            return
        }
        // Never infer ownership from the current login or from a corrupt file.
        guard let state = try? session(record.session, owner: record.owner) else { return }
        guard !state.events.contains(where: { $0.type == "recovery_warning" && $0.reason == reason }) else { return }
        try updateSession(state.id, owner: state.owner, state: state.state,
                          capturedFrames: state.capturedFrames, eventType: "recovery_warning",
                          source: "recovery_inference", reason: reason)
    }

    public func recoveryIssues() throws -> [RecoveryIssue] {
        let url = root.appendingPathComponent("recovery-issues.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([RecoveryIssue].self, from: Data(contentsOf: url))
    }

    func reportRecoveryIssue(_ resource: String, reason: String) throws {
        var issues = try recoveryIssues()
        guard !issues.contains(where: { $0.resource == resource && $0.reason == reason }) else { return }
        issues.append(RecoveryIssue(resource: resource, reason: reason,
                                    observedAt: ISO8601DateFormatter().string(from: Date())))
        let url = root.appendingPathComponent("recovery-issues.json")
        try JSONEncoder().encode(issues).write(to: url, options: .atomic)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    func isolatedEvidence(_ id: String) throws -> Evidence? {
        do { return try evidence(id) }
        catch {
            try reportRecoveryIssue(id, reason: "metadata_unreadable")
            return nil
        }
    }
}
