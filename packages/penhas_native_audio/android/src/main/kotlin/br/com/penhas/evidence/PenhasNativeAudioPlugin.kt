package br.com.penhas.evidence

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.work.WorkManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.*
import org.json.JSONObject
import java.net.URI

class PenhasNativeAudioPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private lateinit var context: Context
    private lateinit var channel: MethodChannel
    private lateinit var events: EventChannel
    private val main = Handler(Looper.getMainLooper())
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "penhas/evidence").also { it.setMethodCallHandler(this) }
        events = EventChannel(binding.binaryMessenger, "penhas/evidence/events").also { it.setStreamHandler(this) }
    }
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null); events.setStreamHandler(null); NativeRuntime.listener = null
    }
    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
        NativeRuntime.listener = { sink.success(it) }; sink.success(NativeRuntime.state)
    }
    override fun onCancel(arguments: Any?) { NativeRuntime.listener = null }
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getState" -> perform(call, result)
            "start" -> {
                if (NativeRuntime.active) {
                    result.error("busy", "A recording is already active", null); return
                }
                NativeRuntime.active = true
                NativeRuntime.stopRequested = false
                NativeRuntime.startReply = { error -> if (error == null) result.success(null) else result.error("recording", error, null) }
                val intent = Intent(context, RecordingService::class.java)
                    .putExtra("session", call.argument<String>("session"))
                    .putExtra("owner", call.argument<String>("owner"))
                    .putExtra("endpoint", call.argument<String>("endpoint"))
                    .putExtra("token", call.argument<String>("token"))
                    .putExtra("chunkSeconds", call.argument<Int>("chunkSeconds") ?: 5)
                    .putExtra("maxSeconds", call.argument<Int>("maxSeconds") ?: 900)
                NativeRuntime.io.execute {
                    try {
                        NativeRuntime.restore(context)
                        main.post {
                            try {
                                if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent) else context.startService(intent)
                            } catch (e: Exception) { startFailed(e) }
                        }
                    } catch (e: Exception) { main.post { startFailed(e) } }
                }
            }
            "stop" -> stop { result.success(null) }
            "pause", "resume" -> {
                if (!NativeRuntime.active || NativeRuntime.stopRequested) {
                    result.error("recording", "No active recording", null)
                } else NativeRuntime.controls.add(call.method to { error ->
                    if (error == null) result.success(null) else result.error("recording", error, null)
                })
            }
            "configure", "configuredOwner", "list", "retry", "suspend", "recoveryHistory" -> {
                if (call.method == "suspend") {
                    stop { perform(call, result) }
                } else perform(call, result)
            }
            else -> result.notImplemented()
        }
    }
    private fun startFailed(error: Exception) {
        NativeRuntime.active = false
        NativeRuntime.emit(mapOf("type" to "state", "state" to "failed", "message" to (error.message ?: "Start failed")))
        NativeRuntime.started(error.message ?: "Start failed")
        NativeRuntime.stopped()
    }
    private fun stop(done: () -> Unit) {
        if (!NativeRuntime.active) { done(); return }
        NativeRuntime.stopReplies.add(done); NativeRuntime.stopRequested = true
    }
    private fun perform(call: MethodCall, result: MethodChannel.Result) {
        NativeRuntime.io.execute {
            try {
                val store = evidenceStore(context)
                NativeRuntime.restore(context)
                var value: Any? = null
                when (call.method) {
                    "configuredOwner" -> {
                        val config = Credentials.load(context)
                        value = if (config != null &&
                            config.optString("token").isNotEmpty() &&
                            config.optString("token") == call.argument<String>("token") &&
                            config.optString("endpoint") == call.argument<String>("endpoint"))
                            config.getString("owner") else null
                    }
                    "getState" -> {
                        val owner = Credentials.load(context)?.getString("owner")
                        value = if (owner == null) mapOf("type" to "state", "state" to "idle")
                        else store.sessions(owner).lastOrNull()?.channelState() ?: NativeRuntime.state
                    }
                    "configure" -> {
                        val endpoint = call.argument<String>("endpoint")!!
                        val previous = Credentials.load(context)
                        check(!NativeRuntime.active || (previous?.optString("owner") == call.argument<String>("owner") &&
                            previous?.optString("endpoint") == endpoint)) { "Cannot change account during recording" }
                        require(URI(endpoint).scheme in listOf("https", "http"))
                        val config = JSONObject().put("endpoint", endpoint).put("token", call.argument<String>("token"))
                            .put("owner", call.argument<String>("owner"))
                        Credentials.save(context, config)
                        if (!NativeRuntime.active) {
                            NativeRuntime.state = store.sessions(config.getString("owner")).lastOrNull()?.channelState()
                                ?: mapOf("type" to "state", "state" to "idle")
                        }
                        UploadWorker.reconcile(context, reset = true)
                    }
                    "list" -> {
                        val owner = Credentials.load(context)?.getString("owner")
                        value = if (owner == null) emptyList<Any>() else store.list(owner).map {
                            val sync = try { store.delivery(owner, it.session)?.retryState?.snapshot() ?: emptyMap() }
                                catch (_: Exception) { mapOf("status" to "action_required", "reason" to "local_state") }
                            mapOf("id" to it.id, "session" to it.session, "sequence" to it.sequence, "status" to it.status,
                                "syncStatus" to sync["status"], "syncReason" to sync["reason"],
                                "nextRetryAtMs" to sync["nextRetryAtMs"],
                                "recovered" to it.recovered, "sha256" to it.sha256, "createdAt" to it.createdAt)
                        } + store.auditQueue(owner)
                    }
                    "recoveryHistory" -> {
                        val owner = Credentials.load(context)?.getString("owner")
                        require(owner != null && owner == call.argument<String>("owner")) { "Account changed" }
                        value = mapOf("warnings" to store.warningHistory(owner),
                            "deviceDiagnostic" to store.hasUnattributedDiagnostics())
                    }
                    "retry" -> UploadWorker.reconcile(context, reset = true)
                    "suspend" -> {
                        Credentials.clear(context)
                        WorkManager.getInstance(context).cancelAllWorkByTag("penhas-evidence-upload").result.get()
                        UploadWorker.cleanupOrphanStaging(context)
                    }
                }
                main.post { result.success(value) }
            } catch (e: Exception) { main.post { result.error("native_audio", e.message, null) } }
        }
    }
}
