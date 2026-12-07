package br.com.penhas.evidence

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.work.*
import androidx.work.testing.SynchronousExecutor
import androidx.work.testing.WorkManagerTestInitHelper
import androidx.work.testing.TestListenableWorkerBuilder
import br.com.penhas.evidence.core.*
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.Shadows.shadowOf
import android.os.Looper
import java.io.File
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.UUID
import java.util.concurrent.*
import java.util.concurrent.atomic.AtomicInteger

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28])
class UploadSchedulerTest {
    private lateinit var context: Context
    private lateinit var manager: WorkManager
    private lateinit var executor: ExecutorService
    private lateinit var store: EvidenceStore
    private lateinit var journal: SignedJournal
    private lateinit var factory: WorkerFactory
    private val session = UUID.randomUUID().toString()
    private val id get() = "signed:$session"
    private val name get() = "penhas-evidence-$id"
    private val entered = CountDownLatch(1)
    private val release = CountDownLatch(1)
    private val finished = LinkedBlockingQueue<Boolean>()
    private val requests = AtomicInteger()
    private var token = "test"
    private var transport: ((String, String, UploadBody) -> UploadResponse)? = null
    private fun configuration() = JSONObject().put("owner", "owner").put("token", token)
        .put("endpoint", "https://example.invalid")

    @Before fun setup() {
        context = ApplicationProvider.getApplicationContext()
        executor = Executors.newFixedThreadPool(3)
        val root = File(context.noBackupFilesDir, "penhas-evidence")
        val key = KeyPairGenerator.getInstance("EC").apply {
            initialize(ECGenParameterSpec("secp256r1"))
        }.generateKeyPair()
        fun coordinate(n: java.math.BigInteger) = n.toByteArray().let {
            if (it.size >= 32) it.takeLast(32).toByteArray() else ByteArray(32 - it.size) + it
        }
        val point = (key.public as ECPublicKey).w
        val public = byteArrayOf(4) + coordinate(point.affineX) + coordinate(point.affineY)
        journal = SignedJournal(File(root, "signed/${"a".repeat(64)}/$session"), public, "owner", sign = {
            Signature.getInstance("SHA256withECDSA").run { initSign(key.private); update(it); sign() }
        })
        store = EvidenceStore(root, encryptionKey = { ByteArray(32) { 42 } }, signedJournal = { _, _ -> journal })
        CaptureSession(store, "owner", session, 8000, 5, 10).apply {
            append(ByteArray(16000) { 1 }); pause()
        }
        factory = object : WorkerFactory() {
            override fun createWorker(appContext: Context, workerClassName: String, params: WorkerParameters): ListenableWorker? {
                if (workerClassName != UploadWorker::class.java.name) return null
                return object : UploadWorker(appContext, params, { store }, { configuration() }, send@ { endpoint, credential, body ->
                    transport?.let { return@send it(endpoint, credential, body) }
                    requests.incrementAndGet()
                    entered.countDown()
                    // Simulate a transport which has not released its file after cancellation.
                    awaitTransportRelease()
                    UploadResponse(503, "{}")
                }) {
                    override fun doWork(): Result = try { super.doWork() } finally { finished.add(true) }
                }
            }
        }
        WorkManagerTestInitHelper.initializeTestWorkManager(context, Configuration.Builder()
            .setExecutor(executor).setTaskExecutor(SynchronousExecutor()).setWorkerFactory(factory).build(),
            WorkManagerTestInitHelper.ExecutorsMode.PRESERVE_EXECUTORS)
        manager = WorkManager.getInstance(context)
    }

    private fun awaitTransportRelease() {
        while (true) {
            try {
                check(release.await(10, TimeUnit.SECONDS)) { "Transport timed out" }
                return
            } catch (_: InterruptedException) { /* cancellation is not transport completion */ }
        }
    }

    @After fun teardown() {
        release.countDown()
        manager.cancelAllWork().result.get(10, TimeUnit.SECONDS)
        executor.shutdown()
        assertTrue(executor.awaitTermination(10, TimeUnit.SECONDS))
        WorkManagerTestInitHelper.closeWorkDatabase()
    }

    private fun enqueue(): WorkInfo {
        UploadWorker.enqueue(context, id)
        return manager.getWorkInfosForUniqueWork(name).get(10, TimeUnit.SECONDS).single { !it.state.isFinished }
    }

    @Test fun persistentStagingCleanupFailureRetriesAndReleasesUploadOwnership() {
        val original = store.list("owner").single().id
        val bytes = store.read(original)
        transport = { _, _, body ->
            requests.incrementAndGet()
            check(body.file.delete())
            check(body.file.mkdir())
            File(body.file, "blocked").writeText("retain until cleanup succeeds")
            UploadResponse(503, "{}")
        }
        fun worker() = TestListenableWorkerBuilder<UploadWorker>(context)
            .setWorkerFactory(factory).setInputData(workDataOf("id" to id)).build()

        assertEquals(ListenableWorker.Result.retry(), worker().doWork())
        assertEquals("waiting_retry", store.delivery("owner", session)!!.retryState.snapshot()["status"])
        assertArrayEquals(bytes, store.read(original))
        assertEquals("pending", store.evidence(original).status)
        val staging = File(journal.root, "signed-upload.body")
        assertEquals("retain until cleanup succeeds", File(staging, "blocked").readText())
        assertEquals(ListenableWorker.Result.retry(), worker().doWork())
        assertEquals(1, requests.get())

        // Retry the same ID after the filesystem recovers; a leaked active marker prevents sending.
        check(File(staging, "blocked").delete())
        check(staging.delete())
        store.delivery("owner", session)!!.retryState.reset()
        transport = { _, _, _ -> requests.incrementAndGet(); UploadResponse(503, "{}") }
        assertEquals(ListenableWorker.Result.retry(), worker().doWork())
        assertEquals(2, requests.get())
        assertFalse(staging.exists())
        assertArrayEquals(bytes, store.read(original))
        assertEquals("pending", store.evidence(original).status)
    }

    @Test fun concurrentReconciliationAndStoreReopeningKeepOneQueuedRequest() {
        val first = enqueue()
        val callers = Executors.newFixedThreadPool(4)
        try {
            (1..12).map { callers.submit { UploadWorker.reconcile(context, false, store, configuration()) } }
                .forEach { it.get(10, TimeUnit.SECONDS) }
        } finally { callers.shutdown() }
        // A reconstructed caller reconciles the persisted WorkManager inventory.
        val reopened = EvidenceStore(store.root, encryptionKey = { ByteArray(32) { 42 } },
            signedJournal = { _, _ -> journal })
        UploadWorker.reconcile(context, false, reopened, configuration())
        val restored = enqueue()
        assertEquals(first.id, restored.id)
        assertEquals(0, requests.get())
        manager.cancelUniqueWork(name).result.get(10, TimeUnit.SECONDS)
        assertEquals(WorkInfo.State.CANCELLED, manager.getWorkInfoById(first.id).get()!!.state)
        assertNotEquals(first.id, enqueue().id)
    }

    @Test fun rotationDuringRequestContinuesPendingChainWithNewToken() {
        val tokens = CopyOnWriteArrayList<String>()
        transport = { _, credential, _ ->
            tokens.add(credential)
            if (tokens.size == 1) {
                token = "rotated"
                val keyId = java.security.MessageDigest.getInstance("SHA-256")
                    .digest(journal.publicKey).joinToString("") { "%02x".format(it) }
                UploadResponse(200, JSONObject().put("owner", "owner").put("key_id", keyId).toString())
            } else {
                UploadResponse(503, "{}")
            }
        }
        val work = enqueue()
        WorkManagerTestInitHelper.getTestDriver(context)!!.setAllConstraintsMet(work.id)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(true, finished.poll(10, TimeUnit.SECONDS))
        assertEquals(listOf("test", "rotated"), tokens)
        assertEquals(16044, store.read(store.list("owner").single().id).size)
    }

    @Test fun cancelledWorkerKeepsStagingUntilTransportFinishesAndBlocksDuplicateSend() {
        val first = enqueue()
        WorkManagerTestInitHelper.getTestDriver(context)!!.setAllConstraintsMet(first.id)
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(entered.await(10, TimeUnit.SECONDS))
        val body = File(journal.root, "signed-upload.body")
        val bytes = body.readBytes()
        val original = store.list("owner").single().id
        manager.cancelUniqueWork(name).result.get(10, TimeUnit.SECONDS)
        UploadWorker.cleanupOrphanStaging(context)
        assertArrayEquals(bytes, body.readBytes())
        val replacement = enqueue()
        WorkManagerTestInitHelper.getTestDriver(context)!!.setAllConstraintsMet(replacement.id)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(true, finished.poll(10, TimeUnit.SECONDS)) // Duplicate exits without owning the body.
        assertEquals(1, requests.get())
        assertArrayEquals(bytes, body.readBytes())
        release.countDown()
        assertEquals(true, finished.poll(10, TimeUnit.SECONDS))
        assertFalse(body.exists())
        assertEquals(16044, store.read(original).size)
        assertEquals("pending", store.evidence(original).status)
    }

    @Test fun reconcileSchedulesPendingAuditReceiptsAlongsideTheSignedLane() {
        // The capture in setup() paused, so a durable interruption receipt is pending.
        val pending = store.pendingAudit("owner")
        assertTrue("setup must leave audit receipts pending", pending.isNotEmpty())

        UploadWorker.reconcile(context, false, store, configuration())

        pending.forEach { upload ->
            val unique = "penhas-evidence-audit:${upload.event.id}"
            val infos = manager.getWorkInfosForUniqueWork(unique).get(10, TimeUnit.SECONDS)
            assertTrue("audit lane not scheduled for ${upload.event.type}", infos.isNotEmpty())
        }
        assertTrue(manager.getWorkInfosForUniqueWork(name).get(10, TimeUnit.SECONDS).isNotEmpty())
    }

    @Test fun reconcileWithoutCredentialsSchedulesNothing() {
        UploadWorker.reconcile(context, false, store, null)

        store.pendingAudit("owner").forEach {
            val unique = "penhas-evidence-audit:${it.event.id}"
            assertTrue(manager.getWorkInfosForUniqueWork(unique).get(10, TimeUnit.SECONDS).isEmpty())
        }
    }
}
