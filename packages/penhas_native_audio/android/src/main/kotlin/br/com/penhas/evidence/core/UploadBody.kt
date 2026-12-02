package br.com.penhas.evidence.core

import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.*

data class UploadBody(val file: File, val contentType: String) {
    companion object {
        fun prepare(store: EvidenceStore, id: String, owner: String): UploadBody {
            val r = store.evidence(id)
            require(r.owner == owner && r.status == "pending")
            val audio = store.read(id)
            val hash = MessageDigest.getInstance("SHA-256").digest(audio).joinToString("") { "%02x".format(it) }
            require(hash == r.sha256) { "Original checksum mismatch" }
            val boundary = "Penhas-${UUID.randomUUID()}"
            val file = File(store.audioFile(id).parentFile, "upload.body")
            val time = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }
            FileOutputStream(file).use { out ->
                fun text(s: String) { out.write(s.toByteArray(Charsets.UTF_8)) }
                mapOf("event_id" to r.session, "event_sequence" to r.sequence.toString(),
                    "cliente_created_at" to r.createdAt, "current_time" to time.format(Date()),
                    "capture_protocol" to "native-v1", "sha256" to r.sha256).forEach { (key, value) ->
                    text("--$boundary\r\nContent-Disposition: form-data; name=\"$key\"\r\n\r\n$value\r\n")
                }
                text("--$boundary\r\nContent-Disposition: form-data; name=\"media\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
                out.write(audio); text("\r\n--$boundary--\r\n"); out.fd.sync()
            }
            return UploadBody(file, "multipart/form-data; boundary=$boundary")
        }
    }
}
