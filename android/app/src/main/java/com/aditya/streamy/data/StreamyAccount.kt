package com.aditya.streamy.data

import android.content.Context
import android.net.Uri
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.browser.customtabs.CustomTabsIntent
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class StreamyAccount(
    private val context: Context,
    private val http: OkHttpClient,
    private val json: Json,
) {
    private val prefs = context.getSharedPreferences("streamy_auth", Context.MODE_PRIVATE)
    private val refreshMutex = Mutex()

    private val _user = MutableStateFlow<AccountUser?>(null)
    val user: StateFlow<AccountUser?> = _user.asStateFlow()

    private val _isSigningIn = MutableStateFlow(false)
    val isSigningIn: StateFlow<Boolean> = _isSigningIn.asStateFlow()

    private val _isDeleting = MutableStateFlow(false)
    val isDeleting: StateFlow<Boolean> = _isDeleting.asStateFlow()

    private val _error = MutableStateFlow<String?>(null)
    val error: StateFlow<String?> = _error.asStateFlow()

    private val _notice = MutableStateFlow<String?>(null)
    val notice: StateFlow<String?> = _notice.asStateFlow()

    @Volatile private var accessToken: String? = null
    @Volatile private var pendingState: String? = null
    @Volatile private var pendingVerifier: String? = null

    var beforeSignOut: (suspend () -> Unit)? = null
    var syncWhileDeleting: (suspend (Boolean) -> Unit)? = null
    var afterDelete: (suspend () -> Unit)? = null

    init {
        readSession()?.let { saved ->
            accessToken = saved.accessToken
            _user.value = saved.user
        }
    }

    @Serializable
    private data class AuthConfig(val webAuthUrl: String)

    @Serializable
    private data class ErrorReply(val error: String? = null)

    suspend fun startSignIn(activityContext: Context) {
        if (_isSigningIn.value) return
        _isSigningIn.value = true
        _error.value = null
        _notice.value = null
        try {
            val config = withContext(Dispatchers.IO) {
                val req = Request.Builder().url("${StreamyRelay.BASE_URL}/v1/auth/config").get().build()
                http.newCall(req).execute().use { res ->
                    if (!res.isSuccessful) error("Sign-in isn't available right now.")
                    json.decodeFromString<AuthConfig>(res.body?.string().orEmpty())
                }
            }
            val verifier = randomBase64Url(32)
            val state = randomBase64Url(24)
            pendingVerifier = verifier
            pendingState = state

            val challenge = sha256Base64Url(verifier)
            val uri = Uri.parse(config.webAuthUrl).buildUpon()
                .appendQueryParameter("state", state)
                .appendQueryParameter("challenge", challenge)
                .build()

            withContext(Dispatchers.Main) {
                CustomTabsIntent.Builder().build().launchUrl(activityContext, uri)
            }
        } catch (t: Throwable) {
            _isSigningIn.value = false
            _error.value = t.message ?: "Could not start sign-in."
        }
    }

    suspend fun handleAuthCallback(uri: Uri): Boolean {
        if (uri.scheme != "streamy" || uri.host != "auth") return false
        val err = uri.getQueryParameter("error")
        if (!err.isNullOrBlank()) {
            _error.value = uri.getQueryParameter("error_description") ?: err
            _isSigningIn.value = false
            return true
        }
        val state = uri.getQueryParameter("state")
        val code = uri.getQueryParameter("code")
        val expectedState = pendingState
        val verifier = pendingVerifier
        pendingState = null
        pendingVerifier = null

        if (state == null || state != expectedState || code.isNullOrBlank() || verifier.isNullOrBlank()) {
            _error.value = "Sign-in was interrupted. Try again."
            _isSigningIn.value = false
            return true
        }

        try {
            val session = withContext(Dispatchers.IO) {
                val payload = """{"code":${json.encodeToString(code)},"codeVerifier":${json.encodeToString(verifier)}}"""
                val req = Request.Builder()
                    .url("${StreamyRelay.BASE_URL}/v1/auth/token")
                    .post(payload.toRequestBody(JSON_MEDIA))
                    .build()
                http.newCall(req).execute().use { res ->
                    val body = res.body?.string().orEmpty()
                    if (!res.isSuccessful) {
                        val msg = runCatching { json.decodeFromString<ErrorReply>(body).error }.getOrNull()
                        error(msg ?: "Sign-in failed (${res.code}).")
                    }
                    json.decodeFromString<StoredSession>(body)
                }
            }
            saveSession(session)
            registerUser(session.accessToken)
        } catch (t: Throwable) {
            _error.value = t.message ?: "Sign-in failed."
        } finally {
            _isSigningIn.value = false
        }
        return true
    }

    fun cancelPendingSignInIfNeeded() {
        if (_isSigningIn.value && pendingState != null) {
            _isSigningIn.value = false
        }
    }

    private suspend fun registerUser(token: String) = withContext(Dispatchers.IO) {
        runCatching {
            val req = Request.Builder()
                .url("${StreamyRelay.API_URL}/v1/rpc")
                .header("Authorization", "Bearer $token")
                .post("""{"fn":"users:register","args":{}}""".toRequestBody(JSON_MEDIA))
                .build()
            http.newCall(req).execute().close()
        }
    }

    suspend fun validAccessToken(minValiditySeconds: Long = 60): String? {
        val current = accessToken
        if (current != null && tokenExpirySeconds(current) > System.currentTimeMillis() / 1000 + minValiditySeconds) {
            return current
        }
        return refreshMutex.withLock {
            val recheck = accessToken
            if (recheck != null && tokenExpirySeconds(recheck) > System.currentTimeMillis() / 1000 + minValiditySeconds) {
                return@withLock recheck
            }
            refreshTokenLocked()
        }
    }

    private suspend fun refreshTokenLocked(): String? = withContext(Dispatchers.IO) {
        val saved = readSession() ?: return@withContext null
        try {
            val payload = """{"refreshToken":${json.encodeToString(saved.refreshToken)}}"""
            val req = Request.Builder()
                .url("${StreamyRelay.BASE_URL}/v1/auth/refresh")
                .post(payload.toRequestBody(JSON_MEDIA))
                .build()
            http.newCall(req).execute().use { res ->
                val body = res.body?.string().orEmpty()
                if (res.code == 401) {
                    clearSession()
                    _error.value = "Your session ended. Sign in again."
                    return@withContext null
                }
                if (!res.isSuccessful) return@withContext null
                val updated = json.decodeFromString<StoredSession>(body)
                saveSession(updated)
                updated.accessToken
            }
        } catch (_: Throwable) {
            null
        }
    }

    suspend fun signOut() {
        beforeSignOut?.invoke()
        clearSession()
    }

    suspend fun deleteAccount(): Boolean {
        if (_isDeleting.value || _user.value == null) return false
        _isDeleting.value = true
        _error.value = null
        syncWhileDeleting?.invoke(false)
        return try {
            val token = validAccessToken() ?: error("Can't reach your account. Check your connection and try again.")
            val status = withContext(Dispatchers.IO) {
                val req = Request.Builder()
                    .url("${StreamyRelay.API_URL}/v1/account/delete")
                    .header("Authorization", "Bearer $token")
                    .post("{}".toRequestBody(JSON_MEDIA))
                    .build()
                http.newCall(req).execute().use { res ->
                    if (res.code == 200) 200
                    else {
                        val msg = runCatching { json.decodeFromString<ErrorReply>(res.body?.string().orEmpty()).error }.getOrNull()
                        error(msg ?: "Your account couldn't be deleted. Try again.")
                    }
                }
            }
            if (status == 200) {
                clearSession()
                afterDelete?.invoke()
                _notice.value = "Your Streamy account and everything in it were deleted."
                true
            } else {
                syncWhileDeleting?.invoke(true)
                false
            }
        } catch (t: Throwable) {
            _error.value = t.message ?: "Account deletion failed."
            syncWhileDeleting?.invoke(true)
            false
        } finally {
            _isDeleting.value = false
        }
    }

    private fun saveSession(session: StoredSession) {
        val raw = json.encodeToString(session)
        val encrypted = encrypt(raw)
        prefs.edit().putString(KEY_SESSION, encrypted).apply()
        accessToken = session.accessToken
        _user.value = session.user
    }

    private fun readSession(): StoredSession? {
        val stored = prefs.getString(KEY_SESSION, null) ?: return null
        val decrypted = decrypt(stored) ?: return null
        return runCatching { json.decodeFromString<StoredSession>(decrypted) }.getOrNull()
    }

    private fun clearSession() {
        prefs.edit().remove(KEY_SESSION).apply()
        accessToken = null
        _user.value = null
        _error.value = null
    }

    private fun tokenExpirySeconds(jwt: String): Long {
        val parts = jwt.split(".")
        if (parts.size < 2) return 0
        return runCatching {
            val decoded = String(Base64.decode(parts[1], Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING))
            val obj = json.decodeFromString<JsonObject>(decoded)
            obj["exp"]?.jsonPrimitive?.longOrNull ?: 0L
        }.getOrDefault(0L)
    }

    private fun getOrCreateKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(KEYSTORE_ALIAS, null) as? SecretKey)?.let { return it }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(
                KEYSTORE_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return gen.generateKey()
    }

    private fun encrypt(plainText: String): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        val iv = cipher.iv
        val ciphertext = cipher.doFinal(plainText.toByteArray(Charsets.UTF_8))
        return Base64.encodeToString(iv, Base64.NO_WRAP) + ":" + Base64.encodeToString(ciphertext, Base64.NO_WRAP)
    }

    private fun decrypt(encoded: String): String? = runCatching {
        val parts = encoded.split(":")
        if (parts.size != 2) return null
        val iv = Base64.decode(parts[0], Base64.NO_WRAP)
        val ciphertext = Base64.decode(parts[1], Base64.NO_WRAP)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, getOrCreateKey(), GCMParameterSpec(128, iv))
        String(cipher.doFinal(ciphertext), Charsets.UTF_8)
    }.getOrNull()

    companion object {
        private const val KEY_SESSION = "session_v1"
        private const val KEYSTORE_ALIAS = "streamy_session_key"
        private val JSON_MEDIA = "application/json; charset=utf-8".toMediaType()

        private fun randomBase64Url(bytes: Int): String {
            val buf = ByteArray(bytes)
            SecureRandom().nextBytes(buf)
            return Base64.encodeToString(buf, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
        }

        private fun sha256Base64Url(input: String): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(input.toByteArray(Charsets.UTF_8))
            return Base64.encodeToString(digest, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
        }
    }
}
