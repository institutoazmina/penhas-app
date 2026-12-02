import br.com.penhas.evidence.core.*
import java.io.File
import java.nio.file.Files
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SignedDeliveryRecoveryTest {
    @Test fun receiptCommitFailuresRecoverWithoutFalseConfirmation() {
        for (failure in listOf("audit_only", "receipt_commit", "audio_confirmation", "offline", "disk_busy", "expired_credentials", "legacy_expired_credentials", "invalid_receipt")) {
            val root = Files.createTempDirectory("delivery-recovery").toFile()
            try {
                val key = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
                fun coordinate(n: java.math.BigInteger) = n.toByteArray().let {
                    if (it.size >= 32) it.takeLast(32).toByteArray() else ByteArray(32-it.size) + it
                }
                fun hash(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
                val point = (key.public as ECPublicKey).w
                val public = byteArrayOf(4) + coordinate(point.affineX) + coordinate(point.affineY)
                val journal = SignedJournal(File(root, "chain"), public, "owner", sign = {
                    Signature.getInstance("SHA256withECDSA").run { initSign(key.private); update(it); sign() }
                })
                val store = EvidenceStore(root, encryptionKey = { ByteArray(32) { 42 } }, signedJournal = { _, _ -> journal })
                val session = UUID.randomUUID().toString()
                val capture = CaptureSession(store, "owner", session, 8000, 5, 10)
                if (failure == "audit_only") {
                    capture.pause()
                    assertTrue(store.list("owner").isEmpty())
                    assertEquals("pending", store.auditQueue("owner").single()["syncStatus"])
                    assertTrue(store.auditQueue("other").isEmpty())
                    val auditDelivery = SignedDelivery(store, journal, session)
                    auditDelivery.retryState.failure(401)
                    val reopened = EvidenceStore(root, signedJournal = { _, _ -> journal })
                    assertEquals("action_required", reopened.auditQueue("owner").single()["syncStatus"])
                    auditDelivery.retryState.reset(confirmed = true)
                    assertEquals(1, reopened.auditQueue("owner").size)
                    auditDelivery.receive(200, JSONObject().put("owner", "owner").put("key_id", hash(public)).toString())
                    for (record in journal.records()) {
                        auditDelivery.receive(200, JSONObject().put("id", UUID.randomUUID().toString()).put("session", session)
                            .put("sequence", JSONObject(String(record.payload)).getInt("sequence"))
                            .put("sha256", hash(record.payload)).put("bytes", record.payload.size).put("objectVersion", JSONObject.NULL)
                            .put("receivedAt", "2026-01-01T00:00:00Z").toString())
                    }
                    assertTrue(reopened.auditQueue("owner").isEmpty())
                    continue
                }
                capture.append(ByteArray(16000) { 1 }); capture.pause()
                val id = store.list("owner").single().id
                var fail = false
                val delivery = SignedDelivery(store, journal, session, checkpoint = {
                    if (fail && it == failure) error("injected failure")
                })
                delivery.receive(200, JSONObject().put("owner", "owner").put("key_id", hash(public)).toString())
                val start = journal.records().first()
                delivery.receive(200, JSONObject().put("id", UUID.randomUUID().toString()).put("session", session)
                    .put("sequence", 1).put("sha256", hash(start.payload)).put("bytes", start.payload.size)
                    .put("objectVersion", JSONObject.NULL).put("receivedAt", "2026-01-01T00:00:00Z").toString())
                val body = JSONObject().put("id", UUID.randomUUID().toString()).put("session", session)
                    .put("sequence", 2).put("sha256", hash(journal.records()[1].payload)).put("bytes", 16044)
                    .put("objectVersion", "version-1").put("receivedAt", "2026-01-01T00:00:00Z").toString()
                fail = true
                val original = store.read(id)
                val earliestRetry = System.currentTimeMillis() + 900000
                val status = when (failure) { "offline", "disk_busy" -> 503; "expired_credentials" -> 401; "legacy_expired_credentials" -> 400; else -> 200 }
                val response = when (failure) { "invalid_receipt" -> "{}"; "disk_busy" -> "{\"error\":\"upload_disk_busy\"}"; "legacy_expired_credentials" -> "{\"error\":\"expired_jwt\"}"; else -> body }
                assertThrows(Exception::class.java) { delivery.receive(status, response, if (failure == "disk_busy") 900 else null) }
                if (failure.contains("expired_credentials")) assertEquals("credentials", delivery.retryState.snapshot()["reason"])
                assertEquals(failure, "pending", store.evidence(id).status)
                assertEquals(16044, store.read(id).size)
                val reopened = SignedDelivery(store, journal, session)
                if (failure == "disk_busy") {
                    val state = checkNotNull(reopened.pendingState())
                    assertEquals("waiting_retry", state["status"])
                    assertTrue((state["nextRetryAtMs"] as Long) >= earliestRetry)
                    assertArrayEquals(original, store.read(id))
                }
                val retry = checkNotNull(reopened.prepare("https://example.test/me/audios"))
                assertTrue(retry.contentType.startsWith("multipart/form-data; boundary="))
                val payload = JSONObject(retry.file.readText().substringAfter("\r\n\r\n").substringBefore("\r\n--"))
                assertEquals(if (failure == "audio_confirmation") 3 else 2, payload.getInt("sequence"))
                if (failure != "audio_confirmation") {
                    assertEquals("pending", store.evidence(id).status)
                    reopened.receive(200, body)
                }
                assertEquals("uploaded", store.evidence(id).status)
                assertEquals(3, journal.records().size)
            } finally { root.deleteRecursively() }
        }
    }
}
