package br.com.penhas.evidence.core

import org.json.JSONObject
import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec

data class SignedRecord(val payload: ByteArray, val signature: ByteArray)

/** Wire profile is specified in docs/native-audio-manifest-v1.md. */
object SignedRecords {
    fun validateManifest(payload: ByteArray) {
        val text = payload.toString(Charsets.UTF_8)
        require(canonicalize(text).contentEquals(payload))
        val f = JSONObject(text)
        fun string(name: String): String = (f.get(name) as String).also { require(it.isNotEmpty()) }
        fun number(name: String): Long = (f.get(name) as Number).toLong()
        fun hash(value: String) = Regex("[0-9a-f]{64}").matches(value)
        fun date(name: String) {
            val value = string(name)
            require(Regex("""\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z""").matches(value))
            val format = java.text.SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", java.util.Locale.US)
            format.isLenient = false; format.timeZone = java.util.TimeZone.getTimeZone("UTC")
            require(format.parse(value) != null)
        }
        val common = "schema owner session_id sequence type key_id previous_sha256 declared_at clock_identity monotonic_ns app_version os_version source reason".split(" ").toSet()
        val type = string("type")
        val extra = (if (type == "segment") "audio_sha256 audio_bytes container codec sample_rate channels frames started_at ended_at"
            else "captured_frames audio_end_at gap_bounds").split(" ").toSet()
        require(f.keys().asSequence().toSet() == common + extra)
        require(number("schema") == 1L && number("sequence") > 0)
        require(java.util.UUID.fromString(string("session_id")).toString() == string("session_id").lowercase())
        require(hash(string("key_id")))
        val previous = f.get("previous_sha256") as String
        require(if (number("sequence") == 1L) previous.isEmpty() else hash(previous))
        require(string("source") in listOf("user", "os_callback", "native_observation", "recovery_inference"))
        for (name in listOf("owner", "clock_identity", "app_version", "os_version", "reason")) string(name)
        val clock = number("monotonic_ns")
        require(string("clock_identity") != "unknown" || clock == 0L)
        date("declared_at")
        if (type == "segment") {
            require(string("container") == "wav" && string("codec") == "pcm_s16le")
            require(number("channels") == 1L && number("sample_rate") > 0 && number("frames") > 0)
            require(hash(string("audio_sha256")) && number("audio_bytes") == 44 + number("frames") * 2)
            date("started_at"); date("ended_at")
        } else {
            require(type in listOf("start", "pause", "resume", "resume_attempt", "stop", "interruption_begin", "interruption_end",
                "capture_error", "clock_change", "recovery", "recovery_warning"))
            require(string("gap_bounds") in listOf("estimated", "not_applicable"))
            number("captured_frames")
            if (string("audio_end_at") != "unknown") date("audio_end_at")
        }
    }

    fun canonicalize(json: String): ByteArray {
        val text = json.trim()
        require(text.startsWith("{") && text.endsWith("}"))
        val pattern = Regex("""\s*"([a-z][a-z0-9_]*)"\s*:\s*("[A-Za-z0-9_.:/+@ -]*"|0|[1-9][0-9]*)\s*""")
        val fields = sortedMapOf<String, String>()
        for (pair in text.substring(1, text.length - 1).split(",")) {
            val match = requireNotNull(pattern.matchEntire(pair))
            val (key, value) = match.destructured
            require(key !in fields)
            if (!value.startsWith("\"")) require(value.toLong() <= 9_007_199_254_740_991L)
            fields[key] = value
        }
        return fields.entries.joinToString(",", "{", "}") { "\"${it.key}\":${it.value}" }.toByteArray(Charsets.UTF_8)
    }

    fun verifyChain(records: List<SignedRecord>, publicKey: ByteArray, owner: String) {
        require(records.isNotEmpty() && owner.isNotEmpty())
        require(publicKey.size == 65 && publicKey[0] == 4.toByte())
        val parameters = AlgorithmParameters.getInstance("EC").apply { init(ECGenParameterSpec("secp256r1")) }
            .getParameterSpec(ECParameterSpec::class.java)
        val point = ECPoint(BigInteger(1, publicKey.copyOfRange(1, 33)), BigInteger(1, publicKey.copyOfRange(33, 65)))
        val key = KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(point, parameters))
        var previous = ""
        var session: String? = null
        records.forEachIndexed { index, record ->
            val text = record.payload.toString(Charsets.UTF_8)
            require(canonicalize(text).contentEquals(record.payload))
            val fields = JSONObject(text)
            require(fields.get("schema") is Number && fields.get("sequence") is Number)
            for (field in listOf("owner", "session_id", "previous_sha256", "type")) {
                require(fields.get(field) is String)
            }
            require(fields.getInt("schema") == 1 && fields.getString("owner") == owner)
            require(fields.getLong("sequence") == index.toLong() + 1)
            require(fields.getString("previous_sha256") == previous)
            val currentSession = fields.getString("session_id")
            require(currentSession.isNotEmpty() && (session == null || session == currentSession))
            require(fields.getString("type").isNotEmpty())
            session = currentSession
            val verifier = Signature.getInstance("SHA256withECDSA")
            verifier.initVerify(key); verifier.update(record.payload)
            require(verifier.verify(record.signature))
            previous = MessageDigest.getInstance("SHA-256").digest(record.payload).joinToString("") { "%02x".format(it) }
        }
    }
}
