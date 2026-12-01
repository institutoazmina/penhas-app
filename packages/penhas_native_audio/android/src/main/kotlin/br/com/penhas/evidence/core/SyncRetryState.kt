package br.com.penhas.evidence.core

import java.io.File
import java.io.FileOutputStream
import org.json.JSONObject

/** Caller serializes access per session. No credential material is persisted. */
class SyncRetryState(private val root: File, private val checkpoint: () -> Unit = {}) {
    private val file get() = File(root, "sync-state.json")
    fun snapshot(): Map<String, Any> {
        if (!file.exists()) return mapOf("status" to "pending", "reason" to "", "attempts" to 0, "nextRetryAtMs" to 0L)
        val json = JSONObject(file.readText())
        val status = json.getString("status")
        val attempts = json.getInt("attempts")
        val next = json.getLong("nextRetryAtMs")
        require(status in listOf("pending", "confirmed", "waiting_retry", "action_required") && attempts in 0..10 && next >= 0)
        return mapOf("status" to status, "reason" to json.getString("reason"), "attempts" to attempts, "nextRetryAtMs" to next)
    }
    private fun save(state: Map<String, Any>) {
        root.mkdirs()
        val temporary = File(root, "sync-state.tmp")
        FileOutputStream(temporary).use { it.write(JSONObject(state).toString().toByteArray()); it.fd.sync() }
        checkpoint()
        check(temporary.renameTo(file))
    }
    fun failure(status: Int, nowMs: Long = System.currentTimeMillis(), retryAfterSeconds: Long? = null) {
        val old = snapshot()
        if (old["status"] == "action_required") return
        val attempts = minOf(10, (old["attempts"] as Int) + 1)
        val blocked = status in 200..299 || status in listOf(400, 401, 403, 404, 409, 413, 422)
        val reason = when { status in listOf(401, 403) -> "credentials"; status in 200..299 -> "invalid_receipt"
            blocked -> "http_error"; else -> "transport" }
        save(mapOf("status" to if (blocked) "action_required" else "waiting_retry", "reason" to reason,
            "attempts" to attempts, "nextRetryAtMs" to if (blocked) 0L else nowMs + maxOf(
                minOf(21600000L, (1L shl attempts) * 30000L),
                if (status in listOf(429, 503)) (retryAfterSeconds ?: 0).coerceIn(0, 86400) * 1000L else 0)))
    }
    fun reset(confirmed: Boolean = false) = save(mapOf("status" to if (confirmed) "confirmed" else "pending",
        "reason" to "", "attempts" to 0, "nextRetryAtMs" to 0L))
}
