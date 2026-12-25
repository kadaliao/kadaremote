package com.kadaliao.kadaremote

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.kadaliao.kadaremote.core.DeviceIdentity
import com.kadaliao.kadaremote.core.randomBytes
import com.kadaliao.kadaremote.core.replaceWith
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * The private key of this device. Android's keystore cannot hold Ed25519 keys on every
 * version, so it holds a key that the file is encrypted with.
 */
object Vault {
    private const val ALIAS = "identity"
    private const val CIPHER = "AES/GCM/NoPadding"
    /** Nonce, key and tag. */
    private const val SAVED_SIZE = 12L + 32 + 16

    fun identity(context: Context): DeviceIdentity {
        val file = File(context.filesDir, "identity")
        val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val saved = keys.getKey(ALIAS, null) as SecretKey?
        if (saved != null && file.length() == SAVED_SIZE) {
            val data = file.readBytes()
            val cipher = Cipher.getInstance(CIPHER).apply { init(Cipher.DECRYPT_MODE, saved, GCMParameterSpec(128, data, 0, 12)) }
            return DeviceIdentity(cipher.doFinal(data, 12, data.size - 12))
        }
        // The first launch, or the key is gone for good or incomplete; computers will ask for a code again.
        val seed = randomBytes(32)
        val cipher = Cipher.getInstance(CIPHER).apply { init(Cipher.ENCRYPT_MODE, saved ?: generate()) }
        file.replaceWith(cipher.iv + cipher.doFinal(seed))
        return DeviceIdentity(seed)
    }

    private fun generate(): SecretKey = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
        init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).setKeySize(256).build())
        generateKey()
    }
}
