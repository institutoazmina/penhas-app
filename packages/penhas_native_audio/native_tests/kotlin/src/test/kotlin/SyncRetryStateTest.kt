import br.com.penhas.evidence.core.SyncRetryState
import java.nio.file.Files
import org.junit.Assert.*
import org.junit.Test

class SyncRetryStateTest {
    @Test fun serverBackpressurePersistsAcrossRelaunch() {
        val root = Files.createTempDirectory("retry-state").toFile()
        try {
            val state = SyncRetryState(root)
            state.failure(503, 1000, retryAfterSeconds = 900)
            assertEquals(901000L, SyncRetryState(root).snapshot()["nextRetryAtMs"])
            state.reset()
            state.failure(429, 1000, retryAfterSeconds = -1)
            assertEquals(61000L, state.snapshot()["nextRetryAtMs"])
        } finally { root.deleteRecursively() }
    }
    @Test fun retryAndCredentialBlockSurviveRelaunchAndFailedCommit() {
        val root = Files.createTempDirectory("retry-state").toFile()
        try {
            val state = SyncRetryState(root)
            state.failure(503, 1000)
            assertEquals("waiting_retry", SyncRetryState(root).snapshot()["status"])
            assertEquals(61000L, state.snapshot()["nextRetryAtMs"])
            val broken = SyncRetryState(root, checkpoint = { error("injected") })
            assertThrows(Exception::class.java) { broken.failure(401, 2000) }
            assertEquals(1, state.snapshot()["attempts"])
            state.failure(401, 2000)
            val reopened = SyncRetryState(root)
            assertEquals("action_required", reopened.snapshot()["status"])
            assertEquals("credentials", reopened.snapshot()["reason"])
            reopened.reset()
            assertEquals("pending", state.snapshot()["status"])
            state.failure(200, 3000)
            assertEquals("invalid_receipt", state.snapshot()["reason"])
        } finally { root.deleteRecursively() }
    }
}
