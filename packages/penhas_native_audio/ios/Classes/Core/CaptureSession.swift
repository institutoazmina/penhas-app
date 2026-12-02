import Foundation

/// Consumes mono PCM16 from the microphone adapter. Rotation never restarts capture.
public final class CaptureSession {
    private let store: EvidenceStore
    private let owner: String
    private let session: String
    private let rate: Int
    private let chunkBytes: Int
    private let maxBytes: Int
    private var current: String?
    private var sequence = 0
    private var segmentBytes = 0
    private var totalBytes = 0
    public private(set) var stopped = false
    private var interrupted = false
    private var resuming = false
    private var checkpointFailed = false
    private let wallClock: () -> Double
    private let monotonicClock: () -> Double
    private var lastWall: Double
    private var lastMonotonic: Double
    public var elapsedMs: Int { totalBytes * 1000 / (rate * 2) }
    public var onFinalized: ((String) -> Void)?
    public func snapshot() throws -> SessionState {
        var value = try store.session(session, owner: owner)
        if checkpointFailed { value.state = "failed" }
        return value
    }

    public struct Clocks {
        let wall: () -> Double
        let monotonic: () -> Double

        public init(wall: @escaping () -> Double = { Date().timeIntervalSince1970 },
                    monotonic: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
            self.wall = wall
            self.monotonic = monotonic
        }
    }

    public init(store: EvidenceStore, owner: String, session: String, sampleRate: Int,
                chunkSeconds: Int, maxSeconds: Int,
                clocks: Clocks = Clocks()) throws {
        guard (1...120).contains(chunkSeconds), maxSeconds > 0, maxSeconds <= 3600,
              (maxSeconds + chunkSeconds - 1) / chunkSeconds <= 1000,
              (8000...192000).contains(sampleRate), UUID(uuidString: session) != nil else { throw StoreError.invalid }
        self.store = store; self.owner = owner; self.session = session; self.rate = sampleRate
        self.wallClock = clocks.wall; self.monotonicClock = clocks.monotonic
        lastWall = clocks.wall(); lastMonotonic = clocks.monotonic()
        chunkBytes = sampleRate * 2 * chunkSeconds; maxBytes = sampleRate * 2 * maxSeconds
        try store.beginSession(session, owner: owner, sampleRate: sampleRate)
    }

    public func append(_ pcm: Data) throws {
        guard !stopped, !interrupted else { return }
        guard pcm.count % 2 == 0 else { throw StoreError.invalid }
        let wall = wallClock()
        let monotonic = monotonicClock()
        let elapsed = monotonic - lastMonotonic
        if elapsed < 0 || abs((wall - lastWall) - elapsed) > 2 {
            try updateSession(session, owner: owner, state: try snapshot().state, capturedFrames: totalBytes / 2,
                                    eventType: "clock_change", source: "native_observation",
                                    reason: elapsed < 0 ? "monotonic_clock_discontinuity" : "wall_clock_discontinuity")
        }
        lastWall = wall; lastMonotonic = monotonic
        var offset = 0
        while offset < pcm.count && totalBytes < maxBytes {
            if current == nil {
                sequence += 1
                current = try store.begin(owner: owner, session: session, sequence: sequence, sampleRate: rate)
                segmentBytes = 0
            }
            let count = min(pcm.count - offset, chunkBytes - segmentBytes, maxBytes - totalBytes)
            do {
                try store.append(current!, pcm: pcm.subdata(in: offset..<(offset + count)))
            } catch {
                stopped = true
                // Repair independently: even if repair fails, attempt to persist the failure.
                try? finalize()
                try updateSession(session, owner: owner, state: "failed", capturedFrames: totalBytes / 2,
                                        eventType: "capture_error", source: "native_observation", reason: "storage_write_failed")
                throw error
            }
            offset += count; totalBytes += count; segmentBytes += count
            do {
                try updateSession(session, owner: owner, state: "recording", capturedFrames: totalBytes / 2,
                                        eventType: resuming ? "resume" : nil, source: "os_callback")
            } catch {
                // Audio is durable, but its session checkpoint is not. Leave the
                // partial for recovery and never accept more samples in this process.
                stopped = true
                checkpointFailed = true
                throw error
            }
            resuming = false
            if segmentBytes == chunkBytes { try finalize() }
        }
        if totalBytes == maxBytes { try stop() }
    }

    public func interrupt(reason: String) throws {
        if stopped || interrupted { return }
        try finalize()
        try updateSession(session, owner: owner, state: "interrupted", capturedFrames: totalBytes / 2,
                                eventType: "interruption_begin", source: "os_callback", reason: reason)
        interrupted = true
        resuming = false
    }

    public func pause() throws {
        guard !stopped, try snapshot().state != "paused" else { return }
        try finalize()
        try updateSession(session, owner: owner, state: "paused", capturedFrames: totalBytes / 2,
                                eventType: "pause", source: "user", reason: "manual_pause")
        interrupted = true
        resuming = false
    }

    public func resume() throws {
        guard !stopped, try snapshot().state == "paused" else { return }
        try updateSession(session, owner: owner, state: "resuming", capturedFrames: totalBytes / 2,
                                eventType: "resume_attempt", source: "user", reason: "manual_resume")
        interrupted = false
        resuming = true
    }

    public func interruptionEnded(permitted: Bool) throws {
        guard !stopped, interrupted, try snapshot().state == "interrupted" else { return }
        try updateSession(session, owner: owner, state: "interrupted", capturedFrames: totalBytes / 2,
                                eventType: "interruption_end", source: "os_callback")
        try updateSession(session, owner: owner, state: permitted ? "resuming" : "needs_user_action", capturedFrames: totalBytes / 2,
                                eventType: "resume_attempt", source: "os_callback",
                                reason: permitted ? "resume_permitted" : "resume_not_permitted")
        interrupted = !permitted
        resuming = permitted
    }

    public func stop() throws {
        if stopped { return }
        try finalize()
        try updateSession(session, owner: owner, state: "stopped", capturedFrames: totalBytes / 2,
                                eventType: "stop")
        stopped = true
    }
    public func resumeFailed() throws {
        guard !stopped, resuming else { return }
        try updateSession(session, owner: owner, state: "needs_user_action", capturedFrames: totalBytes / 2,
                                eventType: "capture_error", source: "os_callback", reason: "resume_failed")
        interrupted = true
        resuming = false
    }
    public func fail() throws {
        if stopped { return }
        // Persist failure even if repairing the partial segment itself fails.
        do { try finalize() }
        catch {
            try store.updateSession(session, owner: owner, state: "failed", capturedFrames: totalBytes / 2,
                                    eventType: "capture_error", source: "native_observation", reason: "capture_failed")
            stopped = true
            throw error
        }
        try store.updateSession(session, owner: owner, state: "failed", capturedFrames: totalBytes / 2,
                                eventType: "capture_error", source: "native_observation", reason: "capture_failed")
        stopped = true
    }
    private func finalize() throws {
        guard let id = current else { return }
        do { try store.finish(id) }
        catch {
            stopped = true
            checkpointFailed = true
            try? store.updateSession(session, owner: owner, state: "failed", capturedFrames: totalBytes / 2,
                                     eventType: "capture_error", source: "native_observation",
                                     reason: "finalization_failed")
            throw error
        }
        current = nil
        onFinalized?(id)
    }
    private func updateSession(_ id: String, owner: String, state: String, capturedFrames: Int,
                               eventType: String? = nil, source: String = "user", reason: String = "unknown") throws {
        do {
            try store.updateSession(id, owner: owner, state: state, capturedFrames: capturedFrames,
                                    eventType: eventType, source: source, reason: reason)
        } catch {
            stopped = true; checkpointFailed = true
            throw error
        }
    }
}
