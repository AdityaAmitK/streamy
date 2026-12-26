package com.aditya.streamy.data

import android.content.Context
import android.os.Build
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import okhttp3.OkHttpClient
import java.io.File
import java.time.Instant
import java.util.UUID
import java.util.concurrent.TimeUnit

class StreamyWorkspace(private val context: Context) {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    val json = Json {
        ignoreUnknownKeys = true
        isLenient = true
        encodeDefaults = false
    }

    val http: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(25, TimeUnit.SECONDS)
        .writeTimeout(25, TimeUnit.SECONDS)
        .build()

    val account = StreamyAccount(context, http, json)
    val backend = BackendClient(StreamyRelay.API_URL, account, http, json, scope)
    val catalogClient = CatalogClient(http, json, account)
    val watchParty = WatchPartyStore(backend, account, json, scope)

    private val prefs = context.getSharedPreferences("streamy_prefs", Context.MODE_PRIVATE)
    private val dataDir = File(context.filesDir, "streamy").apply { mkdirs() }

    val thisDeviceId: String = prefs.getString("streamyDeviceID", null) ?: UUID.randomUUID().toString().also {
        prefs.edit().putString("streamyDeviceID", it).apply()
    }

    // --- Settings ---
    private val _country = MutableStateFlow(prefs.getString("catalogCountry", "IN") ?: "IN")
    val country: StateFlow<String> = _country.asStateFlow()

    private val _languages = MutableStateFlow(prefs.getString("catalogLanguages", CatalogLanguage.DEFAULT_SELECTION) ?: CatalogLanguage.DEFAULT_SELECTION)
    val languages: StateFlow<String> = _languages.asStateFlow()

    private val _visibleServices = MutableStateFlow(prefs.getString("visibleServices", StreamingService.defaultVisible) ?: StreamingService.defaultVisible)
    val visibleServices: StateFlow<String> = _visibleServices.asStateFlow()

    private val _serviceOrder = MutableStateFlow(prefs.getString("serviceOrder", "") ?: "")
    val serviceOrder: StateFlow<String> = _serviceOrder.asStateFlow()

    private val _discoveryFilter = MutableStateFlow(prefs.getString("discoveryFilter", "") ?: "")
    val discoveryFilter: StateFlow<String> = _discoveryFilter.asStateFlow()

    private val _showsLiveSports = MutableStateFlow(prefs.getBoolean("showsLiveSports", true))
    val showsLiveSports: StateFlow<Boolean> = _showsLiveSports.asStateFlow()

    private val _favoriteTeams = MutableStateFlow(
        (prefs.getString("favoriteTeams", "") ?: "").split(",").filter { it.isNotBlank() }.toSet()
    )
    val favoriteTeams: StateFlow<Set<String>> = _favoriteTeams.asStateFlow()

    // --- Library Stores ---
    private val _favorites = MutableStateFlow<List<FavoriteItem>>(loadFile("watchlist.json") ?: emptyList())
    val favorites: StateFlow<List<FavoriteItem>> = _favorites.asStateFlow()

    private val _history = MutableStateFlow<List<PlaybackItem>>(loadFile("playback.json") ?: emptyList())
    val history: StateFlow<List<PlaybackItem>> = _history.asStateFlow()

    private val _followed = MutableStateFlow<List<CatalogTitle>>(loadFile("followed-series.json") ?: emptyList())
    val followed: StateFlow<List<CatalogTitle>> = _followed.asStateFlow()

    // --- Shared Watchlists ---
    private val _sharedWatchlists = MutableStateFlow<List<SharedWatchlistSummary>>(emptyList())
    val sharedWatchlists: StateFlow<List<SharedWatchlistSummary>> = _sharedWatchlists.asStateFlow()

    private val _selectedSharedId = MutableStateFlow<String?>(null)
    val selectedSharedId: StateFlow<String?> = _selectedSharedId.asStateFlow()

    private val _sharedItems = MutableStateFlow<Map<String, List<SharedWatchlistItem>>>(emptyMap())
    val sharedItems: StateFlow<Map<String, List<SharedWatchlistItem>>> = _sharedItems.asStateFlow()

    private val _sharedBanner = MutableStateFlow<String?>(null)
    val sharedBanner: StateFlow<String?> = _sharedBanner.asStateFlow()

    // --- Devices & Play On ---
    private val _devices = MutableStateFlow<List<StreamyDevice>>(emptyList())
    val devices: StateFlow<List<StreamyDevice>> = _devices.asStateFlow()

    var onOpenExternalUrl: ((String) -> Unit)? = null
    @Volatile var isAppInForeground: Boolean = false
    @Volatile private var fcmToken: String? = prefs.getString("fcmPushToken", null)

    // --- Sync Status ---
    private val _syncStatus = MutableStateFlow("Signed out")
    val syncStatus: StateFlow<String> = _syncStatus.asStateFlow()

    private val _isSyncRunning = MutableStateFlow(false)
    val isSyncRunning: StateFlow<Boolean> = _isSyncRunning.asStateFlow()

    private val _isSyncingNow = MutableStateFlow(false)
    val isSyncingNow: StateFlow<Boolean> = _isSyncingNow.asStateFlow()

    // --- Discovery & Catalog ---
    private val _discoveryFilms = MutableStateFlow<List<CatalogTitle>>(emptyList())
    val discoveryFilms: StateFlow<List<CatalogTitle>> = _discoveryFilms.asStateFlow()

    private val _discoverySeries = MutableStateFlow<List<CatalogTitle>>(emptyList())
    val discoverySeries: StateFlow<List<CatalogTitle>> = _discoverySeries.asStateFlow()

    private val _discoveryGenres = MutableStateFlow<List<GenreShelf>>(emptyList())
    val discoveryGenres: StateFlow<List<GenreShelf>> = _discoveryGenres.asStateFlow()

    private val _discoveryLoading = MutableStateFlow(false)
    val discoveryLoading: StateFlow<Boolean> = _discoveryLoading.asStateFlow()

    private val _discoveryError = MutableStateFlow<String?>(null)
    val discoveryError: StateFlow<String?> = _discoveryError.asStateFlow()

    private val _upcomingEpisodes = MutableStateFlow<List<UpcomingEpisode>>(emptyList())
    val upcomingEpisodes: StateFlow<List<UpcomingEpisode>> = _upcomingEpisodes.asStateFlow()

    private val _liveMatches = MutableStateFlow<List<LiveMatch>>(emptyList())
    val liveMatches: StateFlow<List<LiveMatch>> = _liveMatches.asStateFlow()

    private var activeAccountId: String? = null
    private var syncUnsub: (() -> Unit)? = null
    private var devicesUnsub: (() -> Unit)? = null
    private var playUnsub: (() -> Unit)? = null
    private var sharedListsUnsub: (() -> Unit)? = null
    private var sharedItemsUnsub: (() -> Unit)? = null
    private val handledPlayIds = mutableSetOf<String>()
    private val pendingKeys = linkedSetOf<String>()
    private var pushJob: Job? = null

    init {
        account.beforeSignOut = { prepareForSignOut() }
        account.syncWhileDeleting = { resume ->
            followAccount(if (resume) account.user.value?.id else null)
        }
        account.afterDelete = { eraseDevice() }
    }

    fun activeServices(): List<StreamingService> =
        StreamingService.visibleServices(_serviceOrder.value, _visibleServices.value)

    // --- Account Sync Lifecycle ---
    suspend fun followAccount(accountId: String?) {
        if (accountId == activeAccountId) return
        stopSync()
        activeAccountId = accountId
        if (accountId == null) {
            watchParty.teardownForSessionLoss()
            watchParty.stopSavedRoomsSubscription()
            _syncStatus.value = "Signed out"
            return
        }
        val prevOwner = prefs.getString("accountSyncOwner", null)
        if (prevOwner != null && prevOwner != accountId) {
            resetSyncedData()
        }
        prefs.edit().putString("accountSyncOwner", accountId).apply()
        _syncStatus.value = "Connecting…"

        if (account.validAccessToken() == null) {
            _syncStatus.value = "Waiting for a connection"
            return
        }

        _isSyncRunning.value = true
        subscribeSync(prefs.getFloat("accountSyncCursor", 0f).toDouble())
        watchParty.startSavedRoomsSubscription()
        registerDevice()
        com.aditya.streamy.StreamyMessagingService.fetchTokenIfConfigured(context) { token ->
            setFcmToken(token)
        }
        watchDevices()
        watchPlayRequests()
        watchSharedWatchlists()
    }

    fun setFcmToken(token: String) {
        if (token.isBlank() || token == fcmToken) return
        fcmToken = token
        prefs.edit().putString("fcmPushToken", token).apply()
        if (_isSyncRunning.value) {
            scope.launch { registerDevice() }
        }
    }

    fun handlePlayNotification(playRequestId: String?, url: String) {
        val dedupeKey = playRequestId ?: url
        if (!handledPlayIds.add(dedupeKey)) return
        onOpenExternalUrl?.invoke(url)
        if (!playRequestId.isNullOrBlank()) {
            scope.launch {
                runCatching {
                    backend.callVoid("play:done", buildJsonObject { put("id", playRequestId) })
                }
            }
        }
    }

    private fun stopSync() {
        syncUnsub?.invoke(); syncUnsub = null
        devicesUnsub?.invoke(); devicesUnsub = null
        playUnsub?.invoke(); playUnsub = null
        sharedListsUnsub?.invoke(); sharedListsUnsub = null
        sharedItemsUnsub?.invoke(); sharedItemsUnsub = null
        pushJob?.cancel(); pushJob = null
        _isSyncRunning.value = false
        backend.disconnect()
    }

    suspend fun syncNow() {
        if (!_isSyncRunning.value) return
        _isSyncingNow.value = true
        try {
            pushPendingNow()
            prefs.edit().putFloat("accountSyncCursor", 0f).apply()
            syncUnsub?.invoke()
            subscribeSync(0.0)
            refreshSharedWatchlists()
        } finally {
            _isSyncingNow.value = false
        }
    }

    private suspend fun prepareForSignOut() {
        pushPendingNow()
        runCatching {
            backend.callVoid("devices:remove", buildJsonObject { put("deviceId", thisDeviceId) })
        }
        stopSync()
    }

    private fun resetSyncedData() {
        _favorites.value = emptyList()
        _history.value = emptyList()
        _followed.value = emptyList()
        _sharedWatchlists.value = emptyList()
        _sharedItems.value = emptyMap()
        _selectedSharedId.value = null
        saveFile("watchlist.json", emptyList<FavoriteItem>())
        saveFile("playback.json", emptyList<PlaybackItem>())
        saveFile("followed-series.json", emptyList<CatalogTitle>())
        prefs.edit().putFloat("accountSyncCursor", 0f).apply()
    }

    private fun eraseDevice() {
        resetSyncedData()
        prefs.edit().clear().apply()
        _country.value = "IN"
        _languages.value = CatalogLanguage.DEFAULT_SELECTION
        _visibleServices.value = StreamingService.defaultVisible
        _serviceOrder.value = ""
        _discoveryFilter.value = ""
        _showsLiveSports.value = true
        _favoriteTeams.value = emptySet()
    }

    @Serializable
    private data class SyncChange(
        val type: String,
        val itemId: String,
        val data: String = "",
        val deleted: Boolean = false,
        val modified: Double = 0.0,
        val seq: Double = 0.0,
    )

    private fun subscribeSync(cursor: Double) {
        syncUnsub?.invoke()
        syncUnsub = backend.subscribe(
            fn = "sync:changes",
            args = buildJsonObject { put("since", cursor) },
            onUpdate = { elem ->
                val page = runCatching {
                    json.decodeFromJsonElement(ListSerializer(SyncChange.serializer()), elem)
                }.getOrDefault(emptyList())
                applySyncPage(page)
            },
            onError = { err ->
                _syncStatus.value = "Sync error: ${err.message}"
            }
        )
    }

    private fun applySyncPage(page: List<SyncChange>) {
        var favsChanged = false
        var histChanged = false
        var folChanged = false
        val favs = _favorites.value.toMutableList()
        val hist = _history.value.toMutableList()
        val fol = _followed.value.toMutableList()

        for (change in page) {
            when (change.type) {
                "WatchlistItem" -> {
                    if (change.deleted) {
                        if (favs.removeAll { it.id == change.itemId }) favsChanged = true
                    } else {
                        val decoded = runCatching { json.decodeFromString<FavoriteItem>(change.data) }.getOrNull()
                        if (decoded != null) {
                            favs.removeAll { it.id == decoded.id }
                            favs.add(0, decoded)
                            favsChanged = true
                        }
                    }
                }
                "PlaybackItem" -> {
                    if (change.deleted) {
                        if (hist.removeAll { it.id == change.itemId }) histChanged = true
                    } else {
                        val decoded = runCatching { json.decodeFromString<PlaybackItem>(change.data) }.getOrNull()
                        if (decoded != null) {
                            hist.removeAll { it.id == decoded.id }
                            hist.add(0, decoded)
                            histChanged = true
                        }
                    }
                }
                "FollowedSeries" -> {
                    if (change.deleted) {
                        if (fol.removeAll { it.key == change.itemId }) folChanged = true
                    } else {
                        val decoded = runCatching { json.decodeFromString<CatalogTitle>(change.data) }.getOrNull()
                        if (decoded != null && fol.none { it.key == decoded.key }) {
                            fol.add(decoded)
                            folChanged = true
                        }
                    }
                }
                "Settings" -> {
                    applySyncedSettings(change.data)
                }
            }
        }

        if (favsChanged) {
            favs.sortByDescending { it.dateAdded }
            _favorites.value = favs
            saveFile("watchlist.json", favs)
        }
        if (histChanged) {
            hist.sortByDescending { it.updatedAt }
            val trimmed = hist.take(100)
            _history.value = trimmed
            saveFile("playback.json", trimmed)
        }
        if (folChanged) {
            _followed.value = fol
            saveFile("followed-series.json", fol)
        }

        val maxSeq = page.maxOfOrNull { it.seq } ?: prefs.getFloat("accountSyncCursor", 0f).toDouble()
        prefs.edit().putFloat("accountSyncCursor", maxSeq.toFloat()).apply()
        _syncStatus.value = if (page.size < 200) "Up to date" else "Loading your library…"
        if (page.isNotEmpty()) {
            subscribeSync(maxSeq)
        }
    }

    @Serializable
    private data class SettingsSnapshot(
        val strings: Map<String, String> = emptyMap(),
        val bools: Map<String, Boolean> = emptyMap(),
    )

    private fun applySyncedSettings(raw: String) {
        val snap = runCatching { json.decodeFromString<SettingsSnapshot>(raw) }.getOrNull() ?: return
        val editor = prefs.edit()
        snap.strings["catalogCountry"]?.let { _country.value = it; editor.putString("catalogCountry", it) }
        snap.strings["catalogLanguages"]?.let { _languages.value = it; editor.putString("catalogLanguages", it) }
        snap.strings["visibleServices"]?.let { _visibleServices.value = it; editor.putString("visibleServices", it) }
        snap.strings["serviceOrder"]?.let { _serviceOrder.value = it; editor.putString("serviceOrder", it) }
        snap.strings["discoveryFilter"]?.let { _discoveryFilter.value = it; editor.putString("discoveryFilter", it) }
        snap.strings["favoriteTeams"]?.let {
            editor.putString("favoriteTeams", it)
            _favoriteTeams.value = it.split(",").filter { s -> s.isNotBlank() }.toSet()
        }
        snap.bools["showsLiveSports"]?.let { _showsLiveSports.value = it; editor.putBoolean("showsLiveSports", it) }
        editor.apply()
    }

    private fun enqueueSync(type: String, id: String) {
        pendingKeys.add("$type\u001F$id")
        pushJob?.cancel()
        pushJob = scope.launch {
            delay(800)
            pushPendingNow()
        }
    }

    private suspend fun pushPendingNow() {
        if (!_isSyncRunning.value || pendingKeys.isEmpty()) return
        val keys = pendingKeys.toList()
        val nowMs = System.currentTimeMillis().toDouble()
        val items = buildJsonArray {
            for (k in keys) {
                val parts = k.split("\u001F", limit = 2)
                if (parts.size != 2) continue
                val type = parts[0]
                val id = parts[1]
                val payload: String? = when (type) {
                    "WatchlistItem" -> _favorites.value.firstOrNull { it.id == id }?.let { json.encodeToString(it) }
                    "PlaybackItem" -> _history.value.firstOrNull { it.id == id }?.let { json.encodeToString(it) }
                    "FollowedSeries" -> _followed.value.firstOrNull { it.key == id }?.let { json.encodeToString(it) }
                    "Settings" -> json.encodeToString(
                        SettingsSnapshot(
                            strings = mapOf(
                                "catalogCountry" to _country.value,
                                "catalogLanguages" to _languages.value,
                                "visibleServices" to _visibleServices.value,
                                "serviceOrder" to _serviceOrder.value,
                                "discoveryFilter" to _discoveryFilter.value,
                                "favoriteTeams" to _favoriteTeams.value.joinToString(","),
                            ),
                            bools = mapOf("showsLiveSports" to _showsLiveSports.value),
                        )
                    )
                    else -> null
                }
                add(buildJsonObject {
                    put("type", type)
                    put("itemId", id)
                    put("data", payload ?: "")
                    put("deleted", payload == null)
                    put("modified", nowMs)
                })
            }
        }
        runCatching {
            backend.callVoid("sync:push", buildJsonObject { put("items", items) })
            pendingKeys.removeAll(keys.toSet())
        }
    }

    // --- Watchlist Mutations ---
    fun addFavorite(title: String, service: StreamingService, url: String, artwork: String?): Boolean {
        if (_favorites.value.any { it.url == url }) return false
        val now = Instant.now().toString()
        val item = FavoriteItem(
            id = UUID.randomUUID().toString(),
            title = title,
            service = service.id,
            url = url,
            dateAdded = now,
            artwork = artwork,
            modifiedAt = now,
        )
        val updated = listOf(item) + _favorites.value
        _favorites.value = updated
        saveFile("watchlist.json", updated)
        enqueueSync("WatchlistItem", item.id)
        return true
    }

    fun setFavoriteWatched(id: String, watched: Boolean) {
        val now = Instant.now().toString()
        val updated = _favorites.value.map {
            if (it.id == id) it.copy(watchedAt = if (watched) now else null, modifiedAt = now) else it
        }
        _favorites.value = updated
        saveFile("watchlist.json", updated)
        enqueueSync("WatchlistItem", id)
    }

    fun removeFavorite(id: String) {
        val updated = _favorites.value.filterNot { it.id == id }
        _favorites.value = updated
        saveFile("watchlist.json", updated)
        enqueueSync("WatchlistItem", id)
    }

    fun recordOpened(service: StreamingService, url: String, title: String, artwork: String?) {
        val id = "${service.id}:$url"
        val existing = _history.value.firstOrNull { it.id == id }
        val swiftEpoch = (System.currentTimeMillis() / 1000.0) - 978307200.0
        val item = PlaybackItem(
            service = service.id,
            url = url,
            title = title,
            artwork = artwork ?: existing?.artwork,
            position = existing?.position ?: 0.0,
            duration = existing?.duration ?: 0.0,
            updatedAt = swiftEpoch,
            completed = existing?.completed ?: false,
        )
        val updated = (listOf(item) + _history.value.filterNot { it.id == id }).take(100)
        _history.value = updated
        saveFile("playback.json", updated)
        enqueueSync("PlaybackItem", id)
    }

    fun removeHistory(item: PlaybackItem) {
        val updated = _history.value.filterNot { it.id == item.id }
        _history.value = updated
        saveFile("playback.json", updated)
        enqueueSync("PlaybackItem", item.id)
    }

    fun toggleFollow(title: CatalogTitle) {
        val current = _followed.value.toMutableList()
        val removed = current.removeAll { it.key == title.key }
        if (!removed && current.size < 20) current.add(title)
        _followed.value = current
        saveFile("followed-series.json", current)
        enqueueSync("FollowedSeries", title.key)
    }

    // --- Settings Updates ---
    fun setCountry(code: String) {
        _country.value = code
        prefs.edit().putString("catalogCountry", code).apply()
        enqueueSync("Settings", "settings")
    }

    fun setLanguages(raw: String) {
        _languages.value = raw
        prefs.edit().putString("catalogLanguages", raw).apply()
        enqueueSync("Settings", "settings")
    }

    fun setDiscoveryFilter(serviceId: String) {
        _discoveryFilter.value = serviceId
        prefs.edit().putString("discoveryFilter", serviceId).apply()
        enqueueSync("Settings", "settings")
    }

    fun toggleServiceVisibility(service: StreamingService, visible: Boolean) {
        val current = _visibleServices.value.split(",").filter { it.isNotBlank() }.toMutableSet()
        if (visible) current.add(service.id) else current.remove(service.id)
        val ordered = StreamingService.ordered(_serviceOrder.value).map { it.id }.filter { it in current }.joinToString(",")
        _visibleServices.value = ordered
        prefs.edit().putString("visibleServices", ordered).apply()
        enqueueSync("Settings", "settings")
    }

    fun setShowsLiveSports(enabled: Boolean) {
        _showsLiveSports.value = enabled
        prefs.edit().putBoolean("showsLiveSports", enabled).apply()
        enqueueSync("Settings", "settings")
    }

    fun toggleFavoriteTeam(teamId: String) {
        val next = _favoriteTeams.value.toMutableSet()
        if (!next.add(teamId)) next.remove(teamId)
        _favoriteTeams.value = next
        prefs.edit().putString("favoriteTeams", next.joinToString(",")).apply()
        enqueueSync("Settings", "settings")
        scope.launch { refreshLiveSports() }
    }

    // --- Devices & Play On ---
    private suspend fun registerDevice() {
        val model = "${Build.MANUFACTURER} ${Build.MODEL}".trim()
        val token = fcmToken
        runCatching {
            backend.callVoid(
                "devices:register",
                buildJsonObject {
                    put("deviceId", thisDeviceId)
                    put("name", model)
                    put("model", Build.MODEL)
                    put("platform", "android")
                    if (!token.isNullOrBlank()) {
                        put("pushToken", token)
                        put("pushService", "fcm")
                        put("pushTopic", context.packageName)
                        put("pushEnvironment", if (com.aditya.streamy.BuildConfig.DEBUG) "development" else "production")
                    }
                }
            )
        }
    }

    private fun watchDevices() {
        devicesUnsub?.invoke()
        devicesUnsub = backend.subscribe(
            fn = "devices:list",
            onUpdate = { elem ->
                _devices.value = runCatching {
                    json.decodeFromJsonElement(ListSerializer(StreamyDevice.serializer()), elem)
                }.getOrDefault(emptyList())
            }
        )
    }

    private fun watchPlayRequests() {
        playUnsub?.invoke()
        playUnsub = backend.subscribe(
            fn = "play:pending",
            args = buildJsonObject { put("deviceId", thisDeviceId) },
            onUpdate = { elem ->
                val list = runCatching {
                    json.decodeFromJsonElement(ListSerializer(PlayRequestItem.serializer()), elem)
                }.getOrDefault(emptyList())
                for (req in list) {
                    if (handledPlayIds.add(req.id)) {
                        onOpenExternalUrl?.invoke(req.url)
                        scope.launch {
                            runCatching {
                                backend.callVoid("play:done", buildJsonObject { put("id", req.id) })
                            }
                        }
                    }
                }
            }
        )
    }

    suspend fun resolveAndSendPlayOn(
        title: CatalogTitle,
        device: StreamyDevice,
        preferredService: StreamingService? = null,
    ): String {
        return try {
            val links = try { catalogClient.directLinks(title, country.value) }
                catch (error: Exception) {
                    if (error is kotlinx.coroutines.CancellationException) throw error
                    emptyList()
                }
                .filter { it.link.startsWith("https://") }
                .sortedWith(compareBy<StreamingDestination>(
                    { if (preferredService == null || it.matchedService == preferredService) 0 else 1 },
                    { listOf("subscription", "free", "addon", "rent", "buy").indexOf(it.type).let { rank -> if (rank < 0) 5 else rank } },
                ))
            val url = links.firstOrNull()?.link ?: run {
                val available = catalogClient.availability(title, country.value)?.sources(activeServices()).orEmpty()
                val service = preferredService ?: available.firstOrNull()?.first
                    ?: return "No streaming service available"
                service.searchUrl(title.displayTitle)
            }
            sendPlayOn(title.displayTitle, url, device)
            "Sent to ${device.name}"
        } catch (error: Exception) {
            if (error is kotlinx.coroutines.CancellationException) throw error
            error.message ?: "Couldn't send to device"
        }
    }

    suspend fun sendPlayOn(title: String, url: String, device: StreamyDevice) {
        backend.callVoid(
            "play:send",
            buildJsonObject {
                put("targetDeviceId", device.deviceId)
                put("fromDeviceId", thisDeviceId)
                put("title", title)
                put("url", url)
            }
        )
    }

    suspend fun removeDevice(device: StreamyDevice) {
        if (device.deviceId == thisDeviceId) return
        runCatching {
            backend.callVoid("devices:remove", buildJsonObject { put("deviceId", device.deviceId) })
        }
    }

    // --- Shared Watchlists ---
    private fun watchSharedWatchlists() {
        sharedListsUnsub?.invoke()
        sharedListsUnsub = backend.subscribe(
            fn = "watchlist:list",
            onUpdate = { elem ->
                _sharedWatchlists.value = runCatching {
                    json.decodeFromJsonElement(ListSerializer(SharedWatchlistSummary.serializer()), elem)
                }.getOrDefault(emptyList())
            }
        )
    }

    suspend fun refreshSharedWatchlists() {
        if (account.user.value == null) return
        runCatching {
            val lists = backend.call("watchlist:list", deserializer = ListSerializer(SharedWatchlistSummary.serializer()))
            _sharedWatchlists.value = lists
            _selectedSharedId.value?.let { loadSharedItems(it) }
        }
    }

    fun selectSharedWatchlist(id: String?) {
        _selectedSharedId.value = id
        sharedItemsUnsub?.invoke()
        sharedItemsUnsub = null
        if (id != null) {
            scope.launch { loadSharedItems(id) }
            sharedItemsUnsub = backend.subscribe(
                fn = "watchlist:changes",
                args = buildJsonObject { put("watchlistId", id); put("sinceSeq", 0) },
                onUpdate = { elem -> parseSharedItems(id, elem) }
            )
        }
    }

    private suspend fun loadSharedItems(id: String) {
        runCatching {
            val elem = backend.rpcRaw("watchlist:changes", buildJsonObject { put("watchlistId", id); put("sinceSeq", 0) })
            parseSharedItems(id, elem)
        }
    }

    private fun parseSharedItems(watchlistId: String, elem: JsonElement) {
        val itemsArr = elem.jsonObject["items"] ?: return
        val items = runCatching {
            json.decodeFromJsonElement(ListSerializer(SharedWatchlistItem.serializer()), itemsArr)
        }.getOrDefault(emptyList()).filterNot { it.deleted }
        val next = _sharedItems.value.toMutableMap()
        next[watchlistId] = items.sortedBy { it.position }
        _sharedItems.value = next
    }

    suspend fun createSharedWatchlist(name: String) {
        if (name.isBlank()) return
        runCatching {
            val reply = backend.rpcRaw("watchlist:create", buildJsonObject { put("name", name.trim()) }).jsonObject
            val id = reply["id"]?.jsonPrimitive?.content
            refreshSharedWatchlists()
            if (id != null) selectSharedWatchlist(id)
            showBanner("Created \"$name\"")
        }
    }

    suspend fun joinSharedWatchlist(codeOrUrl: String) {
        val code = codeOrUrl.trim().substringAfterLast("/").uppercase()
        if (code.length != 6) return
        runCatching {
            val reply = backend.rpcRaw("watchlist:join", buildJsonObject { put("code", code) }).jsonObject
            val id = reply["id"]?.jsonPrimitive?.content
            refreshSharedWatchlists()
            if (id != null) selectSharedWatchlist(id)
            showBanner("Joined shared list")
        }
    }

    suspend fun addSharedItem(watchlistId: String, title: String, url: String, service: StreamingService, posterUrl: String? = null) {
        runCatching {
            backend.rpcRaw(
                "watchlist:addItem",
                buildJsonObject {
                    put("watchlistId", watchlistId)
                    put("title", title)
                    put("mediaUrl", url)
                    put("service", service.id)
                    if (posterUrl != null) put("posterUrl", posterUrl)
                }
            )
            loadSharedItems(watchlistId)
            showBanner("Added to shared list")
        }
    }

    suspend fun setSharedItemWatched(watchlistId: String, itemId: String, watched: Boolean) {
        runCatching {
            backend.callVoid(
                "watchlist:setStatus",
                buildJsonObject {
                    put("watchlistId", watchlistId)
                    put("itemId", itemId)
                    put("status", if (watched) "watched" else "to_watch")
                }
            )
            loadSharedItems(watchlistId)
        }
    }

    suspend fun removeSharedItem(watchlistId: String, itemId: String) {
        runCatching {
            backend.callVoid(
                "watchlist:removeItem",
                buildJsonObject {
                    put("watchlistId", watchlistId)
                    put("itemId", itemId)
                }
            )
            loadSharedItems(watchlistId)
        }
    }

    private fun showBanner(message: String) {
        _sharedBanner.value = message
        scope.launch {
            delay(2500)
            if (_sharedBanner.value == message) _sharedBanner.value = null
        }
    }

    // --- Discovery & Live Sports ---
    suspend fun refreshDiscovery() {
        _discoveryLoading.value = true
        _discoveryError.value = null
        try {
            val region = _country.value
            val langs = CatalogLanguage.selected(_languages.value).map { it.code }
            val services = activeServices()
            val filterSvc = services.firstOrNull { it.id == _discoveryFilter.value }
            val targetServices = if (filterSvc != null) listOf(filterSvc) else services

            val movieProviders = runCatching { catalogClient.getProviders("movie", region) }.getOrDefault(emptyList())
            val tvProviders = runCatching { catalogClient.getProviders("tv", region) }.getOrDefault(emptyList())
            val movieIds = movieProviders.filter { p -> targetServices.any { it.matchesWatchProvider(p.providerName, forDiscovery = true) } }.map { it.providerId }
            val tvIds = tvProviders.filter { p -> targetServices.any { it.matchesWatchProvider(p.providerName, forDiscovery = true) } }.map { it.providerId }

            val films = catalogClient.discover("movie", region, movieIds, langs, 1)
            val series = catalogClient.discover("tv", region, tvIds, langs, 1)
            val movieGenres = runCatching { catalogClient.getGenres("movie") }.getOrDefault(emptyMap())
            val tvGenres = runCatching { catalogClient.getGenres("tv") }.getOrDefault(emptyMap())

            _discoveryFilms.value = films
            _discoverySeries.value = series
            _discoveryGenres.value = buildGenreShelves(films, series, movieGenres, tvGenres)
        } catch (t: Throwable) {
            _discoveryError.value = t.message ?: "Couldn't load catalog."
        } finally {
            _discoveryLoading.value = false
        }
    }

    private fun buildGenreShelves(
        films: List<CatalogTitle>,
        series: List<CatalogTitle>,
        movieGenres: Map<Int, String>,
        tvGenres: Map<Int, String>,
    ): List<GenreShelf> {
        val featured = (films.take(10) + series.take(10)).map { it.key }.toSet()
        val pool = (films + series).filter { it.key !in featured }.sortedByDescending { it.popularity ?: 0.0 }
        val rows = linkedMapOf<String, MutableList<CatalogTitle>>()
        for (title in pool) {
            val map = if (title.kind == "movie") movieGenres else tvGenres
            val genreName = title.genreIds.orEmpty().firstNotNullOfOrNull { map[it] } ?: continue
            rows.getOrPut(genreName) { mutableListOf() }.add(title)
        }
        return rows.entries
            .filter { it.value.size >= 3 }
            .sortedByDescending { it.value.size }
            .take(6)
            .map { GenreShelf(it.key, it.value) }
    }

    suspend fun refreshUpcoming() {
        val followedList = _followed.value
        if (followedList.isEmpty()) {
            _upcomingEpisodes.value = emptyList()
            return
        }
        val upcoming = mutableListOf<UpcomingEpisode>()
        for (series in followedList.take(10)) {
            runCatching {
                val meta = catalogClient.metadata(series)
                val next = meta.nextEpisodeToAir
                if (next != null && !next.airDate.isNullOrBlank()) {
                    upcoming.add(
                        UpcomingEpisode(
                            series = series,
                            name = next.name,
                            airDate = next.airDate,
                            season = next.seasonNumber,
                            episode = next.episodeNumber,
                        )
                    )
                }
            }
        }
        _upcomingEpisodes.value = upcoming.sortedBy { it.airDate }
    }

    suspend fun refreshLiveSports() {
        if (!_showsLiveSports.value || _favoriteTeams.value.isEmpty()) {
            _liveMatches.value = emptyList()
            return
        }
        _liveMatches.value = runCatching { catalogClient.fetchLiveFootball(_favoriteTeams.value) }.getOrDefault(emptyList())
    }

    // --- File Persistence ---
    private inline fun <reified T> loadFile(name: String): T? = runCatching {
        val f = File(dataDir, name)
        if (!f.exists()) return null
        json.decodeFromString<T>(f.readText())
    }.getOrNull()

    private inline fun <reified T> saveFile(name: String, value: T) {
        runCatching {
            val f = File(dataDir, name)
            f.writeText(json.encodeToString(value))
        }
    }
}
