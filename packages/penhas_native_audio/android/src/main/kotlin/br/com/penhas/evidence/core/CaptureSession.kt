package br.com.penhas.evidence.core

/** Consumes mono PCM16; segment rotation never restarts the hardware recorder. */
class CaptureSession(
    private val store: EvidenceStore, private val owner: String, private val session: String,
    private val sampleRate: Int, chunkSeconds: Int, maxSeconds: Int,
    private val wallClock: () -> Double = { System.currentTimeMillis() / 1000.0 },
    private val monotonicClock: () -> Double = { System.nanoTime() / 1_000_000_000.0 }
) {
    init {
        require(chunkSeconds in 1..120 && maxSeconds in 1..3600 && sampleRate in 8000..192000)
        require((maxSeconds + chunkSeconds - 1) / chunkSeconds <= 1000)
        java.util.UUID.fromString(session)
        store.beginSession(session, owner, sampleRate)
    }
    private val chunkBytes = sampleRate * 2 * chunkSeconds
    private val maxBytes = sampleRate * 2 * maxSeconds
    private var current: String? = null
    private var sequence = 0
    private var segmentBytes = 0
    private var totalBytes = 0
    var stopped = false; private set
    private var interrupted = false
    private var resuming = false
    private var checkpointFailed = false
    private fun updateSession(id: String, owner: String, state: String, capturedFrames: Long,
        eventType: String? = null, source: String = "user", reason: String = "unknown") {
        try { store.updateSession(id, owner, state, capturedFrames, eventType, source, reason) }
        catch (error: Exception) {
            stopped = true; checkpointFailed = true
            throw error
        }
    }
    private var lastWall = wallClock()
    private var lastMonotonic = monotonicClock()
    val elapsedMs: Long get() = totalBytes.toLong() * 1000 / (sampleRate * 2)
    var onFinalized: ((String) -> Unit)? = null
    fun snapshot(): SessionState {
        val value = store.session(session, owner)
        return if (checkpointFailed) value.copy(state = "failed") else value
    }

    fun append(pcm: ByteArray) {
        if (stopped || interrupted) return
        require(pcm.size % 2 == 0)
        val wall = wallClock()
        val monotonic = monotonicClock()
        val elapsed = monotonic - lastMonotonic
        if (elapsed < 0 || kotlin.math.abs((wall - lastWall) - elapsed) > 2) {
            updateSession(session, owner, snapshot().state, totalBytes.toLong() / 2,
                eventType = "clock_change", source = "native_observation",
                reason = if (elapsed < 0) "monotonic_clock_discontinuity" else "wall_clock_discontinuity")
        }
        lastWall = wall; lastMonotonic = monotonic
        var offset = 0
        while (offset < pcm.size && totalBytes < maxBytes) {
            if (current == null) {
                current = store.begin(owner, session, ++sequence, sampleRate)
                segmentBytes = 0
            }
            val count = minOf(pcm.size - offset, chunkBytes - segmentBytes, maxBytes - totalBytes)
            try {
                store.append(current!!, pcm.copyOfRange(offset, offset + count))
            } catch (error: Exception) {
                stopped = true
                try { finalizeSegment() } catch (_: Exception) { /* Preserve partial audio for recovery. */ }
                updateSession(session, owner, "failed", totalBytes.toLong() / 2,
                    eventType = "capture_error", source = "native_observation", reason = "storage_write_failed")
                throw error
            }
            offset += count; totalBytes += count; segmentBytes += count
            try {
                updateSession(session, owner, "recording", totalBytes.toLong() / 2,
                    eventType = if (resuming) "resume" else null, source = "os_callback")
            } catch (error: Exception) {
                // Preserve durable audio for recovery when its checkpoint cannot be saved.
                stopped = true
                checkpointFailed = true
                throw error
            }
            resuming = false
            if (segmentBytes == chunkBytes) finalizeSegment()
        }
        if (totalBytes == maxBytes) stop()
    }
    fun interrupt(reason: String) {
        if (stopped || interrupted) return
        finalizeSegment()
        updateSession(session, owner, "interrupted", totalBytes.toLong() / 2,
            eventType = "interruption_begin", source = "os_callback", reason = reason)
        interrupted = true
        resuming = false
    }

    fun interruptionEnded(permitted: Boolean) {
        if (stopped || !interrupted || snapshot().state != "interrupted") return
        updateSession(session, owner, "interrupted", totalBytes.toLong() / 2,
            eventType = "interruption_end", source = "os_callback")
        updateSession(session, owner, if (permitted) "resuming" else "needs_user_action", totalBytes.toLong() / 2,
            eventType = "resume_attempt", source = "os_callback",
            reason = if (permitted) "resume_permitted" else "resume_not_permitted")
        interrupted = !permitted
        resuming = permitted
    }

    fun pause() {
        if (stopped || snapshot().state == "paused") return
        finalizeSegment()
        updateSession(session, owner, "paused", totalBytes.toLong() / 2,
            eventType = "pause", source = "user", reason = "manual_pause")
        interrupted = true
        resuming = false
    }

    fun resume() {
        if (stopped || snapshot().state != "paused") return
        updateSession(session, owner, "resuming", totalBytes.toLong() / 2,
            eventType = "resume_attempt", source = "user", reason = "manual_resume")
        interrupted = false
        resuming = true
    }

    fun stop() {
        if (stopped) return
        finalizeSegment()
        updateSession(session, owner, "stopped", totalBytes.toLong() / 2, eventType = "stop")
        stopped = true
    }
    fun fail() {
        if (stopped) return
        try { finalizeSegment() }
        finally {
            store.updateSession(session, owner, "failed", totalBytes.toLong() / 2,
                eventType = "capture_error", source = "native_observation", reason = "capture_failed")
            stopped = true
        }
    }
    fun resumeFailed() {
        if (stopped || !resuming) return
        updateSession(session, owner, "needs_user_action", totalBytes.toLong() / 2,
            eventType = "capture_error", source = "os_callback", reason = "resume_failed")
        interrupted = true
        resuming = false
    }
    private fun finalizeSegment() {
        val id = current ?: return
        try { store.finish(id) }
        catch (error: Exception) {
            stopped = true
            checkpointFailed = true
            try {
                store.updateSession(session, owner, "failed", totalBytes.toLong() / 2,
                    eventType = "capture_error", source = "native_observation", reason = "finalization_failed")
            } catch (_: Exception) { /* Keep original audio and the prior durable checkpoint. */ }
            throw error
        }
        current = null
        onFinalized?.invoke(id)
    }
}
