package com.aditya.streamy.data

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.util.UUID
import kotlin.math.max

@Serializable
data class WatchPartyRoom(
    val id: String = "",
    val code: String = "",
    val name: String? = null,
    val watchlistId: String? = null,
    val creatorSubject: String? = null,
    val hostSubject: String = "",
    val hostPeerId: String = "",
    val hostName: String = "",
    val title: String = "",
    val mediaUrl: String = "",
    val service: String? = null,
    val posterUrl: String? = null,
    val currentQueueItemId: String? = null,
    val isPlaying: Boolean = false,
    val positionSec: Double = 0.0,
    val playbackRate: Double = 1.0,
    val stateVersion: Double = 0.0,
    val updatedAt: Double = 0.0,
    val updatedBy: String = "",
    val updatedByPeerId: String = "",
    val allowParticipantControl: Boolean = true,
    val status: String = "active",
    val createdAt: Double = 0.0,
) {
    val isActive: Boolean get() = status == "active"
    val hasMedia: Boolean get() = mediaUrl.trim().isNotEmpty()
    val displayName: String
        get() {
            val trimmed = name?.trim().orEmpty()
            if (trimmed.isNotEmpty()) return trimmed
            return title.ifBlank { "Watch Party" }
        }
    val resolvedService: StreamingService?
        get() = service?.let { StreamingService.fromId(it) }
            ?: mediaUrl.takeIf { it.isNotBlank() }?.let { StreamingService.fromUrl(it) }
}

@Serializable
data class WatchPartyQueueItem(
    val id: String = "",
    val title: String = "",
    val mediaUrl: String = "",
    val service: String? = null,
    val posterUrl: String? = null,
    val addedBySubject: String = "",
    val addedByName: String = "",
    val addedAt: Double = 0.0,
) {
    val resolvedService: StreamingService?
        get() = service?.let { StreamingService.fromId(it) }
            ?: mediaUrl.takeIf { it.isNotBlank() }?.let { StreamingService.fromUrl(it) }
}

@Serializable
data class WatchPartySavedRoom(
    val id: String = "",
    val code: String = "",
    val name: String = "",
    val title: String = "",
    val mediaUrl: String = "",
    val service: String? = null,
    val posterUrl: String? = null,
    val hostName: String = "",
    val memberCount: Int = 0,
    val queueCount: Int = 0,
    val isPlaying: Boolean = false,
    val status: String = "active",
    val isCreator: Boolean = false,
    val lastVisitedAt: Double = 0.0,
    val updatedAt: Double = 0.0,
) {
    val displayName: String
        get() = name.trim().ifEmpty { title.trim().ifEmpty { "Watch Party" } }
    val resolvedService: StreamingService?
        get() = service?.let { StreamingService.fromId(it) }
            ?: mediaUrl.takeIf { it.isNotBlank() }?.let { StreamingService.fromUrl(it) }
}

@Serializable
data class WatchPartyMember(
    val id: String = "",
    val peerId: String = "",
    val subject: String = "",
    val displayName: String = "",
    val platform: String = "android",
    val role: String = "member",
    val voiceJoined: Boolean = false,
    val voiceMuted: Boolean = false,
    val reportedPositionSec: Double? = null,
    val reportedPlaying: Boolean? = null,
    val lastSeenAt: Double = 0.0,
) {
    val isHost: Boolean get() = role == "host"
}

@Serializable
data class WatchPartyMessage(
    val id: String = "",
    val subject: String = "",
    val displayName: String = "",
    val platform: String = "",
    val kind: String = "chat",
    val body: String = "",
    val createdAt: Double = 0.0,
) {
    val isSystem: Boolean get() = kind == "system"
    val isReaction: Boolean get() = kind == "reaction"
}

@Serializable
data class WatchPartyStateReply(
    val party: WatchPartyRoom,
    val members: List<WatchPartyMember> = emptyList(),
    val queue: List<WatchPartyQueueItem>? = null,
    val serverNow: Double = 0.0,
)

@Serializable
data class WatchPartyJoinReply(
    val party: WatchPartyRoom,
    val peerId: String,
)

object YouTubePartyURL {
    private val pattern = Regex("(?:youtube\\.com/(?:watch\\?.*v=|shorts/|live/|embed/)|youtu\\.be/)([A-Za-z0-9_-]{11})")

    fun videoId(url: String?): String? {
        if (url.isNullOrBlank()) return null
        val lower = url.lowercase()
        if (!lower.contains("youtube.com") && !lower.contains("youtu.be")) return null
        return pattern.find(url)?.groupValues?.getOrNull(1)
    }

    fun canonicalUrl(videoId: String): String = "https://www.youtube.com/watch?v=$videoId"
}

class WatchPartyStore(
    private val backend: BackendClient,
    private val account: StreamyAccount,
    private val json: Json,
    private val scope: CoroutineScope,
) {
    private var peerId: String = UUID.randomUUID().toString()
    private var clockOffsetMs: Double = 0.0
    private var lastAppliedStateVersion: Double = -1.0
    private var lastReportedPosSec: Double? = null
    private var lastReportedPlaying: Boolean? = null

    private val _party = MutableStateFlow<WatchPartyRoom?>(null)
    val party: StateFlow<WatchPartyRoom?> = _party.asStateFlow()

    private val _members = MutableStateFlow<List<WatchPartyMember>>(emptyList())
    val members: StateFlow<List<WatchPartyMember>> = _members.asStateFlow()

    private val _queue = MutableStateFlow<List<WatchPartyQueueItem>>(emptyList())
    val queue: StateFlow<List<WatchPartyQueueItem>> = _queue.asStateFlow()

    private val _messages = MutableStateFlow<List<WatchPartyMessage>>(emptyList())
    val messages: StateFlow<List<WatchPartyMessage>> = _messages.asStateFlow()

    private val _savedRooms = MutableStateFlow<List<WatchPartySavedRoom>>(emptyList())
    val savedRooms: StateFlow<List<WatchPartySavedRoom>> = _savedRooms.asStateFlow()

    private val _isBusy = MutableStateFlow(false)
    val isBusy: StateFlow<Boolean> = _isBusy.asStateFlow()

    private val _error = MutableStateFlow<String?>(null)
    val error: StateFlow<String?> = _error.asStateFlow()

    private var savedRoomsUnsub: (() -> Unit)? = null
    private var stateUnsub: (() -> Unit)? = null
    private var messagesUnsub: (() -> Unit)? = null
    private var heartbeatJob: Job? = null

    var onApplyRemotePlayback: ((playing: Boolean, positionSec: Double, playbackRate: Double) -> Unit)? = null

    val isInParty: Boolean get() = _party.value != null
    val myMember: WatchPartyMember? get() = _members.value.firstOrNull { it.peerId == peerId }
    val isHost: Boolean get() = myMember?.isHost == true
    val isRoomCreator: Boolean
        get() {
            val p = _party.value ?: return false
            val sub = myMember?.subject ?: account.user.value?.id
            return if (!p.creatorSubject.isNullOrBlank() && sub != null) sub == p.creatorSubject else isHost
        }
    val canControlPlayback: Boolean get() = _party.value?.isActive == true
    val hasNextInQueue: Boolean
        get() {
            val curId = _party.value?.currentQueueItemId ?: return false
            val q = _queue.value
            val idx = q.indexOfFirst { it.id == curId }
            return idx >= 0 && idx + 1 < q.size
        }

    fun inviteUrl(): String? {
        val code = _party.value?.code ?: return null
        return "https://streamy.adityakinjawadekar.com/party/$code"
    }

    private fun displayName(): String = account.user.value?.displayName?.ifBlank { "Streamy User" } ?: "Streamy User"

    fun expectedPositionSec(nowMs: Long = System.currentTimeMillis()): Double {
        val p = _party.value ?: return 0.0
        if (!p.isPlaying) return max(0.0, p.positionSec)
        val serverNowMs = nowMs.toDouble() + clockOffsetMs
        val elapsedSec = max(0.0, (serverNowMs - p.updatedAt) / 1000.0)
        return max(0.0, p.positionSec + elapsedSec * max(0.25, p.playbackRate))
    }

    fun startSavedRoomsSubscription() {
        savedRoomsUnsub?.invoke()
        savedRoomsUnsub = backend.subscribe(
            fn = "watchParty:myRooms",
            onUpdate = { el ->
                if (el is JsonNull) return@subscribe
                runCatching {
                    json.decodeFromJsonElement(ListSerializer(WatchPartySavedRoom.serializer()), el)
                }.onSuccess { _savedRooms.value = it }
            }
        )
    }

    fun stopSavedRoomsSubscription() {
        savedRoomsUnsub?.invoke()
        savedRoomsUnsub = null
        _savedRooms.value = emptyList()
    }

    suspend fun refreshSavedRooms() {
        if (account.user.value == null) return
        runCatching {
            backend.call("watchParty:myRooms", buildJsonObject {}, ListSerializer(WatchPartySavedRoom.serializer()))
        }.onSuccess { _savedRooms.value = it }
    }

    fun teardownForSessionLoss() {
        clearRoomSubscriptions()
        _party.value = null
        _members.value = emptyList()
        _queue.value = emptyList()
        _messages.value = emptyList()
        _error.value = null
        lastAppliedStateVersion = -1.0
    }

    suspend fun createParty(
        name: String = "",
        title: String = "",
        mediaUrl: String? = null,
        service: StreamingService? = null,
        posterUrl: String? = null,
        allowParticipantControl: Boolean = true,
    ) {
        _isBusy.value = true
        _error.value = null
        peerId = UUID.randomUUID().toString()
        try {
            val args = buildJsonObject {
                put("peerId", peerId)
                put("displayName", displayName())
                put("platform", "android")
                if (name.isNotBlank()) put("name", name.trim())
                if (title.isNotBlank()) put("title", title.trim())
                if (!mediaUrl.isNullOrBlank()) put("mediaUrl", mediaUrl.trim())
                if (service != null) put("service", service.id)
                if (!posterUrl.isNullOrBlank()) put("posterUrl", posterUrl.trim())
                put("allowParticipantControl", allowParticipantControl)
            }
            val reply = backend.call("watchParty:create", args, WatchPartyJoinReply.serializer())
            peerId = reply.peerId
            attachToRoom(reply.party)
        } catch (t: Throwable) {
            _error.value = t.message ?: "Couldn't create room."
        } finally {
            _isBusy.value = false
        }
    }

    suspend fun joinParty(rawCode: String) {
        val code = rawCode.trim().uppercase().filter { it.isLetterOrDigit() }
        if (code.length != 6) {
            _error.value = "Enter a 6-character room code."
            return
        }
        _isBusy.value = true
        _error.value = null
        peerId = UUID.randomUUID().toString()
        try {
            val args = buildJsonObject {
                put("code", code)
                put("peerId", peerId)
                put("displayName", displayName())
                put("platform", "android")
            }
            val reply = backend.call("watchParty:join", args, WatchPartyJoinReply.serializer())
            peerId = reply.peerId
            attachToRoom(reply.party)
        } catch (t: Throwable) {
            _error.value = t.message ?: "Couldn't join room $code."
        } finally {
            _isBusy.value = false
        }
    }

    suspend fun leaveParty() {
        val code = _party.value?.code
        clearRoomSubscriptions()
        _party.value = null
        _members.value = emptyList()
        _queue.value = emptyList()
        _messages.value = emptyList()
        _error.value = null
        lastAppliedStateVersion = -1.0
        if (code != null) {
            runCatching {
                backend.callVoid("watchParty:leave", buildJsonObject {
                    put("code", code)
                    put("peerId", peerId)
                })
            }
        }
        refreshSavedRooms()
    }

    suspend fun endParty() {
        val code = _party.value?.code ?: return
        runCatching {
            backend.callVoid("watchParty:deleteRoom", buildJsonObject {
                put("code", code)
                put("peerId", peerId)
            })
        }
        clearRoomSubscriptions()
        _party.value = null
        _members.value = emptyList()
        _queue.value = emptyList()
        _messages.value = emptyList()
        lastAppliedStateVersion = -1.0
        refreshSavedRooms()
    }

    suspend fun renameRoom(newName: String) {
        val code = _party.value?.code ?: return
        val trimmed = newName.trim()
        if (trimmed.isEmpty()) return
        runCatching {
            backend.callVoid("watchParty:renameRoom", buildJsonObject {
                put("code", code)
                put("peerId", peerId)
                put("name", trimmed)
            })
        }.onFailure { _error.value = it.message }
    }

    suspend fun forgetRoom(code: String) {
        runCatching {
            backend.callVoid("watchParty:forgetRoom", buildJsonObject { put("code", code) })
            refreshSavedRooms()
        }
    }

    suspend fun deleteRoom(code: String) {
        runCatching {
            backend.callVoid("watchParty:deleteRoom", buildJsonObject { put("code", code) })
            refreshSavedRooms()
        }
    }

    suspend fun addToQueue(
        code: String? = null,
        title: String,
        mediaUrl: String,
        service: StreamingService? = null,
        posterUrl: String? = null,
        playNow: Boolean = false,
    ): Boolean {
        val targetCode = code ?: _party.value?.code ?: return false
        return runCatching {
            val args = buildJsonObject {
                put("code", targetCode)
                if (code == null || code == _party.value?.code) put("peerId", peerId)
                put("title", title.trim().ifEmpty { service?.displayName ?: "Video" })
                put("mediaUrl", mediaUrl.trim())
                val svc = service ?: StreamingService.fromUrl(mediaUrl)
                put("service", svc.id)
                if (!posterUrl.isNullOrBlank()) put("posterUrl", posterUrl.trim())
                if (playNow) put("playNow", true)
            }
            backend.callVoid("watchParty:addToQueue", args)
            true
        }.onFailure { _error.value = it.message }.getOrDefault(false)
    }

    suspend fun playQueueItem(itemId: String) {
        val code = _party.value?.code ?: return
        runCatching {
            backend.callVoid("watchParty:playQueueItem", buildJsonObject {
                put("code", code)
                put("peerId", peerId)
                put("itemId", itemId)
            })
        }.onFailure { _error.value = it.message }
    }

    suspend fun removeFromQueue(itemId: String) {
        val code = _party.value?.code ?: return
        runCatching {
            backend.callVoid("watchParty:removeFromQueue", buildJsonObject {
                put("code", code)
                put("peerId", peerId)
                put("itemId", itemId)
            })
        }.onFailure { _error.value = it.message }
    }

    suspend fun moveQueueItem(itemId: String, offset: Int) {
        val code = _party.value?.code ?: return
        val ids = _queue.value.map { it.id }.toMutableList()
        val idx = ids.indexOf(itemId)
        val target = idx + offset
        if (idx < 0 || target !in ids.indices) return
        ids.removeAt(idx)
        ids.add(target, itemId)
        runCatching {
            backend.callVoid("watchParty:reorderQueue", buildJsonObject {
                put("code", code)
                put("peerId", peerId)
                put("itemIds", buildJsonArray { ids.forEach { add(kotlinx.serialization.json.JsonPrimitive(it)) } })
            })
        }.onFailure { _error.value = it.message }
    }

    suspend fun advanceQueue(fromItemId: String? = null) {
        val code = _party.value?.code ?: return
        runCatching {
            backend.callVoid("watchParty:advanceQueue", buildJsonObject {
                put("code", code)
                put("peerId", peerId)
                if (fromItemId != null) put("fromItemId", fromItemId)
            })
        }.onFailure { _error.value = it.message }
    }

    suspend fun syncPlayback(
        isPlaying: Boolean,
        positionSec: Double,
        playbackRate: Double = 1.0,
    ) {
        val p = _party.value ?: return
        if (!p.isActive) return
        val safePos = max(0.0, positionSec)
        lastReportedPosSec = safePos
        lastReportedPlaying = isPlaying
        runCatching {
            backend.callVoid("watchParty:syncPlayback", buildJsonObject {
                put("code", p.code)
                put("peerId", peerId)
                put("isPlaying", isPlaying)
                put("positionSec", safePos)
                put("playbackRate", playbackRate)
                put("baseVersion", p.stateVersion)
                put("clientUpdatedAt", System.currentTimeMillis())
                put("actionId", UUID.randomUUID().toString())
            })
        }.onFailure { _error.value = it.message }
    }

    fun reportLocalTelemetry(playing: Boolean, positionSec: Double) {
        lastReportedPlaying = playing
        lastReportedPosSec = max(0.0, positionSec)
    }

    suspend fun sendMessage(body: String, kind: String = "chat"): Boolean {
        val code = _party.value?.code ?: return false
        val trimmed = body.trim()
        if (trimmed.isEmpty()) return false
        return runCatching {
            backend.callVoid("watchParty:sendMessage", buildJsonObject {
                put("code", code)
                put("peerId", peerId)
                put("body", trimmed)
                put("kind", kind)
                put("actionId", UUID.randomUUID().toString())
            })
            true
        }.onFailure { _error.value = it.message }.getOrDefault(false)
    }

    private fun attachToRoom(initial: WatchPartyRoom) {
        clearRoomSubscriptions()
        _party.value = initial
        lastAppliedStateVersion = -1.0
        val code = initial.code

        val subArgs = buildJsonObject {
            put("code", code)
            put("peerId", peerId)
        }

        stateUnsub = backend.subscribe(
            fn = "watchParty:state",
            args = subArgs,
            onUpdate = { el ->
                if (el is JsonNull) return@subscribe
                runCatching {
                    json.decodeFromJsonElement(WatchPartyStateReply.serializer(), el)
                }.onSuccess { reply ->
                    if (reply.serverNow > 0) {
                        clockOffsetMs = reply.serverNow - System.currentTimeMillis().toDouble()
                    }
                    val prev = _party.value
                    _party.value = reply.party
                    _members.value = reply.members
                    if (reply.queue != null) _queue.value = reply.queue

                    val isNewVersion = reply.party.stateVersion > lastAppliedStateVersion
                    val fromOtherPeer = reply.party.updatedByPeerId != peerId
                    if (isNewVersion && (fromOtherPeer || prev == null || prev.mediaUrl != reply.party.mediaUrl)) {
                        lastAppliedStateVersion = reply.party.stateVersion
                        onApplyRemotePlayback?.invoke(
                            reply.party.isPlaying,
                            expectedPositionSec(),
                            reply.party.playbackRate,
                        )
                    } else if (isNewVersion) {
                        lastAppliedStateVersion = reply.party.stateVersion
                    }
                }
            },
            onError = { err -> _error.value = err.message },
        )

        messagesUnsub = backend.subscribe(
            fn = "watchParty:messages",
            args = subArgs,
            onUpdate = { el ->
                if (el is JsonNull) return@subscribe
                runCatching {
                    json.decodeFromJsonElement(ListSerializer(WatchPartyMessage.serializer()), el)
                }.onSuccess { _messages.value = it }
            },
        )

        heartbeatJob = scope.launch {
            while (isActive && _party.value?.code == code) {
                delay(12_000)
                runCatching {
                    backend.callVoid("watchParty:heartbeat", buildJsonObject {
                        put("code", code)
                        put("peerId", peerId)
                        lastReportedPosSec?.let { put("reportedPositionSec", it) }
                        lastReportedPlaying?.let { put("reportedPlaying", it) }
                    })
                }
            }
        }
    }

    private fun clearRoomSubscriptions() {
        stateUnsub?.invoke()
        stateUnsub = null
        messagesUnsub?.invoke()
        messagesUnsub = null
        heartbeatJob?.cancel()
        heartbeatJob = null
        lastReportedPosSec = null
        lastReportedPlaying = null
    }
}
