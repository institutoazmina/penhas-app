import br.com.penhas.evidence.core.*
import org.junit.Assert.*
import org.junit.Test
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.math.BigInteger

/** Independent JCA signer supplies DER ECDSA/SHA-256 fixtures. */
class SignedRecordsTest {
    @Test fun crashAfterSignedEventCommitQuarantinesSessionWithoutDuplicatingChain() {
        for (failurePoint in listOf("session", "transition_cleanup")) {
        val root = java.nio.file.Files.createTempDirectory("signed-transition").toFile()
        try {
            val key = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
            val point = (key.public as ECPublicKey).w
            fun coordinate(n: BigInteger) = n.toByteArray().let { if (it.size >= 32) it.takeLast(32).toByteArray() else ByteArray(32-it.size) + it }
            val publicKey = byteArrayOf(4) + coordinate(point.affineX) + coordinate(point.affineY)
            val journal = SignedJournal(java.io.File(root, "chain"), publicKey, "a", sign = {
                Signature.getInstance("SHA256withECDSA").run { initSign(key.private); update(it); sign() }
            })
            var failCheckpoint = false
            val store = EvidenceStore(root, beforeWrite = {
                if (it == failurePoint && failCheckpoint) throw java.io.IOException("Injected crash")
            }, signedJournal = { _, _ -> journal })
            val session = java.util.UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", session, 8000, 5, 10)
            capture.append(byteArrayOf(1, 0))
            failCheckpoint = true
            assertThrows(Exception::class.java) { capture.pause() }
            assertEquals(3, journal.records().size)
            val reopened = EvidenceStore(root, signedJournal = { _, _ -> journal })
            reopened.recover()
            assertEquals("needs_user_action", reopened.session(session, "a").state)
            assertTrue(reopened.recoveryIssues().any { it.reason == "signed_transition_uncertain" })
            val committed = journal.records().map { it.payload.toList() }
            reopened.recover()
            assertEquals(committed, journal.records().map { it.payload.toList() })
            assertThrows(Exception::class.java) { reopened.updateSession(session, "a", "paused", 1, eventType = "pause") }
            assertEquals(committed, journal.records().map { it.payload.toList() })
            assertArrayEquals(byteArrayOf(1, 0), reopened.read(reopened.list("a").single().id).drop(44).toByteArray())
        } finally { root.deleteRecursively() }
        }
    }

    @Test fun captureCommitsSegmentAndPauseAndStopsOnSigningFailure() {
        for (failure in listOf("none", "start", "segment", "pause")) {
            val root = java.nio.file.Files.createTempDirectory("signed-capture").toFile()
            try {
                val key = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
                val point = (key.public as ECPublicKey).w
                fun coordinate(n: BigInteger) = n.toByteArray().let { if (it.size >= 32) it.takeLast(32).toByteArray() else ByteArray(32-it.size) + it }
                val publicKey = byteArrayOf(4) + coordinate(point.affineX) + coordinate(point.affineY)
                val journal = SignedJournal(java.io.File(root, "chain"), publicKey, "a", sign = {
                    val type = org.json.JSONObject(it.toString(Charsets.UTF_8)).getString("type")
                    if (type == failure || (failure == "segment" && type != "start")) throw java.io.IOException("Signing unavailable")
                    Signature.getInstance("SHA256withECDSA").run { initSign(key.private); update(it); sign() }
                })
                val store = EvidenceStore(root, signedJournal = { _, _ -> journal })
                if (failure == "start") {
                    val session = java.util.UUID.randomUUID().toString()
                    assertThrows(Exception::class.java) { CaptureSession(store, "a", session, 8000, 5, 10) }
                    assertTrue(journal.records().isEmpty())
                    assertTrue(store.list("a").isEmpty())
                    store.recover()
                    assertEquals("needs_user_action", store.session(session, "a").state)
                    continue
                }
                val capture = CaptureSession(store, "a", java.util.UUID.randomUUID().toString(), 8000, 5, 10)
                capture.append(byteArrayOf(1, 0, 2, 0))
                if (failure != "none") {
                    assertThrows(Exception::class.java) { capture.pause() }
                    assertEquals("failed", capture.snapshot().state)
                    assertTrue(capture.stopped)
                    assertEquals(if (failure == "segment") 1 else 2, journal.records().size)
                    val record = store.list("a").single()
                    if (failure == "segment") assertNotEquals("pending", record.status)
                    assertArrayEquals(byteArrayOf(1, 0, 2, 0), store.read(record.id).drop(44).toByteArray())
                } else {
                    capture.pause()
                    assertEquals(listOf("start", "segment", "pause"), journal.records().map {
                        org.json.JSONObject(it.payload.toString(Charsets.UTF_8)).getString("type")
                    })
                    val fields = journal.records().map { org.json.JSONObject(String(it.payload)) }
                    assertNotEquals("unknown", fields[0].getString("clock_identity"))
                    assertTrue(fields[1].getLong("monotonic_ns") > fields[0].getLong("monotonic_ns"))
                    assertEquals("paused", capture.snapshot().state)
                }
            } finally { root.deleteRecursively() }
        }
    }

    @Test fun completeManifestAndDurableChainCommit() {
        val key = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        val point = (key.public as ECPublicKey).w
        fun coordinate(n: BigInteger) = n.toByteArray().let { if (it.size >= 32) it.takeLast(32).toByteArray() else ByteArray(32-it.size) + it }
        val publicKey = byteArrayOf(4) + coordinate(point.affineX) + coordinate(point.affineY)
        fun hash(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val text = java.io.File("../fixtures/complete-segment-v1.json").readText().replace("b".repeat(64), hash(publicKey))
        val payload = SignedRecords.canonicalize(text)
        SignedRecords.validateManifest(payload)
        for (invalid in listOf(text.replace("\"frames\":2,", ""), text.replace("\"audio_bytes\":48", "\"audio_bytes\":47"),
            text.replace("\"source\":\"user\"", "\"source\":\"invented\""))) {
            assertThrows(Exception::class.java) { SignedRecords.validateManifest(SignedRecords.canonicalize(invalid)) }
        }
        val root = java.nio.file.Files.createTempDirectory("signed-journal").toFile()
        try {
            fun journal(fail: Boolean = false) = SignedJournal(root, publicKey, "account-a", sign = {
                Signature.getInstance("SHA256withECDSA").run { initSign(key.private); update(it); sign() }
            }, beforeCommit = { if (fail) throw java.io.IOException("Injected") })
            assertThrows(Exception::class.java) { journal(true).append(payload) }
            assertTrue(journal().records().isEmpty())
            journal().append(payload)
            assertEquals(1, journal().records().size)
            assertThrows(Exception::class.java) { journal().append(payload) }
            val event = org.json.JSONObject(payload.toString(Charsets.UTF_8))
            for (field in listOf("audio_bytes", "audio_sha256", "channels", "codec", "container", "ended_at", "frames", "sample_rate", "started_at")) event.remove(field)
            event.put("sequence", 2).put("type", "pause").put("captured_frames", 2)
                .put("audio_end_at", "2026-11-30T12:00:01Z").put("gap_bounds", "estimated")
                .put("previous_sha256", hash(payload))
            journal().append(SignedRecords.canonicalize(event.toString()))
            assertEquals(2, journal().records().size)
            SignedRecords.verifyChain(journal().records(), publicKey, "account-a")
            val invalidSigner = SignedJournal(root, publicKey, "account-a", sign = { byteArrayOf(0) })
            assertThrows(Exception::class.java) { invalidSigner.append(SignedRecords.canonicalize(event.toString())) }
            assertEquals(2, journal().records().size)
            java.io.File(root, "signed-records.json").writeText("corrupt")
            assertThrows(Exception::class.java) { journal().records() }
            assertThrows(Exception::class.java) { journal().append(payload) }
        } finally { root.deleteRecursively() }
    }

    @Test fun sharedIndependentKnownAnswer() {
        val fixture = org.json.JSONObject(java.io.File("../fixtures/signed-envelope-v1.json").readText())
        fun hex(name: String) = fixture.getString(name).chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val payload = fixture.getString("payload").toByteArray(Charsets.UTF_8)
        assertArrayEquals(hex("sha256"), MessageDigest.getInstance("SHA-256").digest(payload))
        assertArrayEquals(payload, SignedRecords.canonicalize(fixture.getString("payload")))
        SignedRecords.verifyChain(listOf(SignedRecord(payload, hex("signature"))), hex("public_key"), "account-a")
    }

    private val first = """{"owner":"account-a","previous_sha256":"","schema":1,"sequence":1,"session_id":"session-a","type":"segment"}"""

    @Test fun canonicalManifestIsIndependentOfInputKeyOrder() {
        val reordered = """{"type":"segment","session_id":"session-a","sequence":1,"schema":1,"previous_sha256":"","owner":"account-a"}"""
        assertArrayEquals(first.toByteArray(Charsets.UTF_8), SignedRecords.canonicalize(reordered))
        assertThrows(Exception::class.java) { SignedRecords.canonicalize("""{"sequence":1,"sequence":2}""") }
    }

    @Test fun signedChainRejectsAlterationReorderingMissingRecordsAndWrongOwner() {
        val key = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        fun signed(payload: String): SignedRecord {
            val bytes = payload.toByteArray(Charsets.UTF_8)
            val signature = Signature.getInstance("SHA256withECDSA").apply {
                initSign(key.private); update(bytes)
            }.sign()
            return SignedRecord(bytes, signature)
        }
        val hash = MessageDigest.getInstance("SHA-256").digest(first.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        val second = """{"owner":"account-a","previous_sha256":"$hash","schema":1,"sequence":2,"session_id":"session-a","type":"interruption_begin"}"""
        val a = signed(first)
        val b = signed(second)
        val point = (key.public as ECPublicKey).w
        fun coordinate(value: java.math.BigInteger) = value.toByteArray().let {
            if (it.size >= 32) it.copyOfRange(it.size - 32, it.size) else ByteArray(32 - it.size) + it
        }
        val publicKey = byteArrayOf(4) + coordinate(point.affineX) + coordinate(point.affineY)
        SignedRecords.verifyChain(listOf(a, b), publicKey, "account-a")
        for (chain in listOf(listOf(b, a), listOf(b), listOf(a, a), listOf(a, b, b))) {
            assertThrows(Exception::class.java) { SignedRecords.verifyChain(chain, publicKey, "account-a") }
        }
        assertThrows(Exception::class.java) { SignedRecords.verifyChain(listOf(a, b), publicKey, "account-b") }
        val altered = SignedRecord(first.replace("segment", "pause").toByteArray(Charsets.UTF_8), a.signature)
        assertThrows(Exception::class.java) { SignedRecords.verifyChain(listOf(altered), publicKey, "account-a") }
        val corrupt = a.signature.copyOf()
        corrupt[corrupt.lastIndex] = (corrupt.last().toInt() xor 1).toByte()
        assertThrows(Exception::class.java) {
            SignedRecords.verifyChain(listOf(SignedRecord(a.payload, corrupt)), publicKey, "account-a")
        }
        val brokenLink = signed(second.replace(hash, "0".repeat(64)))
        assertThrows(Exception::class.java) { SignedRecords.verifyChain(listOf(a, brokenLink), publicKey, "account-a") }
    }
}
