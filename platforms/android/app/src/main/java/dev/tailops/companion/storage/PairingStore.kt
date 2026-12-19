package dev.tailops.companion.storage

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import dev.tailops.companion.protocol.CompanionPairingPayload
import dev.tailops.companion.protocol.TailOpsCompanionCrypto
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

data class PairedMac(
    val pairingID: String,
    val host: String,
    val port: Int,
    val name: String,
    val secret: String
)

/**
 * Non-secret event log entry. Never stores OTP digits.
 */
data class CompanionActivityEntry(
    val timestampMillis: Long,
    val kind: String,
    val source: String,
    val status: String,
    val succeeded: Boolean,
    val isTest: Boolean = false
)

object PairingStore {
    private const val PREFS_NAME = "tailops_companion_state"
    private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
    private const val KEY_ALIAS = "tailops_companion_pairing_wrap_v1"

    private const val KEY_PAIRING_ID = "pairing_id"
    private const val KEY_HOST = "host"
    private const val KEY_PORT = "port"
    private const val KEY_NAME = "name"
    private const val KEY_SECRET_CIPHERTEXT = "secret_ct"
    private const val KEY_SECRET_IV = "secret_iv"
    private const val KEY_FORWARDING_ENABLED = "forwarding_enabled"
    private const val KEY_ACTIVITY_LOG = "activity_log"
    private const val KEY_REDACTION_SEEN_AT = "redaction_seen_at"
    private const val MAX_LOG_ENTRIES = 12

    private val _stateVersion = MutableStateFlow(0L)
    val stateVersion: StateFlow<Long> = _stateVersion.asStateFlow()

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    @Synchronized
    fun savePairing(context: Context, payload: CompanionPairingPayload) {
        val (ivB64, ctB64) = encryptSecret(payload.secret)
        prefs(context).edit()
            .putString(KEY_PAIRING_ID, payload.pairingID)
            .putString(KEY_HOST, payload.host)
            .putInt(KEY_PORT, payload.port)
            .putString(KEY_NAME, payload.name)
            .putString(KEY_SECRET_IV, ivB64)
            .putString(KEY_SECRET_CIPHERTEXT, ctB64)
            .putBoolean(KEY_FORWARDING_ENABLED, true)
            .apply()
        notifyChanged()
    }

    @Synchronized
    fun currentPairingID(context: Context): String? {
        val p = prefs(context)
        if (p.getString(KEY_SECRET_CIPHERTEXT, null) == null) return null
        return p.getString(KEY_PAIRING_ID, null)
    }

    fun hasPairing(context: Context): Boolean = currentPairingID(context) != null

    @Synchronized
    fun loadActivePairing(context: Context, expectedPairingID: String): PairedMac? {
        val p = prefs(context)
        if (!p.getBoolean(KEY_FORWARDING_ENABLED, true)) return null
        val pairingID = p.getString(KEY_PAIRING_ID, null) ?: return null
        if (pairingID != expectedPairingID) return null
        return loadPairingUnlocked(p)
    }

    @Synchronized
    fun loadPairing(context: Context): PairedMac? = loadPairingUnlocked(prefs(context))

    private fun loadPairingUnlocked(p: android.content.SharedPreferences): PairedMac? {
        val pairingID = p.getString(KEY_PAIRING_ID, null) ?: return null
        val host = p.getString(KEY_HOST, null) ?: return null
        val port = p.getInt(KEY_PORT, 0)
        val name = p.getString(KEY_NAME, null) ?: host
        val ivB64 = p.getString(KEY_SECRET_IV, null) ?: return null
        val ctB64 = p.getString(KEY_SECRET_CIPHERTEXT, null) ?: return null
        if (port !in 1..65535) return null
        val secret = runCatching { decryptSecret(ivB64, ctB64) }.getOrNull() ?: return null
        return PairedMac(
            pairingID = pairingID,
            host = host,
            port = port,
            name = name,
            secret = secret
        )
    }

    @Synchronized
    fun clearPairing(context: Context) {
        prefs(context).edit()
            .remove(KEY_PAIRING_ID)
            .remove(KEY_HOST)
            .remove(KEY_PORT)
            .remove(KEY_NAME)
            .remove(KEY_SECRET_IV)
            .remove(KEY_SECRET_CIPHERTEXT)
            .apply()
        notifyChanged()
    }

    @Synchronized
    fun isForwardingEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_FORWARDING_ENABLED, true)

    @Synchronized
    fun setForwardingEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY_FORWARDING_ENABLED, enabled).apply()
        notifyChanged()
    }

    fun recordRedactionSeen(context: Context, timestampMillis: Long = System.currentTimeMillis()) {
        prefs(context).edit().putLong(KEY_REDACTION_SEEN_AT, timestampMillis).apply()
        notifyChanged()
    }

    fun lastRedactionSeenAt(context: Context): Long =
        prefs(context).getLong(KEY_REDACTION_SEEN_AT, 0L)

    fun clearRedactionWarning(context: Context) {
        prefs(context).edit().remove(KEY_REDACTION_SEEN_AT).apply()
        notifyChanged()
    }

    fun appendActivity(context: Context, entry: CompanionActivityEntry) {
        val existing = loadActivity(context).toMutableList()
        existing.add(0, entry)
        val trimmed = existing.take(MAX_LOG_ENTRIES)
        val array = JSONArray()
        for (item in trimmed) {
            array.put(
                JSONObject().apply {
                    put("ts", item.timestampMillis)
                    put("kind", item.kind)
                    put("source", item.source)
                    put("status", item.status)
                    put("ok", item.succeeded)
                    put("test", item.isTest)
                }
            )
        }
        prefs(context).edit().putString(KEY_ACTIVITY_LOG, array.toString()).apply()
        notifyChanged()
    }

    fun loadActivity(context: Context): List<CompanionActivityEntry> {
        val raw = prefs(context).getString(KEY_ACTIVITY_LOG, null) ?: return emptyList()
        return runCatching {
            val array = JSONArray(raw)
            buildList(array.length()) {
                for (i in 0 until array.length()) {
                    val obj = array.getJSONObject(i)
                    add(
                        CompanionActivityEntry(
                            timestampMillis = obj.getLong("ts"),
                            kind = obj.getString("kind"),
                            source = obj.getString("source"),
                            status = obj.getString("status"),
                            succeeded = obj.getBoolean("ok"),
                            isTest = obj.optBoolean("test", false)
                        )
                    )
                }
            }
        }.getOrDefault(emptyList())
    }

    private fun notifyChanged() {
        _stateVersion.value = _stateVersion.value + 1
    }

    private fun getOrCreateKey(): SecretKey {
        val keyStore = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        val existing = keyStore.getKey(KEY_ALIAS, null) as? SecretKey
        if (existing != null) return existing

        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
        val spec = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        generator.init(spec)
        return generator.generateKey()
    }

    private fun encryptSecret(secret: String): Pair<String, String> {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        val ct = cipher.doFinal(secret.toByteArray(StandardCharsets.UTF_8))
        return TailOpsCompanionCrypto.base64UrlEncode(cipher.iv) to
            TailOpsCompanionCrypto.base64UrlEncode(ct)
    }

    private fun decryptSecret(ivB64: String, ctB64: String): String {
        val iv = TailOpsCompanionCrypto.base64UrlDecode(ivB64)
            ?: throw IllegalStateException("Corrupt IV")
        val ct = TailOpsCompanionCrypto.base64UrlDecode(ctB64)
            ?: throw IllegalStateException("Corrupt ciphertext")
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, getOrCreateKey(), GCMParameterSpec(128, iv))
        val plain = cipher.doFinal(ct)
        return String(plain, StandardCharsets.UTF_8)
    }
}
