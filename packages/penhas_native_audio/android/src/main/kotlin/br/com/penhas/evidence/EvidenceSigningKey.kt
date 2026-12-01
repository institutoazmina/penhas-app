package br.com.penhas.evidence

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import br.com.penhas.evidence.core.SignedJournal
import java.io.File
import java.io.FileOutputStream
import java.security.*
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec

/** Hardware protection is locally reported, not verified attestation. */
internal class EvidenceSigningKey private constructor(
    val publicKey: ByteArray, val protection: String, private val key: PrivateKey
) {
    fun sign(payload: ByteArray): ByteArray = Signature.getInstance("SHA256withECDSA").run {
        initSign(key); update(payload); sign()
    }
    fun journal(root: File, owner: String) = SignedJournal(root, publicKey, owner, ::sign)

    companion object {
        @Synchronized fun load(root: File, owner: String): EvidenceSigningKey {
            require(owner.isNotEmpty())
            val scope = MessageDigest.getInstance("SHA-256").digest(owner.toByteArray(Charsets.UTF_8))
                .joinToString("") { "%02x".format(it) }
            val alias = "penhas.evidence.signing.v1.$scope"
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            val marker = File(root, "signing-key-id")
            if (!store.containsAlias(alias)) {
                check(!marker.exists() && !File(root, "signed-records.json").exists()) { "Signing key unavailable" }
                KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
                    initialize(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                        .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                        .setDigests(KeyProperties.DIGEST_SHA256).build())
                }.generateKeyPair()
            }
            val key = store.getKey(alias, null) as PrivateKey
            val point = (store.getCertificate(alias).publicKey as ECPublicKey).w
            fun coordinate(n: java.math.BigInteger) = n.toByteArray().let {
                if (it.size >= 32) it.takeLast(32).toByteArray() else ByteArray(32 - it.size) + it
            }
            val publicKey = byteArrayOf(4) + coordinate(point.affineX) + coordinate(point.affineY)
            val identifier = MessageDigest.getInstance("SHA-256").digest(publicKey)
            if (marker.exists()) check(marker.readBytes().contentEquals(identifier))
            else {
                check(root.isDirectory || root.mkdirs())
                val temp = File(root, "signing-key-id.tmp")
                FileOutputStream(temp).use { it.write(identifier); it.fd.sync() }
                check(temp.renameTo(marker))
            }
            val info = KeyFactory.getInstance(key.algorithm, "AndroidKeyStore").getKeySpec(key, KeyInfo::class.java)
            return EvidenceSigningKey(publicKey,
                if (info.isInsideSecureHardware) "hardware_reported" else "keystore_software", key)
        }
    }
}
