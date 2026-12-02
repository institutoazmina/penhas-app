import br.com.penhas.evidence.core.*
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.UUID

/** Ticket 05 contracts. All keys are disposable test fixtures. */
class EncryptedEvidenceTest {
    @Test fun legacyMigrationRetainsOriginalThroughFailuresAndResumes() {
        for (failure in listOf("key", "migration_metadata", "migration_cleanup", "none")) {
            val root = Files.createTempDirectory("penhas-migration").toFile()
            try {
                val legacy = EvidenceStore(root)
                val id = legacy.begin("a", UUID.randomUUID().toString(), 1, 8000)
                legacy.append(id, byteArrayOf(1, 0, 2, 0)); legacy.finish(id)
                val original = legacy.read(id)
                val hash = legacy.evidence(id).sha256
                legacy.receiveUpload(id, 200, """{"success":1,"data":{"id":42,"original_sha256":"$hash"}}""")
                val migrating = EvidenceStore(root, beforeWrite = {
                    if (it == failure) throw IOException("Injected migration failure")
                }, encryptionKey = {
                    if (failure == "key") throw IOException("Unavailable key")
                    key
                })
                migrating.recover()
                if (failure != "none") assertArrayEquals(original, legacy.audioFile(id).readBytes())
                else assertFalse(legacy.audioFile(id).exists())
                val reopened = EvidenceStore(root, encryptionKey = { key })
                reopened.recover()
                assertArrayEquals(original, reopened.read(id))
                assertEquals("uploaded", reopened.evidence(id).status)
                assertEquals("42", reopened.evidence(id).receipt)
                assertFalse(legacy.audioFile(id).exists())
                assertTrue(File(root, "$id/audio.penc").exists())
                reopened.recover()
                assertArrayEquals(original, reopened.read(id))
            } finally { root.deleteRecursively() }
        }
    }

    @Test fun unavailableKeyRecoveryIsOwnerScopedAndReversibleWithoutDeletingEvidence() {
        val root = Files.createTempDirectory("penhas-inaccessible").toFile()
        try {
            val store = EvidenceStore(root, encryptionKey = { key })
            val session = UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", session, 8000, 5, 10)
            capture.append(byteArrayOf(1, 0)); capture.stop()
            val id = store.list("a").single().id
            val path = File(root, "$id/audio.penc")
            val original = path.readBytes()
            val locked = EvidenceStore(root, encryptionKey = { throw IOException("Key unavailable") })
            locked.recover()
            assertEquals("inaccessible", locked.evidence(id).status)
            assertEquals("needs_user_action", locked.session(session, "a").state)
            assertEquals("encrypted_audio_inaccessible", locked.warningHistory("a").single()["reason"])
            assertTrue(locked.warningHistory("b").isEmpty())
            assertTrue(locked.list("b").isEmpty())
            assertThrows(Exception::class.java) { UploadBody.prepare(locked, id, "a") }
            locked.recover()
            assertEquals(1, locked.warningHistory("a").size)
            assertArrayEquals(original, path.readBytes())
            val unlocked = EvidenceStore(root, encryptionKey = { key })
            unlocked.recover()
            assertEquals("pending", unlocked.evidence(id).status)
            assertEquals("needs_user_action", unlocked.session(session, "a").state)
            assertArrayEquals(byteArrayOf(1, 0), unlocked.read(id).drop(44).toByteArray())
            assertArrayEquals(original, path.readBytes())
        } finally { root.deleteRecursively() }
    }

    @Test fun uploadCompletionAndRelaunchRemoveOnlyDisposableStaging() {
        val root = Files.createTempDirectory("penhas-staging").toFile()
        try {
            val store = EvidenceStore(root, encryptionKey = { key })
            val id = store.begin("a", UUID.randomUUID().toString(), 1, 8000)
            store.append(id, byteArrayOf(1, 0)); store.finish(id)
            val original = store.read(id)
            val ciphertext = File(root, "$id/audio.penc").readBytes()
            var body = UploadBody.prepare(store, id, "a")
            store.receiveUpload(id, 503, "")
            assertFalse(body.file.exists())
            assertEquals("pending", store.evidence(id).status)
            body = UploadBody.prepare(store, id, "a")
            val reopened = EvidenceStore(root, encryptionKey = { key })
            reopened.cleanupStaging(setOf(id))
            assertTrue(body.file.exists())
            reopened.cleanupStaging(emptySet())
            assertFalse(body.file.exists())
            body = UploadBody.prepare(reopened, id, "a")
            val hash = reopened.evidence(id).sha256
            reopened.receiveUpload(id, 200, """{"success":1,"data":{"id":42,"original_sha256":"$hash"}}""")
            assertFalse(body.file.exists())
            assertArrayEquals(original, reopened.read(id))
            assertArrayEquals(ciphertext, File(root, "$id/audio.penc").readBytes())
        } finally { root.deleteRecursively() }
    }

    @Test fun unavailableKeyPreventsNewCaptureWithoutReplacingRetainedEvidence() {
        val root = Files.createTempDirectory("penhas-locked").toFile()
        try {
            val store = EvidenceStore(root, encryptionKey = { key })
            val capture = CaptureSession(store, "a", UUID.randomUUID().toString(), 8000, 5, 10)
            capture.append(byteArrayOf(1, 0)); capture.stop()
            val id = store.list("a").single().id
            val ciphertext = File(root, "$id/audio.penc").readBytes()
            val locked = EvidenceStore(root, encryptionKey = { throw IOException("Key unavailable") })
            assertThrows(Exception::class.java) {
                CaptureSession(locked, "a", UUID.randomUUID().toString(), 8000, 5, 10)
            }
            assertEquals(1, locked.sessions("a").size)
            assertArrayEquals(ciphertext, File(root, "$id/audio.penc").readBytes())
            val unlocked = EvidenceStore(root, encryptionKey = { key })
            assertArrayEquals(byteArrayOf(1, 0), unlocked.read(id).drop(44).toByteArray())
        } finally { root.deleteRecursively() }
    }

    private val key = ByteArray(32) { 0x37 }

    @Test fun finalizedAudioIsEncryptedAndAuthenticatedReadPreservesOriginal() {
        val root = Files.createTempDirectory("penhas-encrypted").toFile()
        try {
            val store = EvidenceStore(root, encryptionKey = { key })
            val pcm = ByteArray(16000) { 0x51 }
            val capture = CaptureSession(store, "a", UUID.randomUUID().toString(), 8000, 5, 10)
            capture.append(pcm)
            capture.stop()
            val record = store.list("a").single()
            val encrypted = File(root, "${record.id}/audio.penc").readBytes()
            assertFalse(encrypted.take(4).toByteArray().contentEquals("RIFF".toByteArray()))
            assertFalse(encrypted.toList().windowed(pcm.size).any { it == pcm.toList() })
            assertFalse(File(root, "${record.id}/audio.wav").exists())
            assertFalse(File(root, "${record.id}/capture.part").exists())
            val reopened = EvidenceStore(root, encryptionKey = { key })
            val original = reopened.read(record.id)
            assertArrayEquals("RIFF".toByteArray(), original.take(4).toByteArray())
            assertArrayEquals(pcm, original.drop(44).toByteArray())
            assertEquals(16044, original.size)
            assertEquals(record.sha256, reopened.evidence(record.id).sha256)
            assertTrue(reopened.list("b").isEmpty())
        } finally { root.deleteRecursively() }
    }

    @Test fun tamperedCiphertextCannotBeReadOrStagedForUpload() {
        val root = Files.createTempDirectory("penhas-tampered").toFile()
        try {
            val store = EvidenceStore(root, encryptionKey = { key })
            val id = store.begin("a", UUID.randomUUID().toString(), 1, 8000)
            store.append(id, byteArrayOf(1, 0, 2, 0)); store.finish(id)
            val path = File(root, "$id/audio.penc")
            val bytes = path.readBytes()
            bytes[bytes.lastIndex] = (bytes.last().toInt() xor 1).toByte()
            path.writeBytes(bytes)
            val reopened = EvidenceStore(root, encryptionKey = { key })
            assertThrows(Exception::class.java) { reopened.read(id) }
            assertThrows(Exception::class.java) { UploadBody.prepare(reopened, id, "a") }
            assertArrayEquals(bytes, path.readBytes())
            assertFalse(File(root, "$id/upload.body").exists())
        } finally { root.deleteRecursively() }
    }

    @Test fun wrongOrUnavailableKeyRetainsCiphertextAndRejectsRead() {
        val root = Files.createTempDirectory("penhas-key-loss").toFile()
        try {
            val store = EvidenceStore(root, encryptionKey = { key })
            val id = store.begin("a", UUID.randomUUID().toString(), 1, 8000)
            store.append(id, byteArrayOf(1, 0)); store.finish(id)
            val path = File(root, "$id/audio.penc")
            val retained = path.readBytes()
            val wrong = EvidenceStore(root, encryptionKey = { ByteArray(32) { 0x38 } })
            assertThrows(Exception::class.java) { wrong.read(id) }
            val unavailable = EvidenceStore(root, encryptionKey = { throw IOException("Key unavailable") })
            assertThrows(Exception::class.java) { unavailable.read(id) }
            assertThrows(Exception::class.java) { UploadBody.prepare(unavailable, id, "a") }
            assertArrayEquals(retained, path.readBytes())
        } finally { root.deleteRecursively() }
    }

    @Test fun recoveryEncryptsPartialAudioAndKeepsSampleDerivedDuration() {
        val root = Files.createTempDirectory("penhas-encrypted-recovery").toFile()
        try {
            val store = EvidenceStore(root, encryptionKey = { key })
            val session = UUID.randomUUID().toString()
            val capture = CaptureSession(store, "a", session, 8000, 5, 10)
            capture.append(ByteArray(16000) { 0x51 })
            val reopened = EvidenceStore(root, encryptionKey = { key })
            reopened.recover()
            val record = reopened.list("a").single()
            assertEquals("needs_user_action", reopened.session(session, "a").state)
            assertEquals(1000L, reopened.session(session, "a").elapsedMs)
            assertEquals(16044, reopened.read(record.id).size)
            assertTrue(File(root, "${record.id}/audio.penc").exists())
            assertFalse(File(root, "${record.id}/audio.wav").exists())
            reopened.recover()
            assertArrayEquals(ByteArray(16000) { 0x51 }, reopened.read(record.id).drop(44).toByteArray())
        } finally { root.deleteRecursively() }
    }

    @Test fun unavailableEncryptionKeyDoesNotDestroyUnencryptedOriginal() {
        val root = Files.createTempDirectory("penhas-encrypt-failure").toFile()
        try {
            val store = EvidenceStore(root, encryptionKey = { throw IOException("Key unavailable") })
            val id = store.begin("a", UUID.randomUUID().toString(), 1, 8000)
            store.append(id, byteArrayOf(1, 0, 2, 0))
            assertThrows(Exception::class.java) { store.finish(id) }
            val retained = listOf("capture.part", "audio.wav")
                .map { File(root, "$id/$it") }.filter { it.exists() }.map { it.readBytes() }
            assertTrue(retained.any { it.drop(44).toByteArray().contentEquals(byteArrayOf(1, 0, 2, 0)) })
            assertNotEquals("pending", store.evidence(id).status)
        } finally { root.deleteRecursively() }
    }
}
