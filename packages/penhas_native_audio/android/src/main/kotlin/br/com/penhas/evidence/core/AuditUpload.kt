package br.com.penhas.evidence.core

import org.json.JSONObject
import java.net.URI
import java.security.MessageDigest

data class AuditUpload(val session: String, val event: SessionEvent) {
    // Fixed ASCII field names and values; sorted JSON matches the ingestion digest.
    val data: ByteArray get() = sortedMapOf<String, Any>(
        "id" to event.id, "sequence" to event.sequence, "type" to event.type,
        "source" to event.source, "reason" to event.reason, "declaredAt" to event.declaredAt,
        "monotonicNs" to event.monotonicNs, "capturedFrames" to event.capturedFrames,
    ).apply { event.audioEndAt?.let { put("audioEndAt", it) } }.entries.joinToString(",", "{", "}") {
        JSONObject.quote(it.key) + ":" + if (it.value is String) JSONObject.quote(it.value as String) else it.value.toString()
    }.toByteArray(Charsets.UTF_8)

    val sha256: String get() = MessageDigest.getInstance("SHA-256").digest(data).joinToString("") { "%02x".format(it) }
    fun endpoint(audioEndpoint: String): String {
        val uri = URI(audioEndpoint)
        return URI(uri.scheme, null, uri.host, uri.port,
            "/me/audio-capture/v1/sessions/$session/events", null, null).toString()
    }
}
