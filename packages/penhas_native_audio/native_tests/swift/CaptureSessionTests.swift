import XCTest
@testable import PenhasEvidence

final class CaptureSessionTests: XCTestCase {
    func testWarningHistoryIncludesOlderSessionsAndRedactsUnattributedIssues() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        for owner in ["a", "b"] {
            let id = UUID().uuidString
            _ = try CaptureSession(store: store, owner: owner, session: id, sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
            try store.updateSession(id, owner: owner, state: "failed", capturedFrames: 0,
                                    eventType: "recovery_warning", source: "recovery_inference", reason: owner == "a" ? "finalization_uncertain" : "audio_unrecoverable")
        }
        _ = try CaptureSession(store: store, owner: "a", session: UUID().uuidString, sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try Data("broken".utf8).write(to: root.appendingPathComponent("session-\(UUID().uuidString).json"))
        try store.recover()
        let history = try store.warningHistory(owner: "a")
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history.first?["reason"], "finalization_uncertain")
        XCTAssertEqual(Set(history.first!.keys), Set(["reason", "observedAt"]))
        XCTAssertTrue(try store.hasUnattributedDiagnostics())
        XCTAssertTrue(try store.warningHistory(owner: "unknown").isEmpty)
    }

    func testRecoveryWarningIsDurableDeduplicatedAndOwnerScoped() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var fail = false
        let store = try EvidenceStore(root: root, beforeWrite: { kind in
            if fail && kind == "rename" { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let capture = try CaptureSession(store: store, owner: "a", session: UUID().uuidString,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0]))
        fail = true
        XCTAssertThrowsError(try capture.stop())
        let reopened = try EvidenceStore(root: root)
        try reopened.recover()
        let warnings = try reopened.pendingAudit(owner: "a").filter { $0.event.type == "recovery_warning" }
        XCTAssertEqual(warnings.count, 1)
        XCTAssertEqual(warnings.first?.event.reason, "finalization_uncertain")
        XCTAssertTrue(try reopened.pendingAudit(owner: "b").isEmpty)
        try reopened.recover()
        XCTAssertEqual(try reopened.pendingAudit(owner: "a").filter { $0.event.type == "recovery_warning" }.map { $0.event.id },
                       warnings.map { $0.event.id })
    }

    func testRecoveryAcrossClockEpochsNeverComparesMonotonicValuesOrRestarts() throws {
        for newTime: UInt64 in [10, 9000] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try EvidenceStore(root: root, clockIdentity: "epoch-a", monotonicNow: { 1000 })
            let id = UUID().uuidString
            let capture = try CaptureSession(store: store, owner: "a", session: id,
                                            sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
            try capture.append(Data([1, 0, 2, 0]))
            XCTAssertEqual(try store.session(id, owner: "a").clockIdentity, "epoch-a")
            let reopened = try EvidenceStore(root: root, clockIdentity: "epoch-b", monotonicNow: { newTime })
            try reopened.recover()
            let state = try reopened.session(id, owner: "a")
            XCTAssertEqual(state.state, "needs_user_action")
            XCTAssertEqual(state.capturedFrames, 2)
            XCTAssertEqual(state.events.last?.reason, "monotonic_clock_epoch_changed")
            XCTAssertEqual(state.events.last?.source, "recovery_inference")
            XCTAssertNil(state.gaps.first?.end)
            try reopened.recover()
            XCTAssertEqual(try reopened.session(id, owner: "a").events.count, state.events.count)
        }
    }

    func testMidFinalizationFailuresPreserveOriginalsAndBlockUpload() throws {
        for failure in ["rename", "finalize_metadata"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            var enabled = false
            let store = try EvidenceStore(root: root, beforeWrite: { kind in
                if enabled && kind == failure { throw CocoaError(.fileWriteOutOfSpace) }
            })
            let capture = try CaptureSession(store: store, owner: "a", session: UUID().uuidString,
                                            sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
            try capture.append(Data(repeating: 1, count: 80002))
            let records = try store.list(owner: "a")
            let good = records[0]
            let bad = records[1]
            enabled = true
            XCTAssertThrowsError(try capture.stop(), failure)
            XCTAssertEqual(try capture.snapshot().state, "failed")
            let reopened = try EvidenceStore(root: root)
            try reopened.recover()
            XCTAssertNotEqual(try reopened.evidence(bad.id).status, "pending", failure)
            XCTAssertThrowsError(try reopened.finish(bad.id), failure)
            XCTAssertThrowsError(try UploadBody.prepare(store: reopened, id: bad.id, owner: "a"), failure)
            XCTAssertNoThrow(try UploadBody.prepare(store: reopened, id: good.id, owner: "a"))
            let original = root.appendingPathComponent("\(bad.id)/\(failure == "rename" ? "capture.part" : "audio.wav")")
            XCTAssertEqual(try Data(contentsOf: original).dropFirst(44), Data([1, 1]))
            try reopened.recover()
            XCTAssertNotEqual(try reopened.evidence(bad.id).status, "pending")
        }
    }

    func testRollbackFailureQuarantinesUncertainAudioAcrossRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var part: URL?
        let store = try EvidenceStore(root: root, beforeWrite: { kind in
            if let part, kind == "audio" {
                let handle = try FileHandle(forWritingTo: part)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data([99, 0, 99]))
                try handle.close()
                throw CocoaError(.fileWriteOutOfSpace)
            }
            if part != nil && kind == "rollback" { throw CocoaError(.fileWriteUnknown) }
        })
        let capture = try CaptureSession(store: store, owner: "a", session: UUID().uuidString,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data(repeating: 1, count: 80002))
        let records = try store.list(owner: "a")
        let good = records[0]
        let bad = records[1]
        part = root.appendingPathComponent("\(bad.id)/capture.part")
        XCTAssertThrowsError(try capture.append(Data([99, 0, 99, 0])))
        XCTAssertThrowsError(try store.finish(bad.id))
        let reopened = try EvidenceStore(root: root)
        try reopened.recover()
        XCTAssertNotEqual(try reopened.evidence(bad.id).status, "pending")
        XCTAssertThrowsError(try reopened.finish(bad.id))
        XCTAssertThrowsError(try UploadBody.prepare(store: reopened, id: bad.id, owner: "a"))
        XCTAssertNoThrow(try UploadBody.prepare(store: reopened, id: good.id, owner: "a"))
        XCTAssertEqual(try reopened.read(good.id).count, 80044)
        XCTAssertTrue(FileManager.default.fileExists(atPath: part!.path))
    }

    func testFinalizationFailureStopsCaptureWithoutClaimingSuccess() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var fail = false
        let store = try EvidenceStore(root: root, beforeWrite: { kind in
            if fail && kind == "finalize" { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let capture = try CaptureSession(store: store, owner: "a", session: UUID().uuidString,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0]))
        fail = true
        XCTAssertThrowsError(try capture.stop())
        XCTAssertTrue(capture.stopped)
        XCTAssertEqual(try capture.snapshot().state, "failed")
        try capture.append(Data([99, 0]))
        let reopened = try EvidenceStore(root: root)
        try reopened.recover()
        let record = try XCTUnwrap(reopened.list(owner: "a").first)
        XCTAssertEqual(try reopened.read(record.id).dropFirst(44), Data([1, 0]))
    }

    func testPartialWriteDoesNotPromoteUncommittedSamples() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var partial: URL?
        let store = try EvidenceStore(root: root, beforeWrite: { kind in
            if kind == "audio", let partial {
                let handle = try FileHandle(forWritingTo: partial)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data([99, 0, 99]))
                try handle.close()
                throw CocoaError(.fileWriteOutOfSpace)
            }
        })
        let capture = try CaptureSession(store: store, owner: "a", session: UUID().uuidString,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0]))
        let record = try XCTUnwrap(store.list(owner: "a").first)
        partial = root.appendingPathComponent("\(record.id)/capture.part")
        XCTAssertThrowsError(try capture.append(Data([99, 0, 99, 0])))
        XCTAssertTrue(capture.stopped)
        XCTAssertEqual(try store.read(record.id).dropFirst(44), Data([1, 0]))
        XCTAssertEqual(try capture.snapshot().capturedFrames, 1)
        try EvidenceStore(root: root).recover()
        XCTAssertEqual(try store.read(record.id).dropFirst(44), Data([1, 0]))
    }

    func testMetadataFailureStopsCaptureAndRecoveryCountsSavedAudio() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var failMetadata = false
        let store = try EvidenceStore(root: root, beforeWrite: { kind in
            if failMetadata && kind == "session" { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let id = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: id,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0]))
        failMetadata = true
        XCTAssertThrowsError(try capture.append(Data([2, 0])))
        XCTAssertTrue(capture.stopped)
        XCTAssertEqual(try capture.snapshot().state, "failed")
        try capture.append(Data([99, 0]))
        let reopened = try EvidenceStore(root: root)
        try reopened.recover()
        let state = try reopened.session(id, owner: "a")
        XCTAssertEqual(state.state, "needs_user_action")
        XCTAssertEqual(state.capturedFrames, 2)
        XCTAssertEqual(state.events.last?.source, "recovery_inference")
        XCTAssertEqual(state.events.last?.reason, "unknown")
        let record = try XCTUnwrap(reopened.list(owner: "a").first)
        XCTAssertEqual(try reopened.read(record.id).dropFirst(44), Data([1, 0, 2, 0]))
        try reopened.recover()
        XCTAssertEqual(try reopened.session(id, owner: "a").events.count, state.events.count)
    }

    func testClockJumpIsAuditedWithoutChangingCapturedDurationOrOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var wall = 1000.0
        var monotonic = 10.0
        let capture = try CaptureSession(store: EvidenceStore(root: root), owner: "a", session: UUID().uuidString,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10,
                                        clocks: .init(wall: { wall }, monotonic: { monotonic }))
        try capture.append(Data(repeating: 1, count: 8000))
        wall -= 3600; monotonic += 0.5
        try capture.append(Data(repeating: 2, count: 8000))
        wall += 0.5; monotonic += 0.5
        try capture.append(Data(repeating: 3, count: 8000))
        XCTAssertEqual(try capture.snapshot().elapsedMs, 1500)
        XCTAssertEqual(try capture.snapshot().events.map(\.type), ["start", "clock_change"])
        XCTAssertEqual(try capture.snapshot().events.last?.reason, "wall_clock_discontinuity")
        XCTAssertEqual(try capture.snapshot().state, "recording")
        try capture.stop()
    }

    func testStorageWriteFailureRetainsCommittedSamplesAndPersistsFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var failAudio = false
        let store = try EvidenceStore(root: root, beforeWrite: { kind in
            if failAudio && kind == "audio" { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let id = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: id,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data(repeating: 1, count: 88000))
        failAudio = true
        XCTAssertThrowsError(try capture.append(Data([99, 0])))
        let reopened = try EvidenceStore(root: root)
        XCTAssertEqual(try reopened.session(id, owner: "a").state, "failed")
        XCTAssertEqual(try reopened.session(id, owner: "a").capturedFrames, 44000)
        XCTAssertEqual(try reopened.session(id, owner: "a").events.last?.reason, "storage_write_failed")
        XCTAssertEqual(try reopened.list(owner: "a").map { try reopened.read($0.id).count }, [80044, 8044])
        XCTAssertTrue(capture.stopped)
    }

    func testCorruptMetadataIsIsolatedAndReportedWithoutHidingHealthyAudio() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let healthyID = UUID().uuidString
        let healthy = try CaptureSession(store: store, owner: "a", session: healthyID,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try healthy.append(Data([1, 0])); try healthy.stop()
        let good = try XCTUnwrap(store.list(owner: "a").first)
        let corruptID = UUID().uuidString
        let corrupt = try CaptureSession(store: store, owner: "a", session: corruptID,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try corrupt.append(Data([2, 0])); try corrupt.stop()
        let bad = try XCTUnwrap(store.list(owner: "a").first { $0.session == corruptID })
        let audio = try store.read(bad.id)
        try Data("broken".utf8).write(to: root.appendingPathComponent("\(bad.id)/metadata.json"))
        try Data("broken".utf8).write(to: root.appendingPathComponent("session-\(corruptID.lowercased()).json"))
        let reopened = try EvidenceStore(root: root)
        try reopened.recover()
        XCTAssertEqual(try reopened.list(owner: "a").map(\.id), [good.id])
        XCTAssertEqual(try reopened.sessions(owner: "a").map(\.id), [healthyID])
        // Corrupt ownership metadata cannot authorize authenticated readback;
        // inspect the retained original directly to verify non-destruction.
        XCTAssertEqual(try Data(contentsOf: reopened.audioURL(bad.id)), audio)
        XCTAssertEqual(try reopened.recoveryIssues().count, 2)
        try reopened.recover()
        XCTAssertEqual(try EvidenceStore(root: root).recoveryIssues().count, 2)
    }

    func testManualPauseCannotBeOverriddenByOSAndResumesOnlyOnUserAction() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let id = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: id,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0]))
        try capture.pause()
        try capture.pause()
        try capture.interrupt(reason: "audio_session_interruption")
        try capture.interruptionEnded(permitted: true)
        try capture.append(Data([99, 0]))
        XCTAssertEqual(try EvidenceStore(root: root).session(id, owner: "a").state, "paused")
        XCTAssertEqual(try capture.snapshot().events.map(\.type), ["start", "pause"])
        XCTAssertEqual(try capture.snapshot().events.first?.source, "user")
        XCTAssertEqual(try capture.snapshot().capturedFrames, 1)
        try capture.resume()
        XCTAssertEqual(try capture.snapshot().state, "resuming")
        XCTAssertEqual(try capture.snapshot().events.last?.source, "user")
        try capture.append(Data([2, 0]))
        XCTAssertEqual(try capture.snapshot().state, "recording")
        XCTAssertNotNil(try capture.snapshot().gaps.first?.end)
        try capture.stop()
        try capture.resume()
        try capture.append(Data([99, 0]))
        XCTAssertEqual(try capture.snapshot().state, "stopped")
        XCTAssertEqual(try capture.snapshot().capturedFrames, 2)
    }

    func testFailedResumeRequiresActionWithoutClosingGap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = try CaptureSession(store: EvidenceStore(root: root), owner: "a", session: UUID().uuidString,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0]))
        try capture.interrupt(reason: "audio_session_interruption")
        try capture.interruptionEnded(permitted: true)
        try capture.resumeFailed()
        try capture.append(Data([99, 0]))
        XCTAssertEqual(try capture.snapshot().state, "needs_user_action")
        XCTAssertEqual(try capture.snapshot().capturedFrames, 1)
        XCTAssertNil(try capture.snapshot().gaps.first?.end)
        XCTAssertEqual(try capture.snapshot().events.last?.reason, "resume_failed")
    }

    func testDeniedResumeRequiresUserActionAndKeepsGapOpen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let capture = try CaptureSession(store: store, owner: "a", session: UUID().uuidString,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0]))
        try capture.interrupt(reason: "audio_session_interruption")
        try capture.interruptionEnded(permitted: false)
        try capture.interruptionEnded(permitted: true) // Duplicate callbacks do not override denial.
        try capture.append(Data([99, 0]))
        XCTAssertEqual(try capture.snapshot().state, "needs_user_action")
        XCTAssertEqual(try capture.snapshot().capturedFrames, 1)
        XCTAssertNil(try capture.snapshot().gaps.first?.end)
        XCTAssertEqual(try capture.snapshot().events.last?.reason, "resume_not_permitted")
    }

    func testStopDuringInterruptionPreventsLaterResume() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let capture = try CaptureSession(store: store, owner: "a", session: UUID().uuidString,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0]))
        try capture.interrupt(reason: "audio_session_interruption")
        try capture.stop()
        let count = try capture.snapshot().events.count
        try capture.interruptionEnded(permitted: true)
        try capture.append(Data([99, 0]))
        XCTAssertEqual(try capture.snapshot().state, "stopped")
        XCTAssertEqual(try capture.snapshot().capturedFrames, 1)
        XCTAssertEqual(try capture.snapshot().events.count, count)
    }

    func testPermittedResumeWaitsForSamplesAndPreservesSegmentOrderAndGap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let id = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: id,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0]))
        try capture.interrupt(reason: "audio_session_interruption")
        try capture.append(Data([99, 0]))
        try capture.interruptionEnded(permitted: true)
        XCTAssertEqual(try capture.snapshot().state, "resuming")
        XCTAssertNil(try capture.snapshot().gaps.first?.end)
        try capture.append(Data([2, 0]))
        XCTAssertEqual(try capture.snapshot().state, "recording")
        try capture.stop()
        let reopened = try EvidenceStore(root: root)
        let records = try reopened.list(owner: "a")
        XCTAssertEqual(records.map(\.sequence), [1, 2])
        XCTAssertEqual(try records.reduce(Data()) { $0 + (try reopened.read($1.id)).dropFirst(44) }, Data([1, 0, 2, 0]))
        let state = try reopened.session(id, owner: "a")
        XCTAssertEqual(state.events.map(\.type), ["start", "interruption_begin", "interruption_end", "resume_attempt", "resume", "stop"])
        XCTAssertNotNil(state.gaps.first?.end)
        XCTAssertEqual(state.gaps.first?.bounds, "estimated")
    }

    func testObservedInterruptionSurvivesOfflineRelaunchWithoutInventingRecoveryCause() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let id = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: id,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data(repeating: 1, count: 8000))
        try capture.interrupt(reason: "audio_session_interruption")
        let reopened = try EvidenceStore(root: root)
        XCTAssertEqual(try reopened.session(id, owner: "a").state, "interrupted")
        let observed = try reopened.session(id, owner: "a").events.last!
        XCTAssertEqual(observed.type, "interruption_begin")
        XCTAssertEqual(observed.source, "os_callback")
        XCTAssertEqual(observed.reason, "audio_session_interruption")
        XCTAssertEqual(observed.capturedFrames, 4000)
        try reopened.recover()
        let events = try reopened.session(id, owner: "a").events
        XCTAssertEqual(events.last?.type, "recovery")
        XCTAssertEqual(events.last?.source, "recovery_inference")
        XCTAssertEqual(events.last?.reason, "unknown")
        XCTAssertEqual(events.dropLast().last?.id, observed.id)
        try reopened.recover()
        XCTAssertEqual(try reopened.session(id, owner: "a").events.count, events.count)
        let pending = try reopened.pendingAudit(owner: "a")
        XCTAssertEqual(pending.count, 3)
        let upload = pending[0]
        let receipt: [String: Any] = ["id": upload.event.id, "session": id,
                                     "sequence": upload.event.sequence,
                                     "sha256": upload.sha256, "receivedAt": "2026-01-01T00:00:00Z"]
        try reopened.receiveAudit(upload, status: 500, body: JSONSerialization.data(withJSONObject: receipt))
        XCTAssertEqual(try reopened.pendingAudit(owner: "a").count, 3)
        try reopened.receiveAudit(upload, status: 200, body: JSONSerialization.data(withJSONObject: receipt))
        XCTAssertEqual(try EvidenceStore(root: root).pendingAudit(owner: "a").count, 2)
        XCTAssertEqual(try reopened.session(id, owner: "a").events.count, events.count)
    }

    func testCaptureFailureRetainsAudioWithoutReportingSuccessfulStop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let session = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: session,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0, 2, 0]))
        try capture.fail()
        try capture.stop()
        XCTAssertEqual(try store.session(session, owner: "a").state, "failed")
        let event = try EvidenceStore(root: root).session(session, owner: "a").events.last!
        XCTAssertEqual(event.type, "capture_error")
        XCTAssertEqual(event.source, "native_observation")
        XCTAssertEqual(event.reason, "capture_failed")
        XCTAssertEqual(event.capturedFrames, 2)
        XCTAssertEqual(try store.list(owner: "a").map { try store.read($0.id).suffix(4) }, [Data([1, 0, 2, 0])])
    }

    func testRelaunchRequiresUserActionAndPreservesPartialAudio() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let session = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: session,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data(repeating: 1, count: 8000))
        let reopened = try EvidenceStore(root: root)
        try reopened.recover()
        XCTAssertEqual(try reopened.session(session, owner: "a").state, "needs_user_action")
        XCTAssertEqual(try reopened.session(session, owner: "a").elapsedMs, 500)
        XCTAssertEqual(try reopened.list(owner: "a").map { try reopened.read($0.id).count }, [8044])
        try reopened.recover()
        XCTAssertEqual(try reopened.session(session, owner: "a").state, "needs_user_action")
        XCTAssertThrowsError(try CaptureSession(store: reopened, owner: "a", session: session,
                                                sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10))
    }

    func testSessionStateAndCapturedDurationSurviveReopening() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let session = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: session,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        XCTAssertEqual(try store.session(session, owner: "a").state, "starting")
        try capture.append(Data(repeating: 1, count: 88000))
        let reopened = try EvidenceStore(root: root)
        XCTAssertEqual(try reopened.session(session, owner: "a").state, "recording")
        XCTAssertEqual(try reopened.session(session, owner: "a").elapsedMs, 5500)
        XCTAssertThrowsError(try reopened.session(session, owner: "b"))
        try capture.stop()
        XCTAssertEqual(try reopened.session(session, owner: "a").state, "stopped")
        XCTAssertEqual(try reopened.session(session, owner: "a").elapsedMs, 5500)
        XCTAssertEqual(try reopened.list(owner: "a").map { try reopened.read($0.id).count }, [80044, 8044])
    }

    func testStoppingTwiceDoesNotReopenOrOverwriteRecording() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let capture = try CaptureSession(store: store, owner: "a", session: UUID().uuidString,
                                         sampleRate: 8000, chunkSeconds: 1, maxSeconds: 2)
        try capture.append(Data([1, 0, 2, 0])); try capture.stop(); try capture.stop()
        try capture.append(Data([3, 0]))
        let record = try XCTUnwrap(store.list(owner: "a").first)
        XCTAssertEqual(try store.read(record.id).dropFirst(44), Data([1, 0, 2, 0]))
        XCTAssertEqual(try store.list(owner: "a").count, 1)
    }

    func testRotationPreservesEverySampleAndStopsAtMaximumDuration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let capture = try CaptureSession(store: store, owner: "a", session: UUID().uuidString,
                                         sampleRate: 8000, chunkSeconds: 1, maxSeconds: 2)
        let samples = Data((0..<40000).map { UInt8($0 % 251) })
        try capture.append(samples)
        XCTAssertTrue(capture.stopped)
        try capture.stop()
        let records = try store.list(owner: "a")
        XCTAssertEqual(records.map(\.sequence), [1, 2])
        let recorded = try records.reduce(into: Data()) { $0.append(try store.read($1.id).dropFirst(44)) }
        XCTAssertEqual(recorded, samples.prefix(32000))
    }
}
