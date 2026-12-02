import Foundation

public struct SessionEvent: Codable {
    public let id: String
    public let sequence: Int
    public let type: String
    public let source: String
    public let reason: String
    public let declaredAt: String
    public let monotonicNs: UInt64
    public let capturedFrames: Int
    public var audioEndAt: String? = nil
}

public struct SessionGap {
    public let start: String
    public var end: String?
    public let bounds = "estimated"
}

public struct SessionState: Codable {
    public let id: String
    public let owner: String
    public let sampleRate: Int
    public let startedAt: String
    public var updatedAt: String
    public var state: String
    public var capturedFrames: Int = 0
    var auditEvents: [SessionEvent]? = nil
    public var clockIdentity: String? = nil
    public var checkpointMonotonicNs: UInt64? = nil
    public var events: [SessionEvent] { auditEvents ?? [] }
    public var gaps: [SessionGap] {
        var result: [SessionGap] = []
        for event in events {
            if ["interruption_begin", "pause", "recovery"].contains(event.type) {
                if result.last?.end != nil || result.isEmpty {
                    result.append(SessionGap(start: event.audioEndAt ?? event.declaredAt))
                }
            } else if event.type == "resume", !result.isEmpty, result[result.count - 1].end == nil {
                result[result.count - 1].end = event.declaredAt
            }
        }
        return result
    }
    public var elapsedMs: Int { capturedFrames * 1000 / sampleRate }
}

extension EvidenceStore {
    public func sessions(owner: String) throws -> [SessionState] {
        try allSessions().filter { $0.owner == owner }
            .sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
    }

    func recoverSessions() throws {
        for value in try allSessions() {
            if FileManager.default.fileExists(atPath: try transitionURL(value.id).path) {
                var quarantined = value
                quarantined.state = "needs_user_action"
                try saveSession(quarantined)
                try reportRecoveryIssue(value.id, reason: "signed_transition_uncertain")
                continue
            }
            guard ["starting", "recording", "resuming", "interrupted", "paused"].contains(value.state) else { continue }
            // Recovery cannot know why the process stopped or restart the microphone.
            let records = try list(owner: value.owner).filter { $0.session == value.id && $0.status != "interrupted" }
            let frames = try records.reduce(0) { total, record in
                let size = try read(record.id).count
                return total + max(0, size - 44) / 2
            }
            let reason: String
            if value.clockIdentity == nil {
                reason = "clock_identity_unknown"
            } else if value.clockIdentity != clockIdentity {
                reason = "monotonic_clock_epoch_changed"
            } else if value.checkpointMonotonicNs.map({ monotonicNow() < $0 }) == true {
                reason = "monotonic_clock_discontinuity"
            } else {
                reason = "unknown"
            }
            try updateSession(value.id, owner: value.owner, state: "needs_user_action", capturedFrames: frames,
                              eventType: "recovery", source: "recovery_inference", reason: reason)
        }
    }

    private func allSessions() throws -> [SessionState] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("session-") && $0.pathExtension == "json" }
            .compactMap { url in
                do { return try JSONDecoder().decode(SessionState.self, from: Data(contentsOf: url)) }
                catch {
                    try reportRecoveryIssue(url.lastPathComponent, reason: "metadata_unreadable")
                    return nil
                }
            }
    }

    public func session(_ id: String, owner: String) throws -> SessionState {
        let value = try JSONDecoder().decode(SessionState.self, from: Data(contentsOf: sessionURL(id)))
        guard value.owner == owner else { throw StoreError.invalid }
        return value
    }

    func beginSession(_ id: String, owner: String, sampleRate: Int) throws {
        try requireEncryptionKey()
        _ = try signedJournal?(owner, id)
        let url = try sessionURL(id)
        guard !owner.isEmpty, !FileManager.default.fileExists(atPath: url.path) else { throw StoreError.invalid }
        let now = ISO8601DateFormatter().string(from: Date())
        try saveSession(SessionState(id: id, owner: owner, sampleRate: sampleRate,
                                     startedAt: now, updatedAt: now, state: "starting",
                                     clockIdentity: clockIdentity, checkpointMonotonicNs: monotonicNow()))
        try updateSession(id, owner: owner, state: "starting", capturedFrames: 0,
                          eventType: "start", source: "user", reason: "capture_requested")
    }

    func updateSession(_ id: String, owner: String, state: String, capturedFrames: Int,
                       eventType: String? = nil, source: String = "user", reason: String = "unknown") throws {
        var value = try session(id, owner: owner)
        let transition = try transitionURL(id)
        guard !FileManager.default.fileExists(atPath: transition.path) else { throw StoreError.invalid }
        let audioEndAt = ["interruption_begin", "pause", "recovery"].contains(eventType ?? "") ? value.updatedAt : nil
        value.state = state
        value.capturedFrames = capturedFrames
        value.updatedAt = ISO8601DateFormatter().string(from: Date())
        value.clockIdentity = clockIdentity
        value.checkpointMonotonicNs = monotonicNow()
        if let eventType {
            value.auditEvents = value.events + [SessionEvent(
                id: UUID().uuidString.lowercased(), sequence: value.events.count + 1,
                type: eventType, source: source, reason: reason, declaredAt: value.updatedAt,
                monotonicNs: value.checkpointMonotonicNs!, capturedFrames: capturedFrames,
                audioEndAt: audioEndAt)]
            if let signedJournal {
                var fields = manifestFields(session: id, type: eventType, declaredAt: value.updatedAt,
                                            source: source, reason: reason)
                fields["captured_frames"] = capturedFrames
                fields["monotonic_ns"] = value.checkpointMonotonicNs!
                fields["audio_end_at"] = audioEndAt.map { String($0.prefix(19)) + "Z" } ?? "unknown"
                fields["gap_bounds"] = audioEndAt == nil ? "not_applicable" : "estimated"
                // Retain the intended event until both durable files have committed.
                try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
                    .write(to: transition, options: .atomic)
                let marker = try FileHandle(forWritingTo: transition)
                try marker.synchronize(); try marker.close()
                do { try signedJournal(owner, id).commit(fields) }
                catch {
                    // Preserve a failed checkpoint without recursively requesting a signature.
                    value.state = "failed"
                    try saveSession(value)
                    throw error
                }
            }
        }
        try saveSession(value)
        if FileManager.default.fileExists(atPath: transition.path) {
            try beforeWrite("transition_cleanup")
            try FileManager.default.removeItem(at: transition)
        }
    }

    func transitionURL(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw StoreError.invalid }
        return root.appendingPathComponent("session-\(id.lowercased()).transition")
    }

    private func sessionURL(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw StoreError.invalid }
        return root.appendingPathComponent("session-\(id.lowercased()).json")
    }

    private func saveSession(_ value: SessionState) throws {
        try beforeWrite("session")
        let url = try sessionURL(value.id)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.synchronize()
    }
}
