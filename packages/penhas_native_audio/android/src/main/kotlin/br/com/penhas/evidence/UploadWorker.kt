package br.com.penhas.evidence

import android.content.Context
import androidx.work.*
import br.com.penhas.evidence.core.*
import java.io.File
import java.util.concurrent.TimeUnit
import org.json.JSONObject

internal fun evidenceStore(context: Context): EvidenceStore {
    val root = File(context.noBackupFilesDir, "penhas-evidence")
    return EvidenceStore(root, encryptionKey = { EvidenceKey.load(root) }, signedJournal = { owner, session ->
        java.util.UUID.fromString(session)
        val scope = java.security.MessageDigest.getInstance("SHA-256").digest(owner.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        val keyRoot = File(root, "signed/$scope")
        val key = EvidenceSigningKey.load(keyRoot, owner)
        key.journal(File(keyRoot, session), owner)
    }, appVersion = context.packageManager.getPackageInfo(context.packageName, 0).versionName ?: "unknown",
        osVersion = android.os.Build.VERSION.SDK_INT.toString())
}

open class UploadWorker @JvmOverloads constructor(
    context: Context,
    parameters: WorkerParameters,
    private val storeProvider: (Context) -> EvidenceStore = ::evidenceStore,
    private val credentials: (Context) -> JSONObject? = Credentials::load,
    private val send: (String, String, UploadBody) -> UploadResponse = HttpUpload::send,
) : Worker(context, parameters) {
    override fun doWork(): Result {
        val id = inputData.getString("id") ?: return Result.failure()
        val store = storeProvider(applicationContext)
        synchronized(stagingLock) {
            if (!activeUploads.add(id)) return Result.retry()
        }
        return try {
            try {
                val config = credentials(applicationContext) ?: return Result.success()
                when {
                    id.startsWith(SIGNED_PREFIX) -> uploadSigned(store, id.removePrefix(SIGNED_PREFIX), config)
                    id.startsWith("audit:") -> uploadAudit(store, id, config)
                    else -> uploadAudio(store, id, config)
                }
            } finally {
                synchronized(stagingLock) {
                    try { if (!id.startsWith(SIGNED_PREFIX)) store.clearStaging(id) } finally {
                        activeUploads.remove(id)
                        store.cleanupStaging(activeUploads.toSet())
                    }
                }
            }
        } catch (_: Exception) { Result.retry() }
    }

    private fun uploadSigned(store: EvidenceStore, session: String, config: JSONObject): Result {
        val owner = config.getString("owner")
        if (store.sessions(owner).none { it.id == session }) return Result.success()
        val delivery = store.delivery(owner, session) ?: return Result.failure()
        val state = delivery.retryState.snapshot()
        if (state["status"] == "action_required") return Result.failure()
        if ((state["nextRetryAtMs"] as Long) > System.currentTimeMillis()) return Result.retry()
        try {
            return sendSigned(delivery, session, owner, config)
        } catch (_: Exception) {
            val current = delivery.retryState.snapshot()
            if (current["status"] != "action_required" &&
                (current["nextRetryAtMs"] as Long) <= System.currentTimeMillis()) delivery.retryState.failure(0)
            return if (delivery.retryState.snapshot()["status"] == "action_required") Result.failure() else Result.retry()
        } finally {
            check(!delivery.file.exists() || delivery.file.delete()) { "Cannot remove signed upload staging" }
            NativeRuntime.emit(mapOf("type" to "signedUpload", "session" to session))
        }
    }

    private fun sendSigned(delivery: SignedDelivery, session: String, owner: String, config: JSONObject): Result {
        while (true) {
            val current = credentials(applicationContext)
            if (isStopped || current == null || current.optString("owner") != owner ||
                current.optString("endpoint") != config.getString("endpoint")) return Result.success()
            val upload = delivery.prepare(current.getString("endpoint")) ?: return Result.success()
            val response = send(upload.endpoint, current.getString("token"), UploadBody(upload.file, upload.contentType))
            delivery.receive(response.status, response.body, response.retryAfterSeconds)
            NativeRuntime.emit(mapOf("type" to "signedUpload", "session" to session, "status" to "confirmed"))
        }
    }

    private fun uploadAudit(store: EvidenceStore, id: String, config: JSONObject): Result {
        val upload = store.pendingAudit(config.getString("owner"))
            .firstOrNull { "audit:${it.event.id}" == id } ?: return Result.success()
        val file = File(store.root, "$id.body")
        java.io.FileOutputStream(file).use { it.write(upload.data); it.fd.sync() }
        val response = send(upload.endpoint(config.getString("endpoint")),
            config.getString("token"), UploadBody(file, "application/json"))
        store.receiveAudit(upload, response.status, response.body)
        val pending = store.pendingAudit(config.getString("owner")).any { it.event.id == upload.event.id }
        NativeRuntime.emit(mapOf("type" to "auditUpload", "id" to upload.event.id,
            "status" to if (pending) "pending" else "confirmed", "httpStatus" to response.status))
        return if (!pending) { store.clearStaging(id); Result.success() }
            else if (response.status in listOf(400, 401, 403, 404, 409, 413, 422)) Result.failure()
            else Result.retry()
    }

    private fun uploadAudio(store: EvidenceStore, id: String, config: JSONObject): Result {
        val record = store.evidence(id)
        if (record.owner != config.getString("owner") || record.status != "pending") return Result.success()
        val body = UploadBody.prepare(store, id, record.owner)
        val response = send(config.getString("endpoint"), config.getString("token"), body)
        val status = response.status
        store.receiveUpload(id, status, response.body)
        NativeRuntime.emit(mapOf("type" to "upload", "id" to id, "status" to store.evidence(id).status, "httpStatus" to status))
        return if (store.evidence(id).status == "uploaded") {
            store.clearStaging(id) // Only the disposable multipart envelope, never audio.wav.
            Result.success()
        } else if (status in listOf(400, 401, 403, 404, 413, 422)) Result.failure()
        else Result.retry()
    }

    companion object {
        private const val SIGNED_PREFIX = "signed:"
        private val stagingLock = Any()
        private val activeUploads = mutableSetOf<String>()
        fun cleanupOrphanStaging(context: Context) = synchronized(stagingLock) {
            evidenceStore(context).cleanupStaging(activeUploads.toSet())
        }
        fun enqueue(context: Context, id: String) {
            val resolved = if (!id.contains(":")) {
                "signed:${evidenceStore(context).evidence(id).session}"
            } else id
            val request = OneTimeWorkRequestBuilder<UploadWorker>()
                .setInputData(workDataOf("id" to resolved))
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
                .addTag("penhas-evidence-upload").build()
            WorkManager.getInstance(context).enqueueUniqueWork("penhas-evidence-$resolved", ExistingWorkPolicy.KEEP, request)
        }
        fun reconcile(context: Context, reset: Boolean = false) {
            reconcile(context, reset, evidenceStore(context), Credentials.load(context))
        }
        internal fun reconcile(context: Context, reset: Boolean, store: EvidenceStore, config: JSONObject?) {
            cleanupOrphanStaging(context)
            if (config == null) return
            val owner = config.getString("owner")
            store.sessions(owner)
                .forEach {
                    if (reset) store.delivery(owner, it.id)?.retryState?.reset()
                    enqueue(context, "signed:${it.id}")
                }
            // iOS schedules the audit lane in its uploader loop; Android has no
            // equivalent, so pending interruption receipts are enqueued here.
            enqueuePendingAudit(context, store, owner)
        }

        /** Durable interruption receipts; separate lane from the signed chain. */
        internal fun enqueuePendingAudit(context: Context, store: EvidenceStore, owner: String) {
            runCatching { store.pendingAudit(owner) }.getOrDefault(emptyList())
                .forEach { enqueue(context, "audit:${it.event.id}") }
        }
    }
}
