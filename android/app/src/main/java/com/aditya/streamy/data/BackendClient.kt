package com.aditya.streamy.data

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

class BackendException(message: String, val status: Int = 0) : Exception(message)

class BackendClient(
    private val baseUrl: String,
    private val account: StreamyAccount,
    private val http: OkHttpClient,
    val json: Json,
    private val scope: CoroutineScope,
) {
    private data class Subscription(
        val fn: String,
        val args: JsonObject,
        val onValue: (JsonElement) -> Unit,
        val onError: ((Throwable) -> Unit)?,
    )

    private val subscriptions = ConcurrentHashMap<String, Subscription>()
    @Volatile private var socket: WebSocket? = null
    @Volatile private var isAuthenticated = false
    @Volatile private var generation = 0
    private var reconnectJob: Job? = null
    private var pingJob: Job? = null
    private var attempt = 0

    suspend fun rpcRaw(fn: String, args: JsonObject = buildJsonObject {}): JsonElement = withContext(Dispatchers.IO) {
        val token = account.validAccessToken() ?: throw BackendException("Not signed in.", 401)
        val body = buildJsonObject {
            put("fn", fn)
            put("args", args)
        }.toString()
        val req = Request.Builder()
            .url("$baseUrl/v1/rpc")
            .header("Authorization", "Bearer $token")
            .header("Content-Type", "application/json")
            .post(body.toRequestBody(JSON_MEDIA))
            .build()
        http.newCall(req).execute().use { res ->
            val raw = res.body?.string().orEmpty()
            if (!res.isSuccessful) {
                val msg = runCatching {
                    json.parseToJsonElement(raw).jsonObject["error"]?.jsonPrimitive?.content
                }.getOrNull()
                throw BackendException(msg ?: "Request failed (${res.code}).", res.code)
            }
            val envelope = json.parseToJsonElement(raw).jsonObject
            envelope["value"] ?: buildJsonObject {}
        }
    }

    suspend fun <T> call(fn: String, args: JsonObject = buildJsonObject {}, deserializer: DeserializationStrategy<T>): T {
        val value = rpcRaw(fn, args)
        return json.decodeFromJsonElement(deserializer, value)
    }

    suspend fun callVoid(fn: String, args: JsonObject = buildJsonObject {}) {
        rpcRaw(fn, args)
    }

    fun subscribe(
        fn: String,
        args: JsonObject = buildJsonObject {},
        onUpdate: (JsonElement) -> Unit,
        onError: ((Throwable) -> Unit)? = null,
    ): () -> Unit {
        val id = UUID.randomUUID().toString()
        subscriptions[id] = Subscription(fn, args, onUpdate, onError)
        if (isAuthenticated) {
            sendSubscribe(id)
        } else {
            connectIfNeeded()
        }
        return {
            subscriptions.remove(id)
            if (isAuthenticated) {
                sendFrame(buildJsonObject {
                    put("type", "unsubscribe")
                    put("id", id)
                })
            }
            if (subscriptions.isEmpty()) {
                closeSocket()
            }
        }
    }

    fun disconnect() {
        subscriptions.clear()
        attempt = 0
        closeSocket()
    }

    private fun closeSocket() {
        generation++
        reconnectJob?.cancel()
        reconnectJob = null
        pingJob?.cancel()
        pingJob = null
        socket?.close(1000, "closed")
        socket = null
        isAuthenticated = false
    }

    private fun connectIfNeeded() {
        if (socket != null || reconnectJob != null || subscriptions.isEmpty()) return
        val currentGen = ++generation
        reconnectJob = scope.launch(Dispatchers.IO) {
            val token = account.validAccessToken()
            if (token == null) {
                scheduleReconnect(currentGen)
                return@launch
            }
            val wsUrl = baseUrl.replaceFirst("https://", "wss://").replaceFirst("http://", "ws://") + "/v1/ws"
            val req = Request.Builder().url(wsUrl).build()
            socket = http.newWebSocket(req, object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    if (generation != currentGen) {
                        webSocket.close(1000, "stale")
                        return
                    }
                    sendFrame(buildJsonObject {
                        put("type", "auth")
                        put("token", token)
                    })
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (generation != currentGen) return
                    handleFrame(text, currentGen)
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    if (generation != currentGen) return
                    socket = null
                    isAuthenticated = false
                    pingJob?.cancel()
                    scheduleReconnect(currentGen)
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    if (generation != currentGen) return
                    socket = null
                    isAuthenticated = false
                    pingJob?.cancel()
                    if (subscriptions.isNotEmpty()) scheduleReconnect(currentGen)
                }
            })
            reconnectJob = null
        }
    }

    private fun handleFrame(text: String, currentGen: Int) {
        val obj = runCatching { json.parseToJsonElement(text).jsonObject }.getOrNull() ?: return
        when (obj["type"]?.jsonPrimitive?.content) {
            "auth_ok" -> {
                isAuthenticated = true
                attempt = 0
                subscriptions.keys.forEach { sendSubscribe(it) }
                startKeepalive(currentGen)
            }
            "auth_error" -> {
                socket?.close(1000, "auth_error")
                socket = null
                isAuthenticated = false
                scheduleReconnect(currentGen)
            }
            "update" -> {
                val id = obj["id"]?.jsonPrimitive?.content ?: return
                val value = obj["value"] ?: return
                val sub = subscriptions[id] ?: return
                scope.launch(Dispatchers.Main) { sub.onValue(value) }
            }
            "error" -> {
                val id = obj["id"]?.jsonPrimitive?.content ?: return
                val msg = obj["error"]?.jsonPrimitive?.content ?: "Subscription error"
                val sub = subscriptions.remove(id) ?: return
                scope.launch(Dispatchers.Main) { sub.onError?.invoke(BackendException(msg)) }
            }
        }
    }

    private fun sendSubscribe(id: String) {
        val sub = subscriptions[id] ?: return
        sendFrame(buildJsonObject {
            put("type", "subscribe")
            put("id", id)
            put("fn", sub.fn)
            put("args", sub.args)
        })
    }

    private fun sendFrame(obj: JsonObject) {
        socket?.send(obj.toString())
    }

    private fun startKeepalive(currentGen: Int) {
        pingJob?.cancel()
        pingJob = scope.launch(Dispatchers.IO) {
            while (generation == currentGen && isAuthenticated) {
                delay(25_000)
                sendFrame(buildJsonObject {
                    put("type", "ping")
                    put("clientTs", System.currentTimeMillis())
                })
            }
        }
    }

    private fun scheduleReconnect(currentGen: Int) {
        if (subscriptions.isEmpty() || generation != currentGen) return
        val backoffMs = (1000L shl attempt.coerceAtMost(4)).coerceAtMost(30_000L)
        attempt++
        reconnectJob?.cancel()
        reconnectJob = scope.launch(Dispatchers.IO) {
            delay(backoffMs)
            reconnectJob = null
            if (generation == currentGen && subscriptions.isNotEmpty()) {
                connectIfNeeded()
            }
        }
    }

    companion object {
        private val JSON_MEDIA = "application/json; charset=utf-8".toMediaType()
    }
}
