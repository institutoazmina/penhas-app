import br.com.penhas.evidence.core.EvidenceStore
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files
import java.util.UUID

class EvidenceStoreTest {
    @Test fun uploadFailureAndReceiptBothRetainOriginalAcrossRelaunch() {
        val root = Files.createTempDirectory("penhas-evidence").toFile()
        try {
            val store = EvidenceStore(root)
            val id = store.begin("a", UUID.randomUUID().toString(), 1, 8000)
            store.append(id, byteArrayOf(1, 0, 2, 0)); store.finish(id)
            val original = store.read(id)
            store.receiveUpload(id, 503, "unavailable")
            assertEquals("pending", store.evidence(id).status)
            store.receiveUpload(id, 200, """{"success":0}""")
            assertEquals("pending", store.evidence(id).status)
            store.receiveUpload(id, 200, """{"success":1,"data":{"id":42,"original_sha256":"wrong"}}""")
            assertEquals("pending", store.evidence(id).status)
            val checksum = store.evidence(id).sha256
            store.receiveUpload(id, 200, """{"success":1,"data":{"id":42,"original_sha256":"$checksum"}}""")
            val reopened = EvidenceStore(root)
            assertEquals("uploaded", reopened.evidence(id).status)
            assertEquals("42", reopened.evidence(id).receipt)
            assertArrayEquals(original, reopened.read(id))
        } finally { root.deleteRecursively() }
    }

    @Test fun recoveryRepairsUnfinishedAudioWithoutMixingAccounts() {
        val root = Files.createTempDirectory("penhas-evidence").toFile()
        try {
            val store = EvidenceStore(root)
            val id = store.begin("account-a", UUID.randomUUID().toString(), 1, 16000)
            store.append(id, byteArrayOf(1, 0, 2, 0))
            val reopened = EvidenceStore(root)
            reopened.recover()
            assertTrue(reopened.list("account-b").isEmpty())
            assertTrue(reopened.evidence(id).recovered)
            assertEquals("pending", reopened.evidence(id).status)
            assertArrayEquals(byteArrayOf(1, 0, 2, 0), reopened.read(id).drop(44).toByteArray())
            reopened.recover()
            assertEquals(48, reopened.read(id).size)
        } finally { root.deleteRecursively() }
    }

    @Test fun finalizedRecordingSurvivesReopeningWithOriginalSamples() {
        val root = Files.createTempDirectory("penhas-evidence").toFile()
        try {
            val store = EvidenceStore(root)
            val id = store.begin("account-a", UUID.randomUUID().toString(), 1, 16000)
            val samples = byteArrayOf(0, 0, -1, 127, 0, -128, 1, 0)
            store.append(id, samples)
            store.finish(id)
            val reopened = EvidenceStore(root)
            assertEquals("pending", reopened.list("account-a").single().status)
            val wav = reopened.read(id)
            assertEquals("RIFF", String(wav.copyOfRange(0, 4)))
            assertEquals(52, wav.size)
            assertArrayEquals(samples, wav.copyOfRange(44, 52))
        } finally { root.deleteRecursively() }
    }
}
