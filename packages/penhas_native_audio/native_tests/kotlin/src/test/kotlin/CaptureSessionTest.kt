import br.com.penhas.evidence.core.*
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files
import java.util.UUID

class CaptureSessionTest {
    @Test fun warningHistoryIncludesOlderSessionsAndRedactsUnattributedIssues() {
        val root = Files.createTempDirectory("penhas-history").toFile()
        try {
            val store = EvidenceStore(root)
            for (owner in listOf("a", "b")) {
                val id = UUID.randomUUID().toString()
                CaptureSession(store, owner, id, 8000, 5, 10)
                store.updateSession(id, owner, "failed", 0, eventType = "recovery_warning",
                    source = "recovery_inference", reason = if (owner == "a") "finalization_uncertain" else "audio_unrecoverable")
            }
            CaptureSession(store, "a", UUID.randomUUID().toString(), 8000, 5, 10)
            java.io.File(root, "session-${UUID.randomUUID()}.json").writeText("broken")
            store.recover()
            val history = store.warningHistory("a")
            assertEquals(1, history.size)
            assertEquals("finalization_uncertain", history.single()["reason"])
            assertEquals(setOf("reason", "observedAt"), history.single().keys)
            assertTrue(store.hasUnattributedDiagnostics())
            assertTrue(store.warningHistory("unknown").isEmpty())
        } finally { root.deleteRecursively() }
    }

    @Test fun recoveryWarningIsDurableDeduplicatedAndOwnerScoped() {
        val root = Files.createTempDirectory("penhas-warning").toFile()
        try {
            var fail = false
            val store = EvidenceStore(root, beforeWrite = { kind ->
                if (fail && kind == "rename") throw java.io.IOException("Rename failed")
            })
            val capture = CaptureSession(store, "a", UUID.randomUUID().toString(), 8000, 5, 10)
            capture.append(byteArrayOf(1, 0))
            fail = true
            assertThrows(Exception::class.java) { capture.stop() }
            val reopened = EvidenceStore(root)
            reopened.recover()
            val warnings = reopened.pendingAudit("a").filter { it.event.type == "recovery_warning" }
            assertEquals(1, warnings.size)
            assertEquals("finalization_uncertain", warnings.first().event.reason)
            assertTrue(reopened.pendingAudit("b").isEmpty())
            reopened.recover()
            assertEquals(warnings.map { it.event.id },
                reopened.pendingAudit("a").filter { it.event.type == "recovery_warning" }.map { it.event.id })
        } finally { root.deleteRecursively() }
    }

    @Test fun recoveryAcrossClockEpochsNeverComparesMonotonicValuesOrRestarts() {
        for (newTime in listOf(10L, 9000L)) {
            val root = Files.createTempDirectory("penhas-clock-epoch").toFile()
            try {
                val store = EvidenceStore(root, clockIdentity = "epoch-a", monotonicNow = { 1000L })
                val id = UUID.randomUUID().toString()
                val capture = CaptureSession(store, "a", id, 8000, 5, 10)
                capture.append(byteArrayOf(1, 0, 2, 0))
                assertEquals("epoch-a", store.session(id, "a").clockIdentity)
                val reopened = EvidenceStore(root, clockIdentity = "epoch-b", monotonicNow = { newTime })
                reopened.recover()
                val state = reopened.session(id, "a")
                assertEquals("needs_user_action", state.state)
                assertEquals(2L, state.capturedFrames)
                assertEquals("monotonic_clock_epoch_changed", state.events.last().reason)
                assertEquals("recovery_inference", state.events.last().source)
                assertNull(state.gaps.single().end)
                reopened.recover()
                assertEquals(state.events.size, reopened.session(id, "a").events.size)
            } finally { root.deleteRecursively() }
        }
    }

    @Test fun midFinalizationFailuresPreserveOriginalsAndBlockUpload() {
        for (failure in listOf("rename", "finalize_metadata")) {
            val root = Files.createTempDirectory("penhas-finalization").toFile()
            try {
                var enabled = false
                val store = EvidenceStore(root, beforeWrite = { kind ->
                    if (enabled && kind == failure) throw java.io.IOException("Injected $failure")
                })
                val capture = CaptureSession(store, "a", UUID.randomUUID().toString(), 8000, 5, 10)
                capture.append(ByteArray(80002) { 1 })
                val records = store.list("a")
                val good = records[0]; val bad = records[1]
                enabled = true
                assertThrows(Exception::class.java) { capture.stop() }
                assertEquals("failed", capture.snapshot().state)
                val reopened = EvidenceStore(root)
                reopened.recover()
                assertNotEquals("pending", reopened.evidence(bad.id).status)
                assertThrows(Exception::class.java) { reopened.finish(bad.id) }
                assertThrows(Exception::class.java) { UploadBody.prepare(reopened, bad.id, "a") }
                assertTrue(UploadBody.prepare(reopened, good.id, "a").file.isFile)
                val name = if (failure == "rename") "capture.part" else "audio.wav"
                assertArrayEquals(byteArrayOf(1, 1), java.io.File(root, "${bad.id}/$name").readBytes().drop(44).toByteArray())
                reopened.recover()
                assertNotEquals("pending", reopened.evidence(bad.id).status)
            } finally { root.deleteRecursively() }
        }
    }

    @Test fun rollbackFailureQuarantinesUncertainAudioAcrossRecovery() {
        val root = Files.createTempDirectory("penhas-rollback").toFile()
        try {
            var part: java.io.File? = null
            val store = EvidenceStore(root, beforeWrite = { kind ->
                if (part != null && kind == "audio") {
                    part!!.appendBytes(byteArrayOf(99, 0, 99))
                    throw java.io.IOException("Partial write")
                }
                if (part != null && kind == "rollback") throw java.io.IOException("Rollback failed")
            })
            val capture = CaptureSession(store, "a", UUID.randomUUID().toString(), 8000, 5, 10)
            capture.append(ByteArray(80002) { 1 })
            val records = store.list("a")
            val good = records[0]; val bad = records[1]
            part = java.io.File(root, "${bad.id}/capture.part")
            assertThrows(Exception::class.java) { capture.append(byteArrayOf(99, 0, 99, 0)) }
            assertThrows(Exception::class.java) { store.finish(bad.id) }
            val reopened = EvidenceStore(root)
            reopened.recover()
            assertNotEquals("pending", reopened.evidence(bad.id).status)
            assertThrows(Exception::class.java) { reopened.finish(bad.id) }
            assertThrows(Exception::class.java) { UploadBody.prepare(reopened, bad.id, "a") }
            assertTrue(UploadBody.prepare(reopened, good.id, "a").file.isFile)
            assertEquals(80044, reopened.read(good.id).size)
            assertTrue(part.exists())
        } finally { root.deleteRecursively() }
    }

    @Test fun finalizationFailureStopsCaptureWithoutClaimingSuccess() {
        val root = Files.createTempDirectory("penhas-finalize").toFile()
        try {
            var fail = false
            val store = EvidenceStore(root, beforeWrite = { kind ->
                if (fail && kind == "finalize") throw java.io.IOException("Finalize failed")
            })
            val capture = CaptureSession(store, "a", UUID.randomUUID().toString(), 8000, 5, 10)
            capture.append(byteArrayOf(1, 0))
            fail = true
            assertThrows(Exception::class.java) { capture.stop() }
            assertTrue(capture.stopped)
            assertEquals("failed", capture.snapshot().state)
            capture.append(byteArrayOf(99, 0))
            val reopened = EvidenceStore(root)
            reopened.recover()
            assertArrayEquals(byteArrayOf(1, 0), reopened.read(reopened.list("a").single().id).drop(44).toByteArray())
        } finally { root.deleteRecursively() }
    }

    @Test fun partialWriteDoesNotPromoteUncommittedSamples() {
        val root = Files.createTempDirectory("penhas-partial").toFile()
        try {
            var partial: java.io.File? = null
            val store = EvidenceStore(root, beforeWrite = { kind ->
                if (kind == "audio" && partial != null) {
                    partial!!.appendBytes(byteArrayOf(99, 0, 99))
                    throw java.io.IOException("Injected partial write")
                }
            })
            val capture = CaptureSession(store, "a", UUID.randomUUID().toString(), 8000, 5, 10)
            capture.append(byteArrayOf(1, 0))
            val record = store.list("a").single()
            partial = java.io.File(root, "${record.id}/capture.part")
            assertThrows(Exception::class.java) { capture.append(byteArrayOf(99, 0, 99, 0)) }
            assertTrue(capture.stopped)
            assertArrayEquals(byteArrayOf(1, 0), store.read(record.id).drop(44).toByteArray())
            assertEquals(1L, capture.snapshot().capturedFrames)
            EvidenceStore(root).recover()
            assertArrayEquals(byteArrayOf(1, 0), store.read(record.id).drop(44).toByteArray())
        } finally { root.deleteRecursively() }
    }

    @Test fun metadataFailureStopsCaptureAndRecoveryCountsSavedAudio() {
        val root = Files.createTempDirectory("penhas-metadata").toFile()
        try {
            var failMetadata = false
            val store = EvidenceStore(root, beforeWrite = { kind ->
                if (failMetadata && kind == "session") throw java.io.IOException("Injected full storage")
            })
            val id = UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", id, 8000, 5, 10)
            capture.append(byteArrayOf(1, 0))
            failMetadata = true
            assertThrows(Exception::class.java) { capture.append(byteArrayOf(2, 0)) }
            assertTrue(capture.stopped)
            assertEquals("failed", capture.snapshot().state)
            capture.append(byteArrayOf(99, 0))
            val reopened = EvidenceStore(root)
            reopened.recover()
            val state = reopened.session(id, "a")
            assertEquals("needs_user_action", state.state)
            assertEquals(2L, state.capturedFrames)
            assertEquals("recovery_inference", state.events.last().source)
            assertEquals("unknown", state.events.last().reason)
            val record = reopened.list("a").single()
            assertArrayEquals(byteArrayOf(1, 0, 2, 0), reopened.read(record.id).drop(44).toByteArray())
            reopened.recover()
            assertEquals(state.events.size, reopened.session(id, "a").events.size)
        } finally { root.deleteRecursively() }
    }

    @Test fun clockJumpIsAuditedWithoutChangingCapturedDurationOrOrder() {
        val root = Files.createTempDirectory("penhas-clock").toFile()
        try {
            var wall = 1000.0
            var monotonic = 10.0
            val capture = CaptureSession(EvidenceStore(root), "a", UUID.randomUUID().toString(), 8000, 5, 10,
                wallClock = { wall }, monotonicClock = { monotonic })
            capture.append(ByteArray(8000) { 1 })
            wall -= 3600; monotonic += 0.5
            capture.append(ByteArray(8000) { 2 })
            wall += 0.5; monotonic += 0.5
            capture.append(ByteArray(8000) { 3 })
            assertEquals(1500L, capture.snapshot().elapsedMs)
            assertEquals(listOf("start", "clock_change"), capture.snapshot().events.map { it.type })
            assertEquals("wall_clock_discontinuity", capture.snapshot().events.last().reason)
            assertEquals("recording", capture.snapshot().state)
            capture.stop()
        } finally { root.deleteRecursively() }
    }

    @Test fun storageWriteFailureRetainsCommittedSamplesAndPersistsFailure() {
        val root = Files.createTempDirectory("penhas-write-failure").toFile()
        try {
            var failAudio = false
            val store = EvidenceStore(root, beforeWrite = { kind ->
                if (failAudio && kind == "audio") throw java.io.IOException("Injected full storage")
            })
            val id = UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", id, 8000, 5, 10)
            capture.append(ByteArray(88000) { 1 })
            failAudio = true
            assertThrows(Exception::class.java) { capture.append(byteArrayOf(99, 0)) }
            val reopened = EvidenceStore(root)
            assertEquals("failed", reopened.session(id, "a").state)
            assertEquals(44000L, reopened.session(id, "a").capturedFrames)
            assertEquals("storage_write_failed", reopened.session(id, "a").events.last().reason)
            assertEquals(listOf(80044, 8044), reopened.list("a").map { reopened.read(it.id).size })
            assertTrue(capture.stopped)
        } finally { root.deleteRecursively() }
    }

    @Test fun corruptMetadataIsIsolatedAndReportedWithoutHidingHealthyAudio() {
        val root = Files.createTempDirectory("penhas-corruption").toFile()
        try {
            val store = EvidenceStore(root)
            val healthyID = UUID.randomUUID().toString()
            val healthy = CaptureSession(store, "a", healthyID, 8000, 5, 10)
            healthy.append(byteArrayOf(1, 0)); healthy.stop()
            val good = store.list("a").single()
            val corruptID = UUID.randomUUID().toString()
            val corrupt = CaptureSession(store, "a", corruptID, 8000, 5, 10)
            corrupt.append(byteArrayOf(2, 0)); corrupt.stop()
            val bad = store.list("a").first { it.session == corruptID }
            val audio = store.read(bad.id)
            java.io.File(root, "${bad.id}/metadata.properties").writeText("broken")
            java.io.File(root, "session-$corruptID.json").writeText("broken")
            val reopened = EvidenceStore(root)
            reopened.recover()
            assertEquals(listOf(good.id), reopened.list("a").map { it.id })
            assertEquals(listOf(healthyID), reopened.sessions("a").map { it.id })
            // Verify non-destruction without bypassing metadata checks in readback.
            assertArrayEquals(audio, reopened.audioFile(bad.id).readBytes())
            assertEquals(2, reopened.recoveryIssues().size)
            reopened.recover()
            assertEquals(2, EvidenceStore(root).recoveryIssues().size)
        } finally { root.deleteRecursively() }
    }

    @Test fun manualPauseCannotBeOverriddenByOSAndResumesOnlyOnUserAction() {
        val root = Files.createTempDirectory("penhas-pause").toFile()
        try {
            val store = EvidenceStore(root)
            val id = UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", id, 8000, 5, 10)
            capture.append(byteArrayOf(1, 0))
            capture.pause()
            capture.pause()
            capture.interrupt("microphone_silenced")
            capture.interruptionEnded(permitted = true)
            capture.append(byteArrayOf(99, 0))
            assertEquals("paused", EvidenceStore(root).session(id, "a").state)
            assertEquals(listOf("start", "pause"), capture.snapshot().events.map { it.type })
            assertEquals("user", capture.snapshot().events.first().source)
            assertEquals(1L, capture.snapshot().capturedFrames)
            capture.resume()
            assertEquals("resuming", capture.snapshot().state)
            assertEquals("user", capture.snapshot().events.last().source)
            capture.append(byteArrayOf(2, 0))
            assertEquals("recording", capture.snapshot().state)
            assertNotNull(capture.snapshot().gaps.single().end)
            capture.stop()
            capture.resume()
            capture.append(byteArrayOf(99, 0))
            assertEquals("stopped", capture.snapshot().state)
            assertEquals(2L, capture.snapshot().capturedFrames)
        } finally { root.deleteRecursively() }
    }

    @Test fun failedResumeRequiresActionWithoutClosingGap() {
        val root = Files.createTempDirectory("penhas-resume").toFile()
        try {
            val capture = CaptureSession(EvidenceStore(root), "a", UUID.randomUUID().toString(), 8000, 5, 10)
            capture.append(byteArrayOf(1, 0))
            capture.interrupt("microphone_silenced")
            capture.interruptionEnded(permitted = true)
            capture.resumeFailed()
            capture.append(byteArrayOf(99, 0))
            assertEquals("needs_user_action", capture.snapshot().state)
            assertEquals(1L, capture.snapshot().capturedFrames)
            assertNull(capture.snapshot().gaps.single().end)
            assertEquals("resume_failed", capture.snapshot().events.last().reason)
        } finally { root.deleteRecursively() }
    }

    @Test fun deniedResumeRequiresUserActionAndKeepsGapOpen() {
        val root = Files.createTempDirectory("penhas-resume").toFile()
        try {
            val capture = CaptureSession(EvidenceStore(root), "a", UUID.randomUUID().toString(), 8000, 5, 10)
            capture.append(byteArrayOf(1, 0))
            capture.interrupt("microphone_silenced")
            capture.interruptionEnded(permitted = false)
            capture.interruptionEnded(permitted = true)
            capture.append(byteArrayOf(99, 0))
            assertEquals("needs_user_action", capture.snapshot().state)
            assertEquals(1L, capture.snapshot().capturedFrames)
            assertNull(capture.snapshot().gaps.single().end)
            assertEquals("resume_not_permitted", capture.snapshot().events.last().reason)
        } finally { root.deleteRecursively() }
    }

    @Test fun stopDuringInterruptionPreventsLaterResume() {
        val root = Files.createTempDirectory("penhas-resume").toFile()
        try {
            val capture = CaptureSession(EvidenceStore(root), "a", UUID.randomUUID().toString(), 8000, 5, 10)
            capture.append(byteArrayOf(1, 0))
            capture.interrupt("microphone_silenced")
            capture.stop()
            val count = capture.snapshot().events.size
            capture.interruptionEnded(permitted = true)
            capture.append(byteArrayOf(99, 0))
            assertEquals("stopped", capture.snapshot().state)
            assertEquals(1L, capture.snapshot().capturedFrames)
            assertEquals(count, capture.snapshot().events.size)
        } finally { root.deleteRecursively() }
    }

    @Test fun permittedResumeWaitsForSamplesAndPreservesSegmentOrderAndGap() {
        val root = Files.createTempDirectory("penhas-resume").toFile()
        try {
            val store = EvidenceStore(root)
            val id = UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", id, 8000, 5, 10)
            capture.append(byteArrayOf(1, 0))
            capture.interrupt("microphone_silenced")
            capture.append(byteArrayOf(99, 0))
            capture.interruptionEnded(permitted = true)
            assertEquals("resuming", capture.snapshot().state)
            assertNull(capture.snapshot().gaps.single().end)
            capture.append(byteArrayOf(2, 0))
            assertEquals("recording", capture.snapshot().state)
            capture.stop()
            val reopened = EvidenceStore(root)
            val records = reopened.list("a")
            assertEquals(listOf(1, 2), records.map { it.sequence })
            assertArrayEquals(byteArrayOf(1, 0, 2, 0), records.flatMap { reopened.read(it.id).drop(44) }.toByteArray())
            val state = reopened.session(id, "a")
            assertEquals(listOf("start", "interruption_begin", "interruption_end", "resume_attempt", "resume", "stop"), state.events.map { it.type })
            assertNotNull(state.gaps.single().end)
            assertEquals("estimated", state.gaps.single().bounds)
        } finally { root.deleteRecursively() }
    }

    @Test fun observedInterruptionSurvivesOfflineRelaunchWithoutInventingRecoveryCause() {
        val root = Files.createTempDirectory("penhas-audit").toFile()
        try {
            val store = EvidenceStore(root)
            val id = UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", id, 8000, 5, 10)
            capture.append(ByteArray(8000) { 1 })
            capture.interrupt("microphone_silenced")
            val reopened = EvidenceStore(root)
            assertEquals("interrupted", reopened.session(id, "a").state)
            val observed = reopened.session(id, "a").events.last()
            assertEquals("interruption_begin", observed.type)
            assertEquals("os_callback", observed.source)
            assertEquals("microphone_silenced", observed.reason)
            assertEquals(4000L, observed.capturedFrames)
            reopened.recover()
            val events = reopened.session(id, "a").events
            assertEquals("recovery", events.last().type)
            assertEquals("recovery_inference", events.last().source)
            assertEquals("unknown", events.last().reason)
            assertEquals(observed.id, events.dropLast(1).last().id)
            reopened.recover()
            assertEquals(events.size, reopened.session(id, "a").events.size)
            val pending = reopened.pendingAudit("a")
            assertEquals(3, pending.size)
            val upload = pending.first()
            val receipt = org.json.JSONObject().put("id", upload.event.id).put("session", id)
                .put("sequence", upload.event.sequence).put("sha256", upload.sha256)
                .put("receivedAt", "2026-01-01T00:00:00Z").toString()
            reopened.receiveAudit(upload, 500, receipt)
            assertEquals(3, reopened.pendingAudit("a").size)
            reopened.receiveAudit(upload, 200, receipt)
            assertEquals(2, EvidenceStore(root).pendingAudit("a").size)
            assertEquals(events.size, reopened.session(id, "a").events.size)
        } finally { root.deleteRecursively() }
    }

    @Test fun captureFailureRetainsAudioWithoutReportingSuccessfulStop() {
        val root = Files.createTempDirectory("penhas-capture").toFile()
        try {
            val store = EvidenceStore(root)
            val session = UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", session, 8000, 5, 10)
            capture.append(byteArrayOf(1, 0, 2, 0))
            capture.fail()
            capture.stop()
            assertEquals("failed", store.session(session, "a").state)
            val event = EvidenceStore(root).session(session, "a").events.last()
            assertEquals("capture_error", event.type)
            assertEquals("native_observation", event.source)
            assertEquals("capture_failed", event.reason)
            assertEquals(2L, event.capturedFrames)
            assertArrayEquals(byteArrayOf(1, 0, 2, 0), store.read(store.list("a").single().id).drop(44).toByteArray())
        } finally { root.deleteRecursively() }
    }

    @Test fun relaunchRequiresUserActionAndPreservesPartialAudio() {
        val root = Files.createTempDirectory("penhas-capture").toFile()
        try {
            val store = EvidenceStore(root)
            val session = UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", session, 8000, 5, 10)
            capture.append(ByteArray(8000) { 1 })
            val reopened = EvidenceStore(root)
            reopened.recover()
            assertEquals("needs_user_action", reopened.session(session, "a").state)
            assertEquals(500L, reopened.session(session, "a").elapsedMs)
            assertEquals(listOf(8044), reopened.list("a").map { reopened.read(it.id).size })
            reopened.recover()
            assertEquals("needs_user_action", reopened.session(session, "a").state)
            assertThrows(Exception::class.java) { CaptureSession(reopened, "a", session, 8000, 5, 10) }
        } finally { root.deleteRecursively() }
    }

    @Test fun sessionStateAndCapturedDurationSurviveReopening() {
        val root = Files.createTempDirectory("penhas-capture").toFile()
        try {
            val store = EvidenceStore(root)
            val session = UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", session, 8000, 5, 10)
            assertEquals("starting", store.session(session, "a").state)
            capture.append(ByteArray(88000) { 1 })
            val reopened = EvidenceStore(root)
            assertEquals("recording", reopened.session(session, "a").state)
            assertEquals(5500L, reopened.session(session, "a").elapsedMs)
            assertThrows(Exception::class.java) { reopened.session(session, "b") }
            capture.stop()
            assertEquals("stopped", reopened.session(session, "a").state)
            assertEquals(5500L, reopened.session(session, "a").elapsedMs)
            assertEquals(listOf(80044, 8044), reopened.list("a").map { reopened.read(it.id).size })
        } finally { root.deleteRecursively() }
    }

    @Test fun stoppingTwiceDoesNotReopenOrOverwriteRecording() {
        val root = Files.createTempDirectory("penhas-capture").toFile()
        try {
            val store = EvidenceStore(root)
            val capture = CaptureSession(store, "a", UUID.randomUUID().toString(), 8000, 1, 2)
            capture.append(byteArrayOf(1, 0, 2, 0)); capture.stop(); capture.stop()
            capture.append(byteArrayOf(3, 0))
            val record = store.list("a").single()
            assertArrayEquals(byteArrayOf(1, 0, 2, 0), store.read(record.id).drop(44).toByteArray())
        } finally { root.deleteRecursively() }
    }

    @Test fun rotationPreservesEverySampleAndStopsAtMaximumDuration() {
        val root = Files.createTempDirectory("penhas-capture").toFile()
        try {
            val store = EvidenceStore(root)
            val capture = CaptureSession(store, "a", UUID.randomUUID().toString(), 8000, 1, 2)
            val samples = ByteArray(40000) { (it % 251).toByte() }
            capture.append(samples)
            assertTrue(capture.stopped)
            capture.stop()
            val records = store.list("a")
            assertEquals(listOf(1, 2), records.map { it.sequence })
            val recorded = records.flatMap { store.read(it.id).drop(44) }.toByteArray()
            assertArrayEquals(samples.copyOf(32000), recorded)
        } finally { root.deleteRecursively() }
    }
}
