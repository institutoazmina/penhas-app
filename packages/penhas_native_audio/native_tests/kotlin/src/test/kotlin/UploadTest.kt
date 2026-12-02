import br.com.penhas.evidence.core.*
import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files
import java.util.UUID

class UploadTest {
    @Test fun uploadRejectsActiveFilesAndIncludesFinalizedOriginal() {
        val root = Files.createTempDirectory("penhas-upload").toFile()
        try {
            val store = EvidenceStore(root)
            val id = store.begin("a", UUID.randomUUID().toString(), 1, 8000)
            store.append(id, byteArrayOf(1, 0, 2, 0))
            assertThrows(Exception::class.java) { UploadBody.prepare(store, id, "a") }
            store.finish(id)
            assertThrows(Exception::class.java) { UploadBody.prepare(store, id, "b") }
            val body = UploadBody.prepare(store, id, "a")
            val text = body.file.readText(Charsets.ISO_8859_1)
            assertTrue(text.contains(String(store.read(id), Charsets.ISO_8859_1)))
            assertTrue(text.contains("name=\"event_sequence\"\r\n\r\n1"))
            assertTrue(text.contains("filename=\"audio.wav\""))
        } finally { root.deleteRecursively() }
    }
}
