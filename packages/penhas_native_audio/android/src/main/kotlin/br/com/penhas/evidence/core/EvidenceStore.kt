package br.com.penhas.evidence.core

import org.json.JSONObject
import org.json.JSONArray

import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.*

data class Evidence(
    val id: String, val owner: String, val session: String, val sequence: Int,
    val sampleRate: Int, val createdAt: String, val status: String,
    val recovered: Boolean = false, val sha256: String = "", val receipt: String = "",
    val encrypted: Boolean = false
)

data class SessionEvent(
    val id: String, val sequence: Int, val type: String, val source: String,
    val reason: String, val declaredAt: String, val monotonicNs: Long, val capturedFrames: Long,
    val audioEndAt: String? = null
)

data class SessionGap(val start: String, val end: String? = null, val bounds: String = "estimated")
data class RecoveryIssue(val resource: String, val reason: String, val observedAt: String)

data class SessionState(
    val id: String, val owner: String, val sampleRate: Int,
    val startedAt: String, val updatedAt: String, val state: String,
    val capturedFrames: Long = 0, val events: List<SessionEvent> = emptyList(),
    val clockIdentity: String? = null, val checkpointMonotonicNs: Long? = null
) {
    val elapsedMs: Long get() = capturedFrames * 1000 / sampleRate
    val gaps: List<SessionGap> get() {
        val result = mutableListOf<SessionGap>()
        events.forEach { event ->
            if (event.type in listOf("interruption_begin", "pause", "recovery")) {
                if (result.isEmpty() || result.last().end != null) result.add(SessionGap(event.audioEndAt ?: event.declaredAt))
            } else if (event.type == "resume" && result.isNotEmpty() && result.last().end == null) {
                result[result.lastIndex] = result.last().copy(end = event.declaredAt)
            }
        }
        return result
    }
}

/** All instances in a process share a lock; no uploader ever deletes original audio. */
class EvidenceStore(val root: File, private val beforeWrite: (String) -> Unit = {},
    private val clockIdentity: String = processClockIdentity,
    private val monotonicNow: () -> Long = { System.nanoTime() - processClockOrigin },
    private val encryptionKey: (() -> ByteArray)? = null,
    private val signedJournal: ((String, String) -> SignedJournal)? = null,
    private val appVersion: String = "unknown", private val osVersion: String = "unknown") {
    private fun manifestFields(session: String, type: String, declaredAt: String, source: String, reason: String) =
        JSONObject().put("session_id", session).put("type", type).put("declared_at", declaredAt.take(19) + "Z")
            .put("source", source).put("reason", reason).put("clock_identity", clockIdentity).put("monotonic_ns", monotonicNow())
            .put("app_version", appVersion).put("os_version", osVersion)
    companion object {
        private val lock = Any()
        private val processClockIdentity = UUID.randomUUID().toString()
        private val processClockOrigin = System.nanoTime()
    }
    init { check(root.mkdirs() || root.isDirectory) }

    fun recoveryIssues(): List<RecoveryIssue> = synchronized(lock) {
        val file = File(root, "recovery-issues.json")
        if (!file.exists()) return@synchronized emptyList()
        val items = JSONArray(file.readText())
        (0 until items.length()).map {
            val item = items.getJSONObject(it)
            RecoveryIssue(item.getString("resource"), item.getString("reason"), item.getString("observedAt"))
        }
    }

    fun warningHistory(owner: String): List<Map<String, String>> = synchronized(lock) {
        sessions(owner).flatMap { it.events }.filter { it.type == "recovery_warning" }
            .sortedByDescending { it.declaredAt }
            .map { mapOf("reason" to it.reason, "observedAt" to it.declaredAt) }
    }

    fun hasUnattributedDiagnostics(): Boolean = recoveryIssues().any { it.reason == "metadata_unreadable" }

    private fun reportRecoveryIssue(resource: String, reason: String) {
        val issues = recoveryIssues()
        if (issues.any { it.resource == resource && it.reason == reason }) return
        val json = JSONArray((issues + RecoveryIssue(resource, reason, timestamp())).map {
            JSONObject().put("resource", it.resource).put("reason", it.reason).put("observedAt", it.observedAt)
        })
        val file = File(root, "recovery-issues.json")
        val tmp = File(root, "recovery-issues.tmp")
        FileOutputStream(tmp).use { it.write(json.toString().toByteArray(Charsets.UTF_8)); it.fd.sync() }
        check(tmp.renameTo(file))
    }

    private fun isolatedEvidence(id: String): Evidence? {
        return try { evidence(id) } catch (_: Exception) {
            reportRecoveryIssue(id, "metadata_unreadable")
            null
        }
    }

    private fun reportSessionWarning(record: Evidence, reason: String) {
        if (transitionFile(record.session).exists()) {
            reportRecoveryIssue(record.session, "signed_transition_uncertain")
            return
        }
        val state = try { session(record.session, record.owner) } catch (_: Exception) { return }
        if (state.events.any { it.type == "recovery_warning" && it.reason == reason }) return
        updateSession(state.id, state.owner, state.state, state.capturedFrames,
            eventType = "recovery_warning", source = "recovery_inference", reason = reason)
    }

    fun session(id: String, owner: String): SessionState = synchronized(lock) {
        val json = JSONObject(sessionFile(id).readText())
        require(json.getString("owner") == owner)
        val events = json.optJSONArray("auditEvents") ?: JSONArray()
        SessionState(id, owner, json.getInt("sampleRate"), json.getString("startedAt"),
            json.getString("updatedAt"), json.getString("state"), json.getLong("capturedFrames"),
            (0 until events.length()).map { index ->
                val event = events.getJSONObject(index)
                SessionEvent(event.getString("id"), event.getInt("sequence"), event.getString("type"),
                    event.getString("source"), event.getString("reason"), event.getString("declaredAt"),
                    event.getLong("monotonicNs"), event.getLong("capturedFrames"),
                    if (event.has("audioEndAt") && !event.isNull("audioEndAt")) event.getString("audioEndAt") else null)
            },
            if (json.has("clockIdentity") && !json.isNull("clockIdentity")) json.getString("clockIdentity") else null,
            if (json.has("checkpointMonotonicNs") && !json.isNull("checkpointMonotonicNs")) json.getLong("checkpointMonotonicNs") else null)
    }

    fun sessions(owner: String): List<SessionState> = synchronized(lock) {
        allSessions().filter { it.owner == owner }.sortedWith(compareBy({ it.startedAt }, { it.id }))
    }

    fun pendingAudit(owner: String): List<AuditUpload> = synchronized(lock) {
        sessions(owner).flatMap { session ->
            session.events.filter { !File(root, "audit-receipt-${it.id}.json").exists() }
                .map { AuditUpload(session.id, it) }
        }
    }

    fun receiveAudit(upload: AuditUpload, status: Int, body: String) = synchronized(lock) {
        if (status !in 200..299) return@synchronized
        val json = try { JSONObject(body) } catch (_: Exception) { return@synchronized }
        if (json.optString("id") != upload.event.id || json.optString("session") != upload.session ||
            json.optInt("sequence") != upload.event.sequence || json.optString("sha256") != upload.sha256 ||
            json.optString("receivedAt").isEmpty()) return@synchronized
        val file = File(root, "audit-receipt-${upload.event.id}.json")
        val temp = File(root, "${file.name}.tmp")
        FileOutputStream(temp).use { it.write(body.toByteArray(Charsets.UTF_8)); it.fd.sync() }
        check(temp.renameTo(file))
    }

    private fun allSessions(): List<SessionState> =
        root.listFiles().orEmpty().filter { it.name.startsWith("session-") && it.extension == "json" }
            .mapNotNull {
                try {
                    val json = JSONObject(it.readText())
                    session(json.getString("id"), json.getString("owner"))
                } catch (_: Exception) {
                    reportRecoveryIssue(it.name, "metadata_unreadable")
                    null
                }
            }

    internal fun beginSession(id: String, owner: String, sampleRate: Int) = synchronized(lock) {
        encryptionKey?.let { require(it().size == 32) { "Encryption key unavailable" } }
        signedJournal?.invoke(owner, id)
        require(owner.isNotEmpty() && !sessionFile(id).exists())
        val now = timestamp()
        saveSession(SessionState(id, owner, sampleRate, now, now, "starting",
            clockIdentity = clockIdentity, checkpointMonotonicNs = monotonicNow()))
        updateSession(id, owner, "starting", 0, eventType = "start", source = "user", reason = "capture_requested")
    }

    internal fun updateSession(id: String, owner: String, state: String, capturedFrames: Long,
        eventType: String? = null, source: String = "user", reason: String = "unknown") = synchronized(lock) {
        val previous = session(id, owner)
        val transition = transitionFile(id)
        check(!transition.exists()) { "Signed transition requires reconciliation" }
        val now = timestamp()
        val monotonic = monotonicNow()
        val events = if (eventType == null) previous.events else previous.events + SessionEvent(
            UUID.randomUUID().toString(), previous.events.size + 1, eventType, source, reason,
            now, monotonic, capturedFrames,
            if (eventType in listOf("interruption_begin", "pause", "recovery")) previous.updatedAt else null)
        if (eventType != null && signedJournal != null) {
            val event = events.last()
            val fields = manifestFields(id, eventType, now, source, reason)
                .put("captured_frames", capturedFrames)
                .put("monotonic_ns", monotonic)
                .put("audio_end_at", event.audioEndAt?.let { it.take(19) + "Z" } ?: "unknown")
                .put("gap_bounds", if (event.audioEndAt == null) "not_applicable" else "estimated")
            FileOutputStream(transition).use {
                it.write(fields.toString().toByteArray(Charsets.UTF_8)); it.fd.sync()
            }
            try { signedJournal.invoke(owner, id).commit(fields) }
            catch (error: Exception) {
                saveSession(previous.copy(state = "failed", capturedFrames = capturedFrames, updatedAt = now, events = events))
                throw error
            }
        }
        saveSession(previous.copy(state = state, capturedFrames = capturedFrames, updatedAt = now, events = events,
            clockIdentity = clockIdentity, checkpointMonotonicNs = monotonic))
        if (transition.exists()) {
            beforeWrite("transition_cleanup")
            check(transition.delete())
        }
    }

    private fun timestamp() = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
        .apply { timeZone = TimeZone.getTimeZone("UTC") }.format(Date())

    private fun sessionFile(id: String): File {
        require(UUID.fromString(id).toString().equals(id, ignoreCase = true))
        return File(root, "session-${id.lowercase(Locale.ROOT)}.json")
    }
    private fun transitionFile(id: String): File {
        UUID.fromString(id)
        return File(root, "session-${id.lowercase(Locale.ROOT)}.transition")
    }

    private fun saveSession(value: SessionState) {
        beforeWrite("session")
        val file = sessionFile(value.id)
        val tmp = File(root, "${file.name}.tmp")
        val json = JSONObject().put("id", value.id).put("owner", value.owner)
            .put("sampleRate", value.sampleRate).put("startedAt", value.startedAt)
            .put("updatedAt", value.updatedAt).put("state", value.state)
            .put("capturedFrames", value.capturedFrames)
            .put("clockIdentity", value.clockIdentity).put("checkpointMonotonicNs", value.checkpointMonotonicNs)
            .put("auditEvents", JSONArray(value.events.map {
                JSONObject().put("id", it.id).put("sequence", it.sequence).put("type", it.type)
                    .put("source", it.source).put("reason", it.reason).put("declaredAt", it.declaredAt)
                    .put("monotonicNs", it.monotonicNs).put("capturedFrames", it.capturedFrames)
                    .put("audioEndAt", it.audioEndAt)
            }))
        FileOutputStream(tmp).use { it.write(json.toString().toByteArray(Charsets.UTF_8)); it.fd.sync() }
        check(tmp.renameTo(file))
    }

    fun begin(owner: String, session: String, sequence: Int, sampleRate: Int): String = synchronized(lock) {
        UUID.fromString(session)
        require(owner.isNotEmpty() && sequence in 1..1000 && sampleRate in 8000..192000)
        val id = UUID.randomUUID().toString()
        check(directory(id).mkdirs())
        val time = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }
        save(Evidence(id, owner, session, sequence, sampleRate, time.format(Date()), "recording"))
        FileOutputStream(File(directory(id), "capture.part")).use { it.write(header(0, sampleRate)); it.fd.sync() }
        id
    }

    fun append(id: String, pcm: ByteArray) = synchronized(lock) {
        require(pcm.size % 2 == 0 && evidence(id).status == "recording")
        RandomAccessFile(File(directory(id), "capture.part"), "rw").use { file ->
            val committedLength = file.length()
            file.seek(committedLength)
            val marker = File(directory(id), "write-in-progress")
            check(!marker.exists()) { "Uncertain audio write" }
            FileOutputStream(marker).use { it.write(committedLength.toString().toByteArray()); it.fd.sync() }
            try {
                beforeWrite("audio")
                file.write(pcm)
                file.fd.sync()
                check(marker.delete())
            } catch (error: Exception) {
                beforeWrite("rollback")
                file.setLength(committedLength)
                file.fd.sync()
                check(marker.delete())
                throw error
            }
        }
    }

    fun finish(id: String) = synchronized(lock) {
        check(!File(directory(id), "write-in-progress").exists()) { "Uncertain audio write" }
        beforeWrite("finalize")
        val record = evidence(id)
        check(!transitionFile(record.session).exists()) { "Signed transition requires reconciliation" }
        val marker = File(directory(id), "finalization-in-progress")
        check(!marker.exists()) { "Uncertain finalization" }
        FileOutputStream(marker).use { it.write("uncertain".toByteArray()); it.fd.sync() }
        val part = File(directory(id), "capture.part")
        val final = audioFile(id)
        if (part.exists()) {
            RandomAccessFile(part, "rw").use {
                require(it.length() > 44 && it.length() < Int.MAX_VALUE)
                val bytes = ((it.length() - 44) / 2 * 2).toInt()
                it.setLength((bytes + 44).toLong())
                it.seek(0); it.write(header(bytes, record.sampleRate)); it.fd.sync()
            }
            beforeWrite("rename")
            check(part.renameTo(final))
        }
        val hash = MessageDigest.getInstance("SHA-256")
        final.inputStream().use { input ->
            val buffer = ByteArray(65536)
            while (true) { val n = input.read(buffer); if (n < 0) break; hash.update(buffer, 0, n) }
        }
        beforeWrite("finalize_metadata")
        var encrypted = record.encrypted
        if (encryptionKey != null) {
            val bytes = encryptionKey.invoke()
            require(bytes.size == 32) { "AES-256 requires a 32-byte key" }
            val key = javax.crypto.spec.SecretKeySpec(bytes, "AES")
            val nonce = ByteArray(12).also { java.security.SecureRandom().nextBytes(it) }
            val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(javax.crypto.Cipher.ENCRYPT_MODE, key, javax.crypto.spec.GCMParameterSpec(128, nonce))
            cipher.updateAAD(associatedData(record))
            val original = final.readBytes()
            val sealed = "PENC1".toByteArray(Charsets.UTF_8) + nonce + cipher.doFinal(original)
            val temp = File(directory(id), "encrypted.tmp")
            FileOutputStream(temp).use { it.write(sealed); it.fd.sync() }
            val destination = File(directory(id), "audio.penc")
            check(temp.renameTo(destination))
            check(decrypt(destination.readBytes(), record, bytes).contentEquals(original))
            encrypted = true
        }
        val originalHash = hash.digest().joinToString("") { "%02x".format(it) }
        if (signedJournal != null) {
            val fields = manifestFields(record.session, "segment", timestamp(), "native_observation", "finalized")
                .put("audio_sha256", originalHash).put("audio_bytes", final.length())
                .put("container", "wav").put("codec", "pcm_s16le").put("sample_rate", record.sampleRate)
                .put("channels", 1).put("frames", (final.length() - 44) / 2)
                .put("started_at", record.createdAt.take(19) + "Z").put("ended_at", timestamp().take(19) + "Z")
            signedJournal.invoke(record.owner, record.session).commit(fields)
        }
        save(record.copy(status = "pending", sha256 = originalHash,
            encrypted = encrypted))
        if (encrypted) check(final.delete())
        check(marker.delete())
    }

    fun list(owner: String): List<Evidence> = synchronized(lock) {
        root.listFiles().orEmpty().filter { it.isDirectory && runCatching { UUID.fromString(it.name) }.isSuccess }
            .mapNotNull { isolatedEvidence(it.name) }
            .filter { it.owner == owner }.sortedWith(compareBy({ it.session }, { it.sequence }))
    }
    fun read(id: String): ByteArray = synchronized(lock) {
        val record = evidence(id)
        val file = File(directory(id), "audio.penc")
        if (record.encrypted || file.exists()) {
            val key = checkNotNull(encryptionKey) { "Encryption key unavailable" }.invoke()
            decrypt(file.readBytes(), record, key)
        } else audioFile(id).readBytes()
    }

    private fun associatedData(record: Evidence) =
        "PENC1|${record.id}|${record.session}|${record.sequence}|${record.owner}".toByteArray(Charsets.UTF_8)

    private fun decrypt(bytes: ByteArray, record: Evidence, key: ByteArray): ByteArray {
        require(key.size == 32 && bytes.size >= 33 &&
            bytes.copyOfRange(0, 5).contentEquals("PENC1".toByteArray(Charsets.UTF_8)))
        val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(javax.crypto.Cipher.DECRYPT_MODE, javax.crypto.spec.SecretKeySpec(key, "AES"),
            javax.crypto.spec.GCMParameterSpec(128, bytes.copyOfRange(5, 17)))
        cipher.updateAAD(associatedData(record))
        return cipher.doFinal(bytes.copyOfRange(17, bytes.size))
    }
    fun receiveUpload(id: String, status: Int, body: String) = synchronized(lock) {
        clearStaging(id)
        val record = evidence(id)
        if (record.status != "pending" || status !in 200..299) return@synchronized
        val json = try { JSONObject(body) } catch (_: Exception) { return@synchronized }
        val receipt = json.optJSONObject("data")?.optLong("id", 0) ?: 0
        if (json.optInt("success") == 1 && receipt > 0 &&
            json.optJSONObject("data")?.optString("original_sha256") == record.sha256) {
            save(record.copy(status = "uploaded", receipt = receipt.toString()))
        }
    }
    fun clearStaging(id: String) = synchronized(lock) {
        val file = if (id.startsWith("audit:")) {
            UUID.fromString(id.removePrefix("audit:"))
            File(root, "$id.body")
        } else File(directory(id), "upload.body")
        check(!file.exists() || file.delete()) { "Cannot remove upload staging" }
    }

    fun auditQueue(owner: String): List<Map<String, Any>> = synchronized(lock) {
        val audioSessions = list(owner).map { it.session }.toSet()
        sessions(owner).filter { it.id !in audioSessions }.mapNotNull { session ->
            val state = try {
                delivery(owner, session.id)?.pendingState() ?: return@mapNotNull null
            } catch (_: Exception) {
                mapOf("status" to "action_required", "reason" to "local_state")
            }
            mapOf("id" to "signed:${session.id}", "session" to session.id, "kind" to "audit",
                "status" to "pending", "syncStatus" to (state["status"] ?: "pending"),
                "syncReason" to (state["reason"] ?: ""), "nextRetryAtMs" to (state["nextRetryAtMs"] ?: 0L))
        }
    }

    fun cleanupStaging(activeIDs: Set<String>) = synchronized(lock) {
        fun ownedDirectory(file: File): Boolean {
            val parent = file.parentFile ?: return false
            return file.isDirectory && file.canonicalFile == File(parent.canonicalFile, file.name)
        }
        val signedRoot = File(root, "signed")
        if (ownedDirectory(signedRoot)) {
            val active = activeIDs.map { it.lowercase() }.toSet()
            signedRoot.listFiles().orEmpty().filter { it.name.matches(Regex("[0-9a-f]{64}")) && ownedDirectory(it) }
                .forEach { scope ->
                    scope.listFiles().orEmpty().filter {
                        runCatching { UUID.fromString(it.name) }.isSuccess && ownedDirectory(it)
                    }.forEach { session ->
                        if ("signed:${session.name.lowercase()}" !in active) {
                            val body = File(session, "signed-upload.body")
                            check(!body.exists() || body.delete()) { "Cannot remove signed upload staging" }
                        }
                    }
                }
        }
        root.listFiles().orEmpty().forEach { entry ->
            val name = entry.name
            if (entry.isDirectory && runCatching { UUID.fromString(name) }.isSuccess && name !in activeIDs) {
                clearStaging(name)
            } else if (name.startsWith("audit:") && name.endsWith(".body")) {
                val id = name.removeSuffix(".body")
                if (id !in activeIDs) clearStaging(id)
            }
        }
    }
    /** Only before capture starts, never while a live writer owns a segment. */
    private fun migratePlaintext(record: Evidence) {
        val provider = encryptionKey ?: return
        val originalFile = audioFile(record.id)
        if (!originalFile.exists()) return
        val original = originalFile.readBytes()
        require(java.security.MessageDigest.getInstance("SHA-256").digest(original)
            .joinToString("") { "%02x".format(it) } == record.sha256)
        val key = provider()
        require(key.size == 32)
        val destination = File(directory(record.id), "audio.penc")
        if (!destination.exists()) {
            check(!record.encrypted)
            val nonce = ByteArray(12).also { java.security.SecureRandom().nextBytes(it) }
            val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(javax.crypto.Cipher.ENCRYPT_MODE, javax.crypto.spec.SecretKeySpec(key, "AES"),
                javax.crypto.spec.GCMParameterSpec(128, nonce))
            cipher.updateAAD(associatedData(record))
            val temp = File(directory(record.id), "encrypted.tmp")
            FileOutputStream(temp).use {
                it.write("PENC1".toByteArray(Charsets.UTF_8) + nonce + cipher.doFinal(original)); it.fd.sync()
            }
            check(temp.renameTo(destination))
        }
        java.io.RandomAccessFile(destination, "rw").use { it.fd.sync() }
        check(decrypt(destination.readBytes(), record, key).contentEquals(original))
        beforeWrite("migration_metadata")
        save(record.copy(encrypted = true))
        beforeWrite("migration_cleanup")
        check(originalFile.delete())
    }

    fun recover() = synchronized(lock) {
        root.listFiles().orEmpty().filter { it.isDirectory && runCatching { UUID.fromString(it.name) }.isSuccess }.forEach { folder ->
            var record = isolatedEvidence(folder.name) ?: return@forEach
            if (File(folder, "finalization-in-progress").exists()) {
                reportRecoveryIssue(record.id, "finalization_uncertain")
                reportSessionWarning(record, "finalization_uncertain")
                return@forEach
            }
            if (record.status in listOf("pending", "uploaded", "inaccessible")) {
                try {
                    migratePlaintext(record)
                    record = evidence(record.id)
                } catch (_: Exception) {
                    reportSessionWarning(record, "encryption_migration_deferred")
                    return@forEach
                }
            }
            if (record.encrypted && record.status in listOf("pending", "uploaded", "inaccessible")) {
                val accessible = runCatching { read(record.id) }.isSuccess
                if (accessible) {
                    if (record.status == "inaccessible") {
                        save(record.copy(status = if (record.receipt.isEmpty()) "pending" else "uploaded"))
                    }
                } else {
                    save(record.copy(status = "inaccessible"))
                    val state = runCatching { session(record.session, record.owner) }.getOrNull()
                    if (state != null && state.state != "needs_user_action") {
                        updateSession(state.id, state.owner, "needs_user_action", state.capturedFrames)
                    }
                    reportSessionWarning(record, "encrypted_audio_inaccessible")
                }
                return@forEach
            }
            if (record.status == "recording") {
                save(record.copy(recovered = true))
                try { finish(record.id) }
                catch (_: Exception) {
                    save(record.copy(recovered = true, status = "interrupted"))
                    reportRecoveryIssue(record.id, "audio_unrecoverable")
                    reportSessionWarning(record, "audio_unrecoverable")
                }
            }
        }
        allSessions().forEach { value ->
            if (transitionFile(value.id).exists()) {
                saveSession(value.copy(state = "needs_user_action"))
                reportRecoveryIssue(value.id, "signed_transition_uncertain")
                return@forEach
            }
            if (value.state !in listOf("starting", "recording", "resuming", "interrupted", "paused")) return@forEach
            val frames = list(value.owner).filter { it.session == value.id && it.status != "interrupted" }.sumOf {
                maxOf(0L, read(it.id).size.toLong() - 44) / 2
            }
            updateSession(value.id, value.owner, "needs_user_action", frames,
                eventType = "recovery", source = "recovery_inference", reason = when {
                    value.clockIdentity == null -> "clock_identity_unknown"
                    value.clockIdentity != clockIdentity -> "monotonic_clock_epoch_changed"
                    value.checkpointMonotonicNs != null && monotonicNow() < value.checkpointMonotonicNs ->
                        "monotonic_clock_discontinuity"
                    else -> "unknown"
                })
        }
    }
    fun audioFile(id: String) = File(directory(id), "audio.wav")
    internal fun confirmSignedAudio(id: String, receipt: String) = synchronized(lock) {
        save(evidence(id).copy(status = "uploaded", receipt = receipt))
    }
    fun delivery(owner: String, session: String): SignedDelivery? = synchronized(lock) {
        signedJournal?.let { SignedDelivery(this, it(owner, session), session) }
    }
    fun evidence(id: String): Evidence = synchronized(lock) {
        val p = Properties().apply { File(directory(id), "metadata.properties").inputStream().use { load(it) } }
        Evidence(id, p.getProperty("owner"), p.getProperty("session"), p.getProperty("sequence").toInt(),
            p.getProperty("sampleRate").toInt(), p.getProperty("createdAt"),
            if (File(directory(id), "finalization-in-progress").exists()) "interrupted" else p.getProperty("status"),
            p.getProperty("recovered", "false").toBoolean(), p.getProperty("sha256", ""), p.getProperty("receipt", ""),
            p.getProperty("encrypted", "false").toBoolean())
    }
    private fun save(r: Evidence) {
        val p = Properties().apply {
            setProperty("owner", r.owner); setProperty("session", r.session); setProperty("sequence", r.sequence.toString())
            setProperty("sampleRate", r.sampleRate.toString()); setProperty("createdAt", r.createdAt)
            setProperty("status", r.status); setProperty("recovered", r.recovered.toString())
            setProperty("sha256", r.sha256); setProperty("receipt", r.receipt)
            setProperty("encrypted", r.encrypted.toString())
        }
        val tmp = File(directory(r.id), "metadata.tmp")
        FileOutputStream(tmp).use { p.store(it, null); it.fd.sync() }
        check(tmp.renameTo(File(directory(r.id), "metadata.properties")))
    }
    private fun directory(id: String): File {
        require(UUID.fromString(id).toString().equals(id, ignoreCase = true))
        return File(root, id)
    }
    private fun header(bytes: Int, rate: Int): ByteArray = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN).apply {
        put("RIFF".toByteArray()); putInt(bytes + 36); put("WAVEfmt ".toByteArray()); putInt(16)
        putShort(1); putShort(1); putInt(rate); putInt(rate * 2); putShort(2); putShort(16)
        put("data".toByteArray()); putInt(bytes)
    }.array()
}
