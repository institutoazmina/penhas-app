import br.com.penhas.evidence.core.*
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.util.UUID
import kotlin.math.sin

class BackendIntegrationTest {
    @org.junit.Test fun stableOwnerSignedDeliveryRegistersKeyAndSendsOrderedRecords() {
        val tokenFile = System.getenv("PENHAS_POC_TOKEN_FILE")
        org.junit.Assume.assumeNotNull(tokenFile)
        val endpoint = System.getenv("PENHAS_POC_ENDPOINT")
        val token = java.io.File(tokenFile).readText().trim()
        val url = java.net.URI(endpoint).resolve("/me/audio-capture/v1/identity").toURL()
        val connection = url.openConnection() as java.net.HttpURLConnection
        connection.setRequestProperty("X-Api-Key", token)
        val owner = try { org.json.JSONObject(connection.inputStream.bufferedReader().readText()).getString("owner") }
            finally { connection.disconnect() }
        val root = java.nio.file.Files.createTempDirectory("signed-delivery").toFile()
        try {
            val key = java.security.KeyPairGenerator.getInstance("EC").apply {
                initialize(java.security.spec.ECGenParameterSpec("secp256r1"))
            }.generateKeyPair()
            val point = (key.public as java.security.interfaces.ECPublicKey).w
            fun coordinate(n: java.math.BigInteger) = n.toByteArray().let { if (it.size >= 32) it.takeLast(32).toByteArray() else ByteArray(32-it.size) + it }
            val journal = SignedJournal(java.io.File(root, "chain"), byteArrayOf(4) + coordinate(point.affineX) + coordinate(point.affineY),
                owner, sign = { java.security.Signature.getInstance("SHA256withECDSA").run { initSign(key.private); update(it); sign() } })
            val store = EvidenceStore(root, encryptionKey = { ByteArray(32) { 42 } }, signedJournal = { _, _ -> journal })
            val session = java.util.UUID.randomUUID().toString()
            val capture = CaptureSession(store, owner, session, 8000, 5, 10)
            capture.append(ByteArray(16000) { 1 }); capture.pause()
            val delivery = SignedDelivery(store, journal, session)
            var sent = 0
            while (true) {
                val upload = delivery.prepare(endpoint) ?: break
                val response = HttpUpload.send(upload.endpoint, token, UploadBody(upload.file, upload.contentType))
                org.junit.Assert.assertEquals(response.body, 200, response.status)
                if (sent == 2) {
                    val invalid = org.json.JSONObject(response.body)
                    org.junit.Assert.assertEquals(16044, invalid.getInt("bytes"))
                    invalid.remove("objectVersion")
                    org.junit.Assert.assertThrows(Exception::class.java) { delivery.receive(200, invalid.toString()) }
                }
                // Server accepted the request, but the process lost its response.
                val retry = checkNotNull(SignedDelivery(store, journal, session).prepare(endpoint))
                val repeated = HttpUpload.send(retry.endpoint, token, UploadBody(retry.file, retry.contentType))
                org.junit.Assert.assertEquals(200, repeated.status)
                org.junit.Assert.assertEquals(response.body, repeated.body)
                delivery.receive(response.status, response.body)
                sent++
                org.junit.Assert.assertTrue(sent <= 4)
            }
            org.junit.Assert.assertEquals(4, sent)
            org.junit.Assert.assertNull(SignedDelivery(store, journal, session).prepare(endpoint))
            org.junit.Assert.assertEquals("uploaded", store.list(owner).single().status)
            org.junit.Assert.assertEquals(16044, store.read(store.list(owner).single().id).size)
            val receiptFile = java.io.File(journal.root, "delivery-1.json")
            val legacy = org.json.JSONObject(receiptFile.readText())
            legacy.remove("bytes"); legacy.remove("objectVersion")
            receiptFile.writeText(legacy.toString())
            val repair = checkNotNull(delivery.prepare(endpoint))
            val repaired = HttpUpload.send(repair.endpoint, token, UploadBody(repair.file, repair.contentType))
            delivery.receive(repaired.status, repaired.body)
            org.junit.Assert.assertNull(delivery.prepare(endpoint))
            java.io.File(journal.root, "delivery-1.json").writeText("{}")
            org.junit.Assert.assertThrows(Exception::class.java) { delivery.prepare(endpoint) }
        } finally { root.deleteRecursively() }
    }

    @Test fun nativeRecordingUploadsToPythonBackendAndRetainsOriginal() {
        val endpoint = System.getenv("PENHAS_POC_ENDPOINT")
        val tokenFile = System.getenv("PENHAS_POC_TOKEN_FILE")
        assumeTrue("Requires local backend", endpoint != null && tokenFile != null)
        val root = Files.createTempDirectory("penhas-backend").toFile()
        try {
            val store = EvidenceStore(root, encryptionKey = { ByteArray(32) { 0x42 } })
            val capture = CaptureSession(store, "integration", UUID.randomUUID().toString(), 16000, 30, 60)
            val samples = ByteBuffer.allocate(32000).order(ByteOrder.LITTLE_ENDIAN)
            for (i in 0 until 16000) samples.putShort((sin(i * 0.1) * 12000).toInt().toShort())
            capture.append(samples.array()); capture.interrupt("microphone_silenced")
            for (audit in store.pendingAudit("integration")) {
            val auditFile = File(root, "audit.body").apply { writeBytes(audit.data) }
            val auditResponse = HttpUpload.send(audit.endpoint(endpoint!!), File(tokenFile!!).readText().trim(),
                UploadBody(auditFile, "application/json"))
            assertEquals(auditResponse.body, 200, auditResponse.status)
            store.receiveAudit(audit, auditResponse.status, auditResponse.body)
            }
            assertTrue(EvidenceStore(root).pendingAudit("integration").isEmpty())
            val record = store.list("integration").single()
            val original = store.read(record.id)
            val body = UploadBody.prepare(store, record.id, "integration")
            val response = HttpUpload.send(endpoint!!, File(tokenFile!!).readText().trim(), body)
            assertEquals(response.body, 200, response.status)
            store.receiveUpload(record.id, response.status, response.body)
            val reopened = EvidenceStore(root, encryptionKey = { ByteArray(32) { 0x42 } })
            assertEquals("uploaded", reopened.evidence(record.id).status)
            assertArrayEquals(original, reopened.read(record.id))
        } finally { root.deleteRecursively() }
    }
}
