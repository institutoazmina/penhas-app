package br.com.penhas.evidence

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.File
import java.io.FileOutputStream
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Device data key wrapped by a non-exportable Keystore key; never cleared at logout. */
internal object EvidenceKey {
    private const val alias = "penhas.evidence.audio.v1"

    @Synchronized fun load(root: File): ByteArray {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val wrapped = File(root, "audio-key.wrapped")
        val existing = store.getKey(alias, null) as? SecretKey
        if (wrapped.exists()) {
            checkNotNull(existing) { "Retained audio key unavailable" }
            val bytes = wrapped.readBytes()
            require(bytes.size == 60) { "Invalid wrapped audio key" }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, existing, GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
            cipher.updateAAD(alias.toByteArray(Charsets.UTF_8))
            return cipher.doFinal(bytes.copyOfRange(12, bytes.size)).also { require(it.size == 32) }
        }
        // Missing wrapping material is never silently replaced.
        check(existing == null && !File(root, "key-provisioned").exists() &&
            root.listFiles().orEmpty().none { File(it, "audio.penc").exists() }) {
            "Retained audio key unavailable"
        }
        val wrapping = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true).build())
        }.generateKey()
        val key = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, wrapping) }
        cipher.updateAAD(alias.toByteArray(Charsets.UTF_8))
        val bytes = cipher.iv + cipher.doFinal(key)
        val temp = File(root, "audio-key.tmp")
        FileOutputStream(temp).use { it.write(bytes); it.fd.sync() }
        check(temp.renameTo(wrapped))
        FileOutputStream(File(root, "key-provisioned")).use { it.write("v1".toByteArray()); it.fd.sync() }
        return key
    }
}
