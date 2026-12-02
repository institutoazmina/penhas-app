package br.com.penhas.evidence.core

import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import org.json.JSONObject

data class SignedUpload(val endpoint: String, val file: File, val contentType: String = "application/json")

/** Serialize one request per session. Persisted receipts are the only cursor. */
@OptIn(kotlin.io.encoding.ExperimentalEncodingApi::class)
class SignedDelivery(private val store: EvidenceStore, private val journal: SignedJournal, private val session: String,
                     private val checkpoint: (String) -> Unit = {}) {
    val file get() = File(journal.root, "signed-upload.body")
    val retryState get() = SyncRetryState(journal.root)
    fun pendingState(): Map<String, Any>? {
        if (next(journal.records()) == null) return null
        val state = retryState.snapshot().toMutableMap()
        if (state["status"] == "confirmed") state["status"] = "pending"
        return state
    }
    private fun receipt(index: Int) = File(journal.root, "delivery-$index.json")
    private fun next(records: List<SignedRecord>): Int? {
        if (records.isEmpty()) return null
        for (index in 0..records.size) {
            if (!receipt(index).exists()) return index
            val body = receipt(index).readText()
            val fields = JSONObject(body)
            val legacy = index > 0 && !fields.has("bytes") && !fields.has("objectVersion")
            validate(body, records, index, requireStorage = !legacy)
            if (legacy) return index // Re-send exact signed bytes; only a full server receipt advances.
            if (index > 0) audio(records, index)?.takeIf { it.status != "uploaded" }?.let {
                store.confirmSignedAudio(it.id, fields.getString("id"))
            }
        }
        return null
    }
    private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it) }
    private fun audio(records: List<SignedRecord>, index: Int): Evidence? {
        val fields = JSONObject(records[index - 1].payload.toString(Charsets.UTF_8))
        if (fields.getString("type") != "segment") return null
        val ordinal = records.take(index).count { JSONObject(it.payload.toString(Charsets.UTF_8)).getString("type") == "segment" }
        val record = store.list(journal.owner).filter { it.session == session }[ordinal - 1]
        check(record.status in listOf("pending", "uploaded") && record.sha256 == fields.getString("audio_sha256"))
        return record
    }
    fun prepare(endpoint: String): SignedUpload? {
        val records = journal.records()
        val index = next(records) ?: run {
            if (records.isNotEmpty() && retryState.snapshot()["status"] != "confirmed") retryState.reset(confirmed = true)
            return null
        }
        val fields = JSONObject()
        val path: String
        if (index == 0) {
            fields.put("public_key", hex(journal.publicKey))
            path = "/me/audio-capture/v1/keys"
        } else {
            val record = records[index - 1]
            fields.put("payload", record.payload.toString(Charsets.UTF_8)).put("signature", hex(record.signature))
            path = "/me/audio-capture/v1/sessions/$session/records/upload"
            val boundary = "penhas-${java.util.UUID.randomUUID()}"
            FileOutputStream(file).use { out ->
                fun text(value: String) = out.write(value.toByteArray(Charsets.UTF_8))
                for (name in listOf("payload", "signature")) {
                    text("--$boundary\r\nContent-Disposition: form-data; name=\"$name\"\r\n\r\n")
                    text(fields.getString(name)); text("\r\n")
                }
                audio(records, index)?.let {
                    text("--$boundary\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
                    out.write(store.read(it.id)); text("\r\n")
                }
                text("--$boundary--\r\n"); out.fd.sync()
            }
            return SignedUpload(java.net.URI(endpoint).resolve(path).toString(), file,
                "multipart/form-data; boundary=$boundary")
        }
        FileOutputStream(file).use { it.write(fields.toString().toByteArray(Charsets.UTF_8)); it.fd.sync() }
        return SignedUpload(java.net.URI(endpoint).resolve(path).toString(), file)
    }
    fun receive(status: Int, body: String, retryAfterSeconds: Long? = null) {
        try {
            if (status !in 200..299) {
                val expired = status == 400 && runCatching { JSONObject(body).optString("error") == "expired_jwt" }.getOrDefault(false)
                retryState.failure(if (expired) 401 else status, retryAfterSeconds = retryAfterSeconds)
                error("Upload not accepted")
            }
            val records = journal.records()
            val index = checkNotNull(next(records))
            val fields = try { validate(body, records, index) } catch (e: Exception) {
                retryState.failure(status); throw e
            }
            checkpoint("receipt_commit")
            val temp = File(journal.root, "delivery.tmp")
            FileOutputStream(temp).use { it.write(body.toByteArray(Charsets.UTF_8)); it.fd.sync() }
            check(temp.renameTo(receipt(index)))
            checkpoint("audio_confirmation")
            if (index > 0) audio(records, index)?.let { store.confirmSignedAudio(it.id, fields.getString("id")) }
            retryState.reset(confirmed = index == records.size)
        } finally { check(!file.exists() || file.delete()) { "Cannot remove signed upload staging" } }
    }
    private fun validate(body: String, records: List<SignedRecord>, index: Int, requireStorage: Boolean = true): JSONObject {
            val fields = JSONObject(body)
            if (index == 0) {
                require(fields.getString("owner") == journal.owner &&
                    fields.getString("key_id") == hex(MessageDigest.getInstance("SHA-256").digest(journal.publicKey)))
            } else {
                val manifest = JSONObject(records[index - 1].payload.toString(Charsets.UTF_8))
                val segment = manifest.getString("type") == "segment"
                val expectedBytes = if (segment) manifest.getLong("audio_bytes") else records[index - 1].payload.size.toLong()
                if (requireStorage) {
                    require(fields.getLong("bytes") == expectedBytes)
                    if (segment) {
                        val version = fields.getString("objectVersion")
                        require(version.isNotEmpty() && version != "null")
                    } else require(fields.has("objectVersion") && fields.isNull("objectVersion"))
                }
                val id = fields.getString("id")
                java.util.UUID.fromString(id)
                require(fields.getString("session").equals(session, ignoreCase = true) &&
                    fields.getInt("sequence") == index &&
                    fields.getString("sha256") == hex(MessageDigest.getInstance("SHA-256").digest(records[index - 1].payload)))
                fields.getString("receivedAt")
            }
            return fields
    }
}
