import AVFoundation
import Foundation
import CryptoKit
import UIKit

private extension SessionState {
    var channelState: [String: Any] {
        ["type": "state", "state": state, "session": id, "elapsedMs": elapsedMs,
         "startedAt": startedAt, "updatedAt": updatedAt,
         "gaps": gaps.map { ["start": $0.start, "end": $0.end as Any? ?? NSNull(), "bounds": $0.bounds] },
         "recoveryWarnings": events.filter { $0.type == "recovery_warning" }.map { $0.reason }]
    }
}

final class NativeAudio {
    static let shared = NativeAudio()
    let queue = DispatchQueue(label: "br.com.penhas.evidence")
    var listener: (([String: Any]) -> Void)?
    private(set) var state: [String: Any] = ["type": "state", "state": "idle"]
    private var store: EvidenceStore?
    private var uploader: BackgroundUploader?
    private var engine: AVAudioEngine?
    private var capture: CaptureSession?
    private var startReply: ((Error?) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private let slots = DispatchSemaphore(value: 16)
    private var generation = UUID()

    func currentState() throws -> [String: Any] {
        let store = try environment()
        guard let credentials = try Credentials.load() else { return ["type": "state", "state": "idle"] }
        if let capture { return try capture.snapshot().channelState }
        return try store.sessions(owner: credentials.owner).last?.channelState ?? ["type": "state", "state": "idle"]
    }

    private func environment() throws -> EvidenceStore {
        if let store { return store }
        var root = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("PenhasEvidence")
        let evidenceRoot = root
        let store = try EvidenceStore(root: root, encryptionKey: { try EvidenceKey.load(root: evidenceRoot) },
            signedJournal: { owner, session in
                guard UUID(uuidString: session) != nil else { throw StoreError.invalid }
                let scope = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
                let keyRoot = evidenceRoot.appendingPathComponent("signed").appendingPathComponent(scope)
                let key = try EvidenceSigningKey.load(root: keyRoot, owner: owner)
                return try key.journal(root: keyRoot.appendingPathComponent(session), owner: owner)
            }, versions: .init(
                app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                os: UIDevice.current.systemVersion))
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: root.path)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        try store.recover()
        self.store = store
        uploader = BackgroundUploader(store: store, queue: queue, event: emit)
        uploader?.reconnect()
        return store
    }
    func emit(_ event: [String: Any]) {
        if event["type"] as? String == "state" { state = event }
        DispatchQueue.main.async { self.listener?(event) }
    }
    func configure(_ credentials: UploadCredentials) throws {
        let previous = try Credentials.load()
        guard engine == nil || (previous?.owner == credentials.owner && previous?.endpoint == credentials.endpoint),
              let url = URL(string: credentials.endpoint),
              ["https", "http"].contains(url.scheme ?? ""), !credentials.token.isEmpty,
              !credentials.owner.isEmpty else { throw StoreError.invalid }
        _ = try environment()
        try Credentials.save(credentials)
        try uploader?.retryBlocked()
    }
    func list() throws -> [[String: Any]] {
        let store = try environment()
        guard let credentials = try Credentials.load() else { return [] }
        return try store.list(owner: credentials.owner).map {
            let sync: [String: Any]
            do { sync = try store.delivery(owner: credentials.owner, session: $0.session)?.retryState.snapshot() ?? [:] }
            catch { sync = ["status": "action_required", "reason": "local_state"] }
            return ["id": $0.id, "session": $0.session, "sequence": $0.sequence, "status": $0.status,
              "syncStatus": sync["status"] ?? "pending", "syncReason": sync["reason"] ?? "",
              "nextRetryAtMs": sync["nextRetryAtMs"] ?? 0,
              "recovered": $0.recovered, "sha256": $0.sha256, "createdAt": $0.createdAt]
        } + store.auditQueue(owner: credentials.owner)
    }
    func retry() throws { _ = try environment(); try uploader?.retryBlocked() }
    func recoveryHistory(owner: String) throws -> [String: Any] {
        guard let credentials = try Credentials.load(), credentials.owner == owner else { throw StoreError.invalid }
        let store = try environment()
        return ["warnings": try store.warningHistory(owner: owner),
                "deviceDiagnostic": try store.hasUnattributedDiagnostics()]
    }
    func pause() throws {
        guard let capture, !capture.stopped else { throw StoreError.invalid }
        engine?.pause()
        try capture.pause()
        emit(try capture.snapshot().channelState)
        try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        uploader?.reconcile()
    }
    func resume() throws {
        guard let capture, let engine, try capture.snapshot().state == "paused" else { throw StoreError.invalid }
        try capture.resume()
        emit(try capture.snapshot().channelState)
        do {
            let audio = AVAudioSession.sharedInstance()
            guard audio.recordPermission == .granted else { throw StoreError.invalid }
            try audio.setActive(true)
            guard Int(engine.inputNode.outputFormat(forBus: 0).sampleRate) == (try capture.snapshot()).sampleRate else {
                throw StoreError.invalid
            }
            try engine.start()
        } catch {
            fail(error.localizedDescription)
            throw error
        }
        let currentGeneration = generation
        let attemptID = try capture.snapshot().events.last?.id
        queue.asyncAfter(deadline: .now() + 10) {
            guard self.generation == currentGeneration,
                  (try? capture.snapshot().events.last?.id) == attemptID,
                  (try? capture.snapshot().state) == "resuming" else { return }
            self.fail("No microphone samples received after manual resume")
        }
        uploader?.reconcile()
    }
    func suspend(done: @escaping (Error?) -> Void) {
        do {
            try stop()
            try Credentials.clear()
            if let uploader { uploader.cancel { done(nil) } } else { done(nil) }
        } catch { done(error) }
    }
    func handleBackground(completion: @escaping () -> Void) {
        queue.async {
            do {
                _ = try self.environment()
                self.uploader?.completion = completion
                self.uploader?.reconnect()
            } catch { DispatchQueue.main.async { completion() } }
        }
    }
    func start(session: String, chunkSeconds: Int, maxSeconds: Int, reply: @escaping (Error?) -> Void) throws {
        guard engine == nil, let credentials = try Credentials.load() else { throw StoreError.invalid }
        let store = try environment()
        let audio = AVAudioSession.sharedInstance()
        guard audio.recordPermission == .granted else { throw StoreError.invalid }
        try audio.setCategory(.record, mode: .default)
        try audio.setActive(true)
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32 else { throw StoreError.invalid }
        let capture = try CaptureSession(store: store, owner: credentials.owner, session: session,
                                         sampleRate: Int(format.sampleRate), chunkSeconds: chunkSeconds, maxSeconds: maxSeconds)
        capture.onFinalized = { id in
            self.emit(["type": "chunkFinalized", "id": id])
            self.uploader?.reconcile()
        }
        self.capture = capture; self.engine = engine; self.startReply = reply
        generation = UUID()
        let currentGeneration = generation
        emit(try capture.snapshot().channelState)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            guard self.slots.wait(timeout: .now()) == .success else {
                self.queue.async { if self.generation == currentGeneration { self.fail("Audio writer could not keep up") } }
                return
            }
            guard let channel = buffer.floatChannelData?[0] else {
                self.slots.signal()
                self.queue.async { if self.generation == currentGeneration { self.fail("Unsupported microphone samples") } }
                return
            }
            // Copy before returning: AVAudioEngine owns and reuses the buffer.
            var bytes = Data(capacity: Int(buffer.frameLength) * 2)
            var peak: Float = 0
            for i in 0..<Int(buffer.frameLength) {
                let sample = max(-1, min(1, channel[i * buffer.stride]))
                peak = max(peak, abs(sample))
                var value = Int16(max(-32768, min(32767, sample * 32768))).littleEndian
                withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) }
            }
            let pcm = bytes
            let db = peak == 0 ? -160.0 : 20 * log10(Double(peak))
            self.queue.async {
                defer { self.slots.signal() }
                guard self.generation == currentGeneration, self.engine != nil else { return }
                do {
                    try capture.append(pcm)
                    if self.startReply != nil {
                        self.emit(try capture.snapshot().channelState)
                        self.startReply?(nil); self.startReply = nil
                    }
                    var progress = try capture.snapshot().channelState
                    progress["type"] = "progress"
                    progress["decibels"] = db
                    self.emit(progress)
                    if capture.stopped { try self.stop() }
                } catch { self.fail(error.localizedDescription) }
            }
        }
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification,
                      AVAudioSession.routeChangeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { notification in
                if name == AVAudioSession.interruptionNotification {
                    guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                          let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                    let options = AVAudioSession.InterruptionOptions(rawValue:
                        notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                    self.queue.async {
                        guard self.generation == currentGeneration, let capture = self.capture, !capture.stopped else { return }
                        do {
                            if type == .began {
                                self.engine?.pause()
                                try capture.interrupt(reason: "audio_session_interruption")
                            } else if type == .ended, try capture.snapshot().state == "interrupted" {
                                let permitted = options.contains(.shouldResume) && audio.recordPermission == .granted
                                try capture.interruptionEnded(permitted: permitted)
                                if permitted {
                                    try audio.setActive(true)
                                    try self.engine?.start()
                                    try self.scheduleResumeTimeout(capture: capture, generation: currentGeneration)
                                }
                            }
                            self.emit(try capture.snapshot().channelState)
                            self.uploader?.reconcile()
                        } catch { self.fail(error.localizedDescription) }
                    }
                    return
                }
                let reason: String
                if name == AVAudioSession.mediaServicesWereResetNotification {
                    reason = "media_services_reset"
                } else {
                    reason = "audio_route_changed"
                }
                self.queue.async {
                    guard self.engine != nil, (try? self.capture?.snapshot().state) != "paused" else { return }
                    do { try self.stop(interruptionReason: reason) }
                    catch { self.fail(error.localizedDescription) }
                }
            })
        }
        do { engine.prepare(); try engine.start() }
        catch { fail(error.localizedDescription) }
        queue.asyncAfter(deadline: .now() + 10) {
            if self.generation == currentGeneration && self.startReply != nil { self.fail("No microphone samples received") }
        }
    }
    private func scheduleResumeTimeout(capture: CaptureSession, generation: UUID) throws {
        let attemptID = try capture.snapshot().events.last?.id
        queue.asyncAfter(deadline: .now() + 10) {
            guard self.generation == generation,
                  (try? capture.snapshot().events.last?.id) == attemptID,
                  (try? capture.snapshot().state) == "resuming" else { return }
            self.fail("No microphone samples received after resume")
        }
    }

    func stop(failed: Bool = false, interruptionReason: String? = nil) throws {
        guard capture != nil || engine != nil else { return }
        generation = UUID()
        if let engine { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        engine = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }; observers.removeAll()
        let pending = startReply; startReply = nil
        pending?(StoreError.invalid)
        defer { capture = nil; try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        if let reason = interruptionReason { try capture?.interrupt(reason: reason) }
        else if failed {
            if try capture?.snapshot().state == "resuming" { try capture?.resumeFailed() }
            else { try capture?.fail() }
        } else { try capture?.stop() }
        if let capture { emit(try capture.snapshot().channelState) }
        uploader?.reconcile()
    }
    private func fail(_ message: String) {
        do { try stop(failed: true) }
        catch {
            emit(["type": "state", "state": "failed", "message": "\(message); persistence: \(error.localizedDescription)"])
            return
        }
        emit(state.merging(["type": "state", "message": message]) { _, new in new })
    }
}
