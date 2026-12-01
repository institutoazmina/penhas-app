package br.com.penhas.evidence

import android.app.*
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.*
import android.os.*
import br.com.penhas.evidence.core.CaptureSession
import br.com.penhas.evidence.core.SessionState
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import kotlin.math.abs
import kotlin.math.log10

internal fun SessionState.channelState(): Map<String, Any> = mapOf(
    "type" to "state", "state" to state, "session" to id, "elapsedMs" to elapsedMs,
    "startedAt" to startedAt, "updatedAt" to updatedAt,
    "gaps" to gaps.map { mapOf("start" to it.start, "end" to it.end, "bounds" to it.bounds) },
    "recoveryWarnings" to events.filter { it.type == "recovery_warning" }.map { it.reason }.distinct(),
)

internal object NativeRuntime {
    @Volatile var state: Map<String, Any> = mapOf("type" to "state", "state" to "idle")
    @Volatile var stopRequested = false
    @Volatile var active = false
    private var initialized = false
    var listener: ((Map<String, Any>) -> Unit)? = null
    var startReply: ((String?) -> Unit)? = null
    val stopReplies = mutableListOf<() -> Unit>()
    val controls = java.util.concurrent.LinkedBlockingQueue<Pair<String, (String?) -> Unit>>()
    val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    /** Called on io before any service start; recovery never runs beside a live writer. */
    fun restore(context: android.content.Context) {
        if (initialized) return
        UploadWorker.cleanupOrphanStaging(context)
        val store = evidenceStore(context)
        store.recover()
        val owner = Credentials.load(context)?.getString("owner")
        if (owner != null) state = store.sessions(owner).lastOrNull()?.channelState() ?: state
        initialized = true
    }
    fun emit(event: Map<String, Any>) {
        if (event["type"] == "state") state = event
        if (event["type"] == "progress") state = event + ("type" to "state")
        main.post { listener?.invoke(event) }
    }
    fun started(error: String? = null) { main.post { startReply?.invoke(error); startReply = null } }
    fun stopped() { main.post { stopReplies.toList().forEach { it() }; stopReplies.clear() } }
    fun controlCompleted(reply: (String?) -> Unit, error: String? = null) { main.post { reply(error) } }
}

class RecordingService : Service() {
    private var thread: Thread? = null
    private var destroyed = false
    private var terminalState: Map<String, Any>? = null
    private val main = Handler(Looper.getMainLooper())
    private fun completeIfDestroyed() {
        val terminal = terminalState ?: return
        if (!destroyed) return
        terminalState = null
        NativeRuntime.active = false
        NativeRuntime.emit(terminal)
        NativeRuntime.stopped()
    }
    override fun onBind(intent: Intent?) = null
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null || thread != null) return START_NOT_STICKY
        try {
            val manager = getSystemService(NotificationManager::class.java)
            if (Build.VERSION.SDK_INT >= 26) manager.createNotificationChannel(
                NotificationChannel("penhas-recording", "Gravação de áudio", NotificationManager.IMPORTANCE_LOW))
            val launch = packageManager.getLaunchIntentForPackage(packageName)
            val notification = (if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, "penhas-recording") else Notification.Builder(this))
                .setSmallIcon(android.R.drawable.ic_btn_speak_now).setContentTitle("PenhaS")
                .setContentText("Gravando e salvando áudio neste aparelho").setOngoing(true)
                .apply { if (launch != null) setContentIntent(PendingIntent.getActivity(this@RecordingService, 0, launch,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)) }.build()
            if (Build.VERSION.SDK_INT >= 30) startForeground(7314, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            else startForeground(7314, notification)
            thread = Thread({ capture(intent) }, "penhas-capture").also { it.start() }
        } catch (e: Exception) {
            terminalState = mapOf("type" to "state", "state" to "failed", "message" to (e.message ?: "Start failed"))
            NativeRuntime.started(e.message ?: "Start failed")
            stopSelf()
        }
        return START_NOT_STICKY
    }

    @Suppress("MissingPermission")
    private fun capture(intent: Intent) {
        var recorder: AudioRecord? = null
        var recordingCallback: AudioManager.AudioRecordingCallback? = null
        val silencingChanges = java.util.concurrent.ConcurrentLinkedQueue<Boolean>()
        var capture: CaptureSession? = null
        var failure: String? = null
        val wakeLock = (getSystemService(POWER_SERVICE) as PowerManager).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "penhas:recording")
        try {
            val config = Credentials.load(this) ?: error("Upload account not configured")
            check(listOf("owner", "endpoint", "token").all {
                config.getString(it) == intent.getStringExtra(it)
            }) { "Recording account changed" }
            val maximum = intent.getIntExtra("maxSeconds", 900)
            val rate = 16000
            capture = CaptureSession(evidenceStore(this), config.getString("owner"), intent.getStringExtra("session")!!,
                rate, intent.getIntExtra("chunkSeconds", 5), maximum)
            NativeRuntime.emit(capture.snapshot().channelState())
            wakeLock.acquire((maximum + 30L) * 1000)
            val minimum = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
            check(minimum > 0) { "Unsupported microphone format" }
            recorder = AudioRecord(MediaRecorder.AudioSource.MIC, rate, AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT, maxOf(minimum * 4, rate * 2))
            check(recorder.state == AudioRecord.STATE_INITIALIZED) { "Microphone unavailable" }
            if (Build.VERSION.SDK_INT >= 29) {
                recordingCallback = object : AudioManager.AudioRecordingCallback() {
                    override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) {
                        if (configs.isNotEmpty()) silencingChanges.add(configs.any { it.isClientSilenced })
                    }
                }
                recorder.registerAudioRecordingCallback(mainExecutor, recordingCallback)
            }
            capture.onFinalized = { id ->
                NativeRuntime.emit(mapOf("type" to "chunkFinalized", "id" to id))
                NativeRuntime.io.execute { UploadWorker.enqueue(this, id) }
            }
            recorder.startRecording()
            check(recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING)
            val samples = ShortArray(1600)
            var first = true
            while (!NativeRuntime.stopRequested && !capture.stopped) {
                val control = if (capture.snapshot().state == "paused")
                    NativeRuntime.controls.poll(250, java.util.concurrent.TimeUnit.MILLISECONDS)
                    else NativeRuntime.controls.poll()
                if (control != null) {
                    if (NativeRuntime.stopRequested) {
                        NativeRuntime.controlCompleted(control.second, "Recording stopped")
                        break
                    }
                    try {
                        when (control.first) {
                            "pause" -> {
                                if (recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING) recorder.stop()
                                capture.pause()
                            }
                            "resume" -> {
                                check(capture.snapshot().state == "paused") { "Recording is not paused" }
                                silencingChanges.clear()
                                capture.resume()
                                check(checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) ==
                                    android.content.pm.PackageManager.PERMISSION_GRANTED) { "Microphone permission revoked" }
                                recorder.startRecording()
                                check(recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING)
                            }
                        }
                        NativeRuntime.emit(capture.snapshot().channelState())
                        NativeRuntime.controlCompleted(control.second)
                        NativeRuntime.io.execute { UploadWorker.reconcile(this) }
                    } catch (e: Exception) {
                        NativeRuntime.controlCompleted(control.second, e.message ?: "Recording control failed")
                        throw e
                    }
                }
                if (capture.snapshot().state == "paused") continue
                if (NativeRuntime.stopRequested) break
                val count = recorder.read(samples, 0, samples.size, AudioRecord.READ_BLOCKING)
                check(count > 0) { "Microphone read failed ($count)" }
                if (Build.VERSION.SDK_INT >= 29) {
                    val configNow = recorder.activeRecordingConfiguration
                    var resumed = false
                    while (true) {
                        val silenced = silencingChanges.poll() ?: break
                        if (silenced) capture.interrupt("microphone_silenced")
                        else capture.interruptionEnded(permitted =
                            checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == android.content.pm.PackageManager.PERMISSION_GRANTED)
                        if (capture.snapshot().state == "resuming") resumed = true
                        NativeRuntime.emit(capture.snapshot().channelState())
                        NativeRuntime.io.execute { UploadWorker.reconcile(this) }
                    }
                    if (capture.snapshot().state == "needs_user_action") break
                    if (capture.snapshot().state == "interrupted") continue
                    if (resumed) continue // Discard the buffer read before the end callback was processed.
                    // A polled state is not an observed callback; do not invent that provenance.
                    check(configNow?.isClientSilenced != true) { "Microphone silenced without observed callback" }
                }
                val bytes = ByteBuffer.allocate(count * 2).order(ByteOrder.LITTLE_ENDIAN)
                var peak = 0
                for (i in 0 until count) { bytes.putShort(samples[i]); peak = maxOf(peak, abs(samples[i].toInt())) }
                capture.append(bytes.array())
                if (first) {
                    first = false
                    NativeRuntime.emit(capture.snapshot().channelState())
                    NativeRuntime.started()
                }
                NativeRuntime.emit(capture.snapshot().channelState() + mapOf("type" to "progress",
                    "decibels" to if (peak == 0) -160.0 else 20 * log10(peak / 32768.0)))
            }
        } catch (e: Exception) {
            failure = e.message ?: "Recording failed"
            NativeRuntime.started(failure)
        } finally {
            val explicitlyStopped = NativeRuntime.stopRequested
            NativeRuntime.stopRequested = true
            while (true) {
                val pending = NativeRuntime.controls.poll() ?: break
                NativeRuntime.controlCompleted(pending.second, "Recording stopped")
            }
            if (Build.VERSION.SDK_INT >= 29) {
                recordingCallback?.let { recorder?.unregisterAudioRecordingCallback(it) }
            }
            try { recorder?.stop() } catch (_: Exception) { }
            recorder?.release()
            try {
                if (failure != null) {
                    if (capture?.snapshot()?.state == "resuming") capture?.resumeFailed() else capture?.fail()
                }
                else if (explicitlyStopped || capture?.snapshot()?.state != "needs_user_action") capture?.stop()
            } catch (e: Exception) { failure = e.message ?: "Finalization failed; original retained" }
            if (wakeLock.isHeld) wakeLock.release()
            val snapshot = try { capture?.snapshot()?.channelState() } catch (_: Exception) { null }
            val terminal = if (failure == null) snapshot ?: mapOf("type" to "state", "state" to "stopped")
                else (snapshot ?: mapOf("type" to "state", "state" to "failed")) + mapOf("message" to failure)
            NativeRuntime.io.execute {
                try { UploadWorker.reconcile(this) }
                catch (e: Exception) { NativeRuntime.emit(mapOf("type" to "uploadError", "message" to (e.message ?: "Audit scheduling failed"))) }
            }
            NativeRuntime.started(failure ?: "Recording stopped before microphone became ready")
            main.post {
                terminalState = terminal
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                completeIfDestroyed()
            }
        }
    }
    override fun onDestroy() {
        destroyed = true
        NativeRuntime.stopRequested = true
        completeIfDestroyed()
        super.onDestroy()
    }
}
