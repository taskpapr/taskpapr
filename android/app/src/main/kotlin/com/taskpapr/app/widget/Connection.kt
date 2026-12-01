package com.taskpapr.app.widget

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import com.taskpapr.app.R
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Where the widget talks to and with which API key.
 *
 * The key is a per-user taskpapr API key (tp_…), created by the user in the
 * site's Settings and pasted once into [SetupActivity]. It's stored encrypted
 * with an AES key that lives in the Android Keystore and never leaves it, so
 * the ciphertext in SharedPreferences is useless on its own. The raw key is
 * never logged.
 *
 * androidx.security:security-crypto (EncryptedSharedPreferences) would do the
 * same but is deprecated, so this uses the Keystore directly.
 */
object Connection {
    private const val PREFS = "widget_connection"
    private const val KEY_CIPHERTEXT = "api_key"
    private const val KEY_ORIGIN = "origin_override"
    private const val KEYSTORE_ALIAS = "taskpapr_widget_api_key"

    /** Server origin, e.g. https://app.taskpapr.com (no trailing slash). */
    fun origin(context: Context): String {
        val res = context.resources
        if (res.getBoolean(R.bool.allow_origin_override)) {
            prefs(context).getString(KEY_ORIGIN, null)?.let { return it }
        }
        return res.getString(R.string.server_origin)
    }

    /** Debug builds only: point the widget (and app links) at another server. */
    fun setOriginOverride(context: Context, origin: String?) {
        if (!allowsOverride(context)) return
        prefs(context).edit().apply {
            if (origin.isNullOrBlank()) remove(KEY_ORIGIN) else putString(KEY_ORIGIN, origin.trimEnd('/'))
        }.apply()
    }

    /** Decrypted key, cached in memory: the Keystore round-trip isn't free. */
    @Volatile private var cachedKey: String? = null

    fun apiKey(context: Context): String? {
        val stored = prefs(context).getString(KEY_CIPHERTEXT, null) ?: return null.also { cachedKey = null }
        cachedKey?.let { return it }
        return try {
            val bytes = Base64.decode(stored, Base64.NO_WRAP)
            val iv = bytes.copyOfRange(0, 12)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(128, iv))
            String(cipher.doFinal(bytes, 12, bytes.size - 12), Charsets.UTF_8).also { cachedKey = it }
        } catch (e: Exception) {
            // The Keystore key is gone (e.g. app data restored elsewhere) or
            // the ciphertext is damaged: treat as not connected.
            null
        }
    }

    fun setApiKey(context: Context, key: String) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        val out = cipher.iv + cipher.doFinal(key.toByteArray(Charsets.UTF_8))
        prefs(context).edit().putString(KEY_CIPHERTEXT, Base64.encodeToString(out, Base64.NO_WRAP)).commit()
        cachedKey = key
    }

    fun clearApiKey(context: Context) {
        prefs(context).edit().remove(KEY_CIPHERTEXT).commit()
        cachedKey = null
    }

    /** Cheap check (no decryption): is a key stored? */
    fun isConnected(context: Context) = prefs(context).contains(KEY_CIPHERTEXT)

    fun allowsOverride(context: Context) = context.resources.getBoolean(R.bool.allow_origin_override)

    /** Origins a debug build accepts from an intent (test/android.sh): the
     *  test host's throwaway server only, never an arbitrary site. */
    fun isLocalTestOrigin(origin: String) =
        Regex("""^http://(localhost|127\.0\.0\.1)(:\d{1,5})?$""").matches(origin.trimEnd('/'))

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun secretKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(KEYSTORE_ALIAS, null) as? SecretKey)?.let { return it }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(
                KEYSTORE_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return gen.generateKey()
    }
}
