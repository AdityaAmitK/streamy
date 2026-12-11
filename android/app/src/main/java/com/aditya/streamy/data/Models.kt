package com.aditya.streamy.data

import androidx.annotation.DrawableRes
import androidx.compose.ui.graphics.Color
import com.aditya.streamy.R
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import java.net.URLEncoder

object StreamyRelay {
    const val BASE_URL = "https://streamy-api.adityakinjawadekar.com"
    const val API_URL = "https://streamy-api.adityakinjawadekar.com"
    const val WEB_URL = "https://streamy.adityakinjawadekar.com"
}

enum class StreamingService(
    val id: String,
    val displayName: String,
    val homeUrl: String,
    val allowedHostSuffixes: List<String>,
    val accentColor: Color,
    @DrawableRes val iconRes: Int,
) {
    NETFLIX(
        id = "netflix",
        displayName = "Netflix",
        homeUrl = "https://www.netflix.com/browse",
        allowedHostSuffixes = listOf("netflix.com"),
        accentColor = Color(0xFFE50914),
        iconRes = R.drawable.ic_service_netflix,
    ),
    YOUTUBE(
        id = "youtube",
        displayName = "YouTube",
        homeUrl = "https://www.youtube.com",
        allowedHostSuffixes = listOf("youtube.com", "youtu.be", "accounts.google.com"),
        accentColor = Color(0xFFFF0000),
        iconRes = R.drawable.ic_service_youtube,
    ),
    SONYLIV(
        id = "sonyliv",
        displayName = "SonyLIV",
        homeUrl = "https://www.sonyliv.com",
        allowedHostSuffixes = listOf("sonyliv.com"),
        accentColor = Color(0xFFFF6D00),
        iconRes = R.drawable.ic_service_sonyliv,
    ),
    PRIME_VIDEO(
        id = "primevideo",
        displayName = "Prime Video",
        homeUrl = "https://www.primevideo.com",
        allowedHostSuffixes = listOf("primevideo.com", "amazon.com", "amazon.in", "amazon.co.uk"),
        accentColor = Color(0xFF00A8E1),
        iconRes = R.drawable.ic_service_primevideo,
    ),
    ZEE5(
        id = "zee5",
        displayName = "ZEE5",
        homeUrl = "https://www.zee5.com",
        allowedHostSuffixes = listOf("zee5.com"),
        accentColor = Color(0xFF8230C6),
        iconRes = R.drawable.ic_service_zee5,
    ),
    JIO_HOTSTAR(
        id = "jiohotstar",
        displayName = "JioHotstar",
        homeUrl = "https://www.hotstar.com/in",
        allowedHostSuffixes = listOf("hotstar.com", "jiohotstar.com"),
        accentColor = Color(0xFF3F51B5),
        iconRes = R.drawable.ic_service_jiohotstar,
    ),
    FANCODE(
        id = "fancode",
        displayName = "FanCode",
        homeUrl = "https://www.fancode.com",
        allowedHostSuffixes = listOf("fancode.com"),
        accentColor = Color(0xFFFF5722),
        iconRes = R.drawable.ic_service_fancode,
    );

    fun owns(host: String): Boolean {
        val lower = host.lowercase()
        return allowedHostSuffixes.any { lower == it || lower.endsWith(".$it") }
    }

    fun searchUrl(query: String): String {
        val q = URLEncoder.encode(query, "UTF-8")
        return when (this) {
            NETFLIX -> "https://www.netflix.com/search?q=$q"
            YOUTUBE -> "https://www.youtube.com/results?search_query=$q"
            SONYLIV -> "https://www.sonyliv.com/search/$q"
            PRIME_VIDEO -> "https://www.primevideo.com/search/ref=atv_nb_sr?phrase=$q"
            ZEE5 -> "https://www.zee5.com/search?q=$q"
            JIO_HOTSTAR -> "https://www.hotstar.com/in/explore?search_query=$q"
            FANCODE -> "https://www.fancode.com/search?q=$q"
        }
    }

    fun matchesCatalogProvider(name: String): Boolean {
        val aliases = when (this) {
            JIO_HOTSTAR -> listOf("JioHotstar", "Hotstar", "Disney+ Hotstar")
            PRIME_VIDEO -> listOf("Amazon Prime Video", "Prime Video", "Amazon Prime Video with Ads")
            else -> listOf(displayName)
        }
        fun norm(s: String) = s.lowercase().filter { it.isLetterOrDigit() }
        return aliases.any { norm(it) == norm(name) }
    }

    fun matchesWatchProvider(name: String, forDiscovery: Boolean = false): Boolean {
        val lower = name.lowercase()
        if (forDiscovery && this == YOUTUBE && lower == "youtube") return false
        if (matchesCatalogProvider(name)) return true
        if (lower.contains("channel")) return false
        for (suffix in listOf(" standard with ads", " basic with ads", " with ads", " premium", " kids", " free")) {
            if (lower.endsWith(suffix)) {
                return matchesCatalogProvider(name.dropLast(suffix.length))
            }
        }
        return false
    }

    companion object {
        val defaultVisible: String = entries.joinToString(",") { it.id }

        fun fromId(id: String?): StreamingService? = entries.firstOrNull { it.id == id }

        fun fromUrl(url: String): StreamingService {
            val host = runCatching { java.net.URI(url).host.orEmpty() }.getOrDefault("")
            return entries.firstOrNull { it.owns(host) } ?: YOUTUBE
        }

        fun ordered(savedOrder: String): List<StreamingService> {
            val result = mutableListOf<StreamingService>()
            for (raw in savedOrder.split(",")) {
                val svc = fromId(raw.trim())
                if (svc != null && svc !in result) result.add(svc)
            }
            for (svc in entries) {
                if (svc !in result) result.add(svc)
            }
            return result
        }

        fun visibleServices(order: String, visible: String): List<StreamingService> {
            val shown = visible.split(",").map { it.trim() }.filter { it.isNotEmpty() }.toSet()
            return ordered(order).filter { it.id in shown }
        }
    }
}

enum class CatalogLanguage(val code: String, val title: String) {
    ENGLISH("en", "English"),
    HINDI("hi", "Hindi"),
    MARATHI("mr", "Marathi"),
    TAMIL("ta", "Tamil"),
    TELUGU("te", "Telugu"),
    MALAYALAM("ml", "Malayalam"),
    KANNADA("kn", "Kannada"),
    BENGALI("bn", "Bengali"),
    KOREAN("ko", "Korean"),
    JAPANESE("ja", "Japanese"),
    SPANISH("es", "Spanish"),
    FRENCH("fr", "French");

    companion object {
        const val DEFAULT_SELECTION = "en,hi,mr"
        fun selected(raw: String): List<CatalogLanguage> {
            val codes = raw.split(",").map { it.trim() }.toSet()
            val matched = entries.filter { it.code in codes }
            return matched.ifEmpty { listOf(ENGLISH) }
        }
    }
}

@Serializable
data class AccountUser(
    val id: String,
    val email: String = "",
    val name: String? = null,
    val phoneNumber: String? = null,
) {
    val displayName: String
        get() = when {
            !name.isNullOrBlank() -> name
            email.isNotBlank() -> email
            else -> "Streamy User"
        }
}

@Serializable
data class StoredSession(
    val accessToken: String,
    val refreshToken: String,
    val user: AccountUser,
)

@Serializable
data class FavoriteItem(
    val id: String,
    val title: String,
    val service: String,
    val url: String,
    val dateAdded: String,
    val artwork: String? = null,
    val watchedAt: String? = null,
    val modifiedAt: String? = null,
) {
    val resolvedService: StreamingService get() = StreamingService.fromId(service) ?: StreamingService.fromUrl(url)
    val isWatched: Boolean get() = !watchedAt.isNullOrBlank()
    val displayTitle: String get() = cleanTitle(title, resolvedService)
    val lastModifiedIso: String get() = modifiedAt ?: watchedAt ?: dateAdded

    companion object {
        fun cleanTitle(raw: String, service: StreamingService): String {
            var result = raw.trim()
            val suffixes = listOf(
                " - YouTube", " | Netflix", " - Netflix", " | Prime Video", " - Prime Video",
                " | SonyLIV", " - SonyLIV", " | ZEE5", " - ZEE5", " | JioHotstar", " - JioHotstar",
                " - ${service.displayName}", " | ${service.displayName}"
            )
            for (suffix in suffixes) {
                if (result.endsWith(suffix, ignoreCase = true)) {
                    result = result.dropLast(suffix.length).trim()
                    break
                }
            }
            return result.ifBlank { service.displayName }
        }
    }
}

enum class WatchlistSort(val label: String) {
    RECENT("Date Added"),
    TITLE("Title"),
    SOURCE("Source"),
}

enum class WatchlistStatus(val label: String) {
    ALL("All"),
    UNWATCHED("To Watch"),
    WATCHED("Watched"),
}

@Serializable
data class PlaybackItem(
    val service: String,
    val url: String,
    val title: String,
    val artwork: String? = null,
    val position: Double = 0.0,
    val duration: Double = 0.0,
    val updatedAt: Double = 0.0, // Swift Date default JSON encoding is seconds since 2001-01-01 or ISO string; we handle both
    val completed: Boolean = false,
) {
    val id: String get() = "$service:$url"
    val resolvedService: StreamingService get() = StreamingService.fromId(service) ?: StreamingService.fromUrl(url)
    val displayTitle: String get() = FavoriteItem.cleanTitle(title, resolvedService)
    val hasPlausibleDuration: Boolean get() = duration.isFinite() && duration > 0 && duration <= 24 * 3600
    val progress: Float get() = if (hasPlausibleDuration) (position / duration).coerceIn(0.0, 1.0).toFloat() else 0f
    val isInProgress: Boolean
        get() = !completed && position > 5 && hasPlausibleDuration && !(progress >= 0.85f && duration - position < 120)
    val remainingMinutes: String
        get() {
            val remSec = (duration - position).coerceAtLeast(0.0).toLong()
            val mins = (remSec / 60).coerceAtLeast(1)
            return if (mins >= 60) "${mins / 60}h ${mins % 60}m left" else "${mins}m left"
        }
}

@Serializable
data class CatalogTitle(
    val id: Int,
    @SerialName("media_type") val mediaType: String? = null,
    val title: String? = null,
    val name: String? = null,
    val overview: String? = null,
    @SerialName("poster_path") val posterPath: String? = null,
    @SerialName("release_date") val releaseDate: String? = null,
    @SerialName("first_air_date") val firstAirDate: String? = null,
    @SerialName("original_language") val originalLanguage: String? = null,
    val popularity: Double? = null,
    @SerialName("genre_ids") val genreIds: List<Int>? = null,
) {
    val displayTitle: String get() = title ?: name ?: "Untitled"
    val kind: String get() = if (mediaType == "tv") "tv" else "movie"
    val key: String get() = "$kind:$id"
    val year: String get() = (releaseDate ?: firstAirDate ?: "").take(4)
    val artworkUrl: String? get() = posterPath?.let { "https://image.tmdb.org/t/p/w342$it" }
    val kindLabel: String get() = if (kind == "tv") "Series" else "Film"

    fun withKind(k: String): CatalogTitle = copy(mediaType = k)
}

@Serializable
data class CatalogGenre(val id: Int, val name: String)

data class GenreShelf(val name: String, val titles: List<CatalogTitle>)

@Serializable
data class CatalogProvider(
    @SerialName("provider_id") val providerId: Int,
    @SerialName("provider_name") val providerName: String,
)

@Serializable
data class RegionalAvailability(
    val link: String? = null,
    val flatrate: List<CatalogProvider>? = null,
    val free: List<CatalogProvider>? = null,
    val ads: List<CatalogProvider>? = null,
    val rent: List<CatalogProvider>? = null,
    val buy: List<CatalogProvider>? = null,
) {
    fun sources(among: List<StreamingService>): List<Pair<StreamingService, String>> {
        val seen = mutableSetOf<StreamingService>()
        val result = mutableListOf<Pair<StreamingService, String>>()
        val buckets = listOf(
            "Subscription" to flatrate,
            "Free" to free,
            "With ads" to ads,
            "Rent" to rent,
            "Buy" to buy,
        )
        for ((label, providers) in buckets) {
            for (provider in providers.orEmpty()) {
                val svc = among.firstOrNull { it.matchesWatchProvider(provider.providerName) }
                if (svc != null && seen.add(svc)) {
                    result.add(svc to label)
                }
            }
        }
        return result
    }
}

@Serializable
data class CatalogCreditPerson(
    val name: String,
    val character: String? = null,
    val job: String? = null,
    @SerialName("profile_path") val profilePath: String? = null,
) {
    val description: String get() = character ?: job ?: ""
    val artworkUrl: String? get() = profilePath?.let { "https://image.tmdb.org/t/p/w185$it" }
}

@Serializable
data class CatalogCredits(
    val cast: List<CatalogCreditPerson> = emptyList(),
    val crew: List<CatalogCreditPerson> = emptyList(),
)

@Serializable
data class NamedItem(val name: String)

@Serializable
data class CatalogMetadata(
    val overview: String? = null,
    val tagline: String? = null,
    val runtime: Int? = null,
    @SerialName("episode_run_time") val episodeRunTime: List<Int>? = null,
    @SerialName("number_of_seasons") val numberOfSeasons: Int? = null,
    @SerialName("number_of_episodes") val numberOfEpisodes: Int? = null,
    @SerialName("vote_average") val voteAverage: Double? = null,
    @SerialName("vote_count") val voteCount: Int? = null,
    val status: String? = null,
    val genres: List<CatalogGenre>? = null,
    @SerialName("created_by") val createdBy: List<NamedItem>? = null,
    @SerialName("spoken_languages") val spokenLanguages: List<NamedItem>? = null,
    @SerialName("production_countries") val productionCountries: List<NamedItem>? = null,
    @SerialName("production_companies") val productionCompanies: List<NamedItem>? = null,
    val credits: CatalogCredits? = null,
    @SerialName("next_episode_to_air") val nextEpisodeToAir: NextEpisode? = null,
) {
    val cast: List<CatalogCreditPerson> get() = credits?.cast.orEmpty()
    val crew: List<CatalogCreditPerson> get() = credits?.crew.orEmpty()
}

@Serializable
data class NextEpisode(
    val name: String = "",
    @SerialName("air_date") val airDate: String? = null,
    @SerialName("season_number") val seasonNumber: Int = 0,
    @SerialName("episode_number") val episodeNumber: Int = 0,
)

data class UpcomingEpisode(
    val series: CatalogTitle,
    val name: String,
    val airDate: String,
    val season: Int,
    val episode: Int,
)

@Serializable
data class StreamingDestination(
    val service: ServiceInfo,
    val type: String,
    val link: String,
    val quality: String? = null,
    val addon: ServiceInfo? = null,
    val price: PriceInfo? = null,
) {
    @Serializable data class ServiceInfo(val id: String, val name: String)
    @Serializable data class PriceInfo(val formatted: String)

    val description: String
        get() {
            val label = when (type) {
                "subscription" -> "Subscription"
                "free" -> "Free"
                "rent" -> "Rent"
                "buy" -> "Buy"
                "addon" -> "Add-on: ${addon?.name ?: "Separate subscription"}"
                else -> type.replaceFirstChar { it.uppercase() }
            }
            return listOfNotNull(label, price?.formatted, quality?.uppercase()).joinToString(" · ")
        }

    val matchedService: StreamingService?
        get() = when (service.id.lowercase()) {
            "netflix" -> StreamingService.NETFLIX
            "prime" -> StreamingService.PRIME_VIDEO
            "hotstar", "disney" -> StreamingService.JIO_HOTSTAR
            "zee5" -> StreamingService.ZEE5
            "sonyliv" -> StreamingService.SONYLIV
            else -> StreamingService.entries.firstOrNull { it.matchesCatalogProvider(service.name) }
        }
}

data class YouTubeVideo(
    val id: String,
    val title: String,
    val channel: String,
    val url: String,
    val artworkUrl: String,
)

@Serializable
data class SharedWatchlistSummary(
    val id: String,
    val code: String,
    val name: String,
    val role: String = "member",
    val isOwner: Boolean = false,
    val toWatchCount: Int = 0,
    val watchedCount: Int = 0,
    val memberCount: Int = 1,
    val liveMemberCount: Int = 0,
    val activePartyCode: String? = null,
    val activePartyTitle: String? = null,
    val isPlaying: Boolean = false,
    val seq: Long = 0,
    val lastVisitedAt: Double = 0.0,
    val updatedAt: Double = 0.0,
) {
    val isLive: Boolean get() = liveMemberCount > 0 && activePartyCode != null
}

@Serializable
data class SharedWatchlistItem(
    val id: String,
    val watchlistId: String,
    val position: Double = 0.0,
    val status: String = "to_watch",
    val title: String,
    val mediaUrl: String,
    val canonicalUrl: String? = null,
    val service: String? = null,
    val posterUrl: String? = null,
    val tmdbId: Long? = null,
    val mediaType: String? = null,
    val addedBySubject: String = "",
    val addedByName: String = "",
    val note: String? = null,
    val addedAt: Double = 0.0,
    val watchedAt: Double? = null,
    val updatedAt: Double = 0.0,
    val seq: Long = 0,
    val deleted: Boolean = false,
) {
    val isWatched: Boolean get() = status == "watched"
    val resolvedService: StreamingService get() = StreamingService.fromId(service) ?: StreamingService.fromUrl(mediaUrl)
    val artworkUrl: String?
        get() = posterUrl?.takeIf { it.startsWith("http://") || it.startsWith("https://") }
            ?: youtubeThumb(mediaUrl)

    companion object {
        fun youtubeThumb(url: String): String? {
            val regex = Regex("(?:youtube\\.com/(?:watch\\?v=|shorts/|live/|embed/)|youtu\\.be/)([A-Za-z0-9_-]{11})")
            val id = regex.find(url)?.groupValues?.getOrNull(1) ?: return null
            return "https://i.ytimg.com/vi/$id/hqdefault.jpg"
        }
    }
}

@Serializable
data class StreamyDevice(
    val deviceId: String,
    val name: String,
    val model: String,
    val platform: String,
    val lastSeen: Double = 0.0,
)

@Serializable
data class PlayRequestItem(
    val id: String,
    val title: String,
    val url: String,
    val createdAt: Double = 0.0,
)

data class FavoriteTeam(
    val id: String,
    val name: String,
    val shortName: String,
    val sport: String,
    val leagueHint: String,
    val aliases: List<String> = emptyList(),
    val logo: String,
) {
    companion object {
        val catalog: List<FavoriteTeam> = listOf(
            FavoriteTeam("arsenal", "Arsenal", "ARS", "football", "Premier League", listOf("Arsenal FC"), "https://a.espncdn.com/i/teamlogos/soccer/500/359.png"),
            FavoriteTeam("chelsea", "Chelsea", "CHE", "football", "Premier League", listOf("Chelsea FC"), "https://a.espncdn.com/i/teamlogos/soccer/500/363.png"),
            FavoriteTeam("liverpool", "Liverpool", "LIV", "football", "Premier League", listOf("Liverpool FC"), "https://a.espncdn.com/i/teamlogos/soccer/500/364.png"),
            FavoriteTeam("man-city", "Manchester City", "MCI", "football", "Premier League", listOf("Man City", "Manchester City FC"), "https://a.espncdn.com/i/teamlogos/soccer/500/382.png"),
            FavoriteTeam("man-utd", "Manchester United", "MUN", "football", "Premier League", listOf("Man United", "Man Utd"), "https://a.espncdn.com/i/teamlogos/soccer/500/360.png"),
            FavoriteTeam("tottenham", "Tottenham Hotspur", "TOT", "football", "Premier League", listOf("Tottenham", "Spurs"), "https://a.espncdn.com/i/teamlogos/soccer/500/367.png"),
            FavoriteTeam("real-madrid", "Real Madrid", "RMA", "football", "La Liga", listOf("Real Madrid CF"), "https://a.espncdn.com/i/teamlogos/soccer/500/86.png"),
            FavoriteTeam("barcelona", "Barcelona", "BAR", "football", "La Liga", listOf("FC Barcelona", "Barca"), "https://a.espncdn.com/i/teamlogos/soccer/500/83.png"),
            FavoriteTeam("bayern", "Bayern Munich", "BAY", "football", "Bundesliga", listOf("FC Bayern Munich"), "https://a.espncdn.com/i/teamlogos/soccer/500/132.png"),
            FavoriteTeam("psg", "Paris Saint-Germain", "PSG", "football", "Ligue 1", listOf("PSG"), "https://a.espncdn.com/i/teamlogos/soccer/500/160.png"),
            FavoriteTeam("inter-milan", "Inter Milan", "INT", "football", "Serie A", listOf("Inter"), "https://a.espncdn.com/i/teamlogos/soccer/500/110.png"),
            FavoriteTeam("india-cricket", "India", "IND", "cricket", "International", listOf("IND"), "https://a.espncdn.com/i/teamlogos/countries/500/ind.png"),
            FavoriteTeam("mi", "Mumbai Indians", "MI", "cricket", "IPL", listOf("MI"), "https://scores.iplt20.com/ipl/teamlogos/MI.png"),
            FavoriteTeam("csk", "Chennai Super Kings", "CSK", "cricket", "IPL", listOf("CSK"), "https://scores.iplt20.com/ipl/teamlogos/CSK.png"),
            FavoriteTeam("rcb", "Royal Challengers Bengaluru", "RCB", "cricket", "IPL", listOf("RCB"), "https://scores.iplt20.com/ipl/teamlogos/RCB.png"),
            FavoriteTeam("kkr", "Kolkata Knight Riders", "KKR", "cricket", "IPL", listOf("KKR"), "https://scores.iplt20.com/ipl/teamlogos/KKR.png"),
        )
    }
}

data class LiveMatch(
    val id: String,
    val league: String,
    val homeName: String,
    val awayName: String,
    val homeScore: String,
    val awayScore: String,
    val statusText: String,
    val isLive: Boolean,
    val watchUrl: String,
)
