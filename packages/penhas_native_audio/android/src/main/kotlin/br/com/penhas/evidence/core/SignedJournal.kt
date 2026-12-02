package br.com.penhas.evidence.core

import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest

import org.json.JSONArray
import org.json.JSONObject

private const val SHA256 = "SHA-256"

/** One serialized owner per session directory, like EvidenceStore. */
class SignedJournal(internal val root: File, internal val publicKey: ByteArray, internal val owner: String,
    private val sign: (ByteArray) -> ByteArray, private val beforeCommit: () -> Unit = {}) {
    init { check(root.isDirectory || root.mkdirs()) }
    private val file get() = File(root, "signed-records.json")
    fun commit(fields: JSONObject) {
        val history = records()
        val manifest = JSONObject(fields.toString())
            .put("schema", 1).put("owner", owner)
            .put("key_id", hex(MessageDigest.getInstance(SHA256).digest(publicKey)))
            .put("sequence", history.size + 1)
            .put("previous_sha256", history.lastOrNull()?.let {
                hex(MessageDigest.getInstance(SHA256).digest(it.payload))
            } ?: "")
        append(SignedRecords.canonicalize(manifest.toString()))
    }
    private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it) }
    private fun bytes(text: String): ByteArray {
        require(text.length % 2 == 0)
        return text.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    }
    fun records(): List<SignedRecord> {
        if (!file.exists()) return emptyList()
        val array = JSONArray(file.readText())
        val records = (0 until array.length()).map { index ->
            val row = array.getJSONObject(index)
            SignedRecord(bytes(row.getString("payload")), bytes(row.getString("signature")))
        }
        validate(records)
        return records
    }
    private fun validate(records: List<SignedRecord>) {
        SignedRecords.verifyChain(records, publicKey, owner)
        val keyID = hex(MessageDigest.getInstance(SHA256).digest(publicKey))
        for (record in records) {
            SignedRecords.validateManifest(record.payload)
            require(JSONObject(record.payload.toString(Charsets.UTF_8)).getString("key_id") == keyID)
        }
    }
    fun append(payload: ByteArray) {
        SignedRecords.validateManifest(payload)
        val candidate = records() + SignedRecord(payload, sign(payload))
        validate(candidate)
        val json = JSONArray(candidate.map {
            JSONObject().put("payload", hex(it.payload)).put("signature", hex(it.signature))
        })
        val temp = File(root, "signed-records.tmp")
        FileOutputStream(temp).use { it.write(json.toString().toByteArray(Charsets.UTF_8)); it.fd.sync() }
        beforeCommit()
        check(temp.renameTo(file))
    }
}
