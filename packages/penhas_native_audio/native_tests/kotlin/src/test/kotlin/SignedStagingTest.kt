import br.com.penhas.evidence.core.EvidenceStore
import java.io.File
import java.nio.file.Files
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test

class SignedStagingTest {
    @Test fun logoutAndLostCompletionReconcileOnlyUnownedStaging() {
        val root = Files.createTempDirectory("signed-staging").toFile()
        try {
            val active = UUID.randomUUID().toString()
            val orphan = UUID.randomUUID().toString()
            val scope = File(root, "signed/${"a".repeat(64)}")
            for (session in listOf(active, orphan)) {
                val directory = File(scope, session).apply { mkdirs() }
                for (name in listOf("signed-upload.body", "signed-records.json", "delivery-1.json", "sync-state.json", "private-key")) {
                    File(directory, name).writeText(name)
                }
            }
            val original = File(root, "${UUID.randomUUID()}/audio.penc")
            original.parentFile.mkdirs(); original.writeText("retained-original")
            // Cancellation requested; transport still owns the active body.
            EvidenceStore(root).cleanupStaging(setOf("signed:$active"))
            assertTrue(File(scope, "$active/signed-upload.body").exists())
            assertFalse(File(scope, "$orphan/signed-upload.body").exists())
            // Lost completion followed by process restart with no live transport.
            EvidenceStore(root).cleanupStaging(emptySet())
            assertFalse(File(scope, "$active/signed-upload.body").exists())
            for (session in listOf(active, orphan)) {
                for (name in listOf("signed-records.json", "delivery-1.json", "sync-state.json", "private-key")) {
                    assertEquals(name, File(scope, "$session/$name").readText())
                }
            }
            assertEquals("retained-original", original.readText())
        } finally { root.deleteRecursively() }
    }
}
