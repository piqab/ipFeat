package app.ipfeat.android

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import dagger.hilt.android.qualifiers.ApplicationContext
import org.json.JSONObject
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import javax.inject.Inject
import javax.inject.Singleton

@Singleton
class AndroidActivation @Inject constructor(@ApplicationContext context: Context) {
    private val prefs = context.getSharedPreferences("activation", Context.MODE_PRIVATE)
    private var cached: Grant? = null
    private var loaded = false

    data class Challenge(val id: String, val request: String)
    private data class Grant(val proof: JSONObject, val expires: Long)

    @Synchronized fun challenge(): Challenge {
        val key = keyEntry(create = true) ?: error("Could not create activation key")
        val id = encode(MessageDigest.getInstance("SHA-256").digest(key.certificate.publicKey.encoded))
        val now = System.currentTimeMillis() / 1000
        val previous = prefs.getString("nonce", null)
        val deadline = prefs.getLong("request_expires", 0)
        if (previous != null && deadline > now) return Challenge(id, "$id.$previous")
        val nonce = encode(ByteArray(16).also { SecureRandom().nextBytes(it) })
        check(prefs.edit().putString("nonce", nonce).putLong("request_expires", now + REQUEST_SECONDS).commit())
        return Challenge(id, "$id.$nonce")
    }

    @Synchronized fun accept(answer: String): Boolean {
        val token = answer.trim()
        if (token.length > 2048) return false
        val now = System.currentTimeMillis() / 1000
        val nonce = prefs.getString("nonce", null) ?: return false
        if (now >= prefs.getLong("request_expires", 0)) return false
        val grant = verify(token) ?: return false
        val payload = runCatching {
            JSONObject(String(Base64.decode(token.substringBefore('.'), FLAGS), Charsets.UTF_8))
        }.getOrNull() ?: return false
        if (nonce != payload.optString("nonce") || payload.optLong("iat") < now - REQUEST_SECONDS - 120) return false
        check(prefs.edit().putString("token", token).remove("nonce").remove("request_expires").commit())
        cached = grant
        loaded = true
        return true
    }

    @Synchronized fun expires(): Long {
        load()
        return cached?.expires?.takeIf { it > System.currentTimeMillis() / 1000 } ?: 0
    }

    @Synchronized fun enabled(): Boolean = expires() != 0L

    @Synchronized fun proof(): JSONObject? = if (enabled()) cached?.proof else null

    private fun load() {
        if (loaded) return
        cached = prefs.getString("token", null)?.let(::verify)
        loaded = true
    }

    private fun verify(token: String): Grant? = runCatching {
        val key = keyEntry(create = false) ?: return null
        val signature = Signature.getInstance("SHA256withECDSA").apply {
            initSign(key.privateKey)
            update(("ipfeat-android-proof-v1:" + token).toByteArray(Charsets.UTF_8))
        }.sign()
        val proof = JSONObject().put("token", token)
            .put("public", encode(key.certificate.publicKey.encoded)).put("proof", encode(signature))
        val expires = Native.activationExpiration(proof.toString())
        if (expires == 0L) null else Grant(proof, expires)
    }.getOrNull()

    private fun keyEntry(create: Boolean): KeyStore.PrivateKeyEntry? {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (!store.containsAlias(ALIAS) && create) {
            val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore")
            generator.initialize(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256).build())
            generator.generateKeyPair()
        }
        return store.getEntry(ALIAS, null) as? KeyStore.PrivateKeyEntry
    }

    private fun encode(bytes: ByteArray) = Base64.encodeToString(bytes, FLAGS)

    companion object {
        private const val ALIAS = "ipfeat.android.activation.v1"
        private const val FLAGS = Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING
        private const val REQUEST_SECONDS = 900L
    }
}
