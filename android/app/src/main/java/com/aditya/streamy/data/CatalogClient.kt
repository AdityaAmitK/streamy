package com.aditya.streamy.data

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.URLEncoder

class CatalogClient(
    private val http: OkHttpClient,
    private val json: Json,
    private val account: StreamyAccount,
) {
    @Serializable
    private data class TmdbListResponse(
        val results: List<CatalogTitle> = emptyList(),
        val page: Int = 1,
        @SerialName("total_pages") val totalPages: Int = 1,
    )

    @Serializable
    private data class GenreListResponse(val genres: List<CatalogGenre> = emptyList())

    @Serializable
    private data class ProvidersListResponse(val results: List<CatalogProvider> = emptyList())

    @Serializable
    private data class WatchProvidersResponse(val results: Map<String, RegionalAvailability> = emptyMap())

    @Serializable
    private data class MotnShow(
        val tmdbId: String = "",
        val streamingOptions: Map<String, List<StreamingDestination>> = emptyMap(),
    )

    suspend fun getGenres(kind: String): Map<Int, String> = withContext(Dispatchers.IO) {
        val raw = tmdbGet("genre/$kind/list")
        json.decodeFromString<GenreListResponse>(raw).genres.associate { it.id to it.name }
    }

    suspend fun getProviders(kind: String, region: String): List<CatalogProvider> = withContext(Dispatchers.IO) {
        val raw = tmdbGet("watch/providers/$kind", mapOf("watch_region" to region))
        json.decodeFromString<ProvidersListResponse>(raw).results
    }

    suspend fun discover(
        kind: String,
        region: String,
        providerIds: List<Int>,
        languages: List<String>,
        page: Int = 1,
    ): List<CatalogTitle> = withContext(Dispatchers.IO) {
        val params = mutableMapOf(
            "sort_by" to "popularity.desc",
            "page" to page.toString(),
            "include_adult" to "false",
        )
        if (providerIds.isNotEmpty()) {
            params["watch_region"] = region
            params["with_watch_providers"] = providerIds.joinToString("|")
        }
        if (languages.isNotEmpty()) {
            params["with_original_language"] = languages.joinToString("|")
        }
        val raw = tmdbGet("discover/$kind", params)
        json.decodeFromString<TmdbListResponse>(raw).results.map { it.withKind(kind) }
    }

    suspend fun searchMulti(query: String, page: Int = 1): Pair<List<CatalogTitle>, Boolean> = withContext(Dispatchers.IO) {
        val raw = tmdbGet("search/multi", mapOf("query" to query, "page" to page.toString(), "include_adult" to "false"))
        val decoded = json.decodeFromString<TmdbListResponse>(raw)
        val filtered = decoded.results.filter { it.mediaType == "movie" || it.mediaType == "tv" }
        filtered to (decoded.page < decoded.totalPages)
    }

    suspend fun metadata(title: CatalogTitle): CatalogMetadata = withContext(Dispatchers.IO) {
        val raw = tmdbGet("${title.kind}/${title.id}", mapOf("append_to_response" to "credits"))
        json.decodeFromString<CatalogMetadata>(raw)
    }

    suspend fun availability(title: CatalogTitle, country: String): RegionalAvailability? = withContext(Dispatchers.IO) {
        val raw = tmdbGet("${title.kind}/${title.id}/watch/providers")
        val decoded = json.decodeFromString<WatchProvidersResponse>(raw)
        decoded.results[country.uppercase()]
    }

    suspend fun directLinks(title: CatalogTitle, country: String): List<StreamingDestination> = withContext(Dispatchers.IO) {
        val token = account.validAccessToken() ?: error("Sign in to get direct links.")
        val tmdbKey = "${title.kind}/${title.id}"
        val encoded = URLEncoder.encode(tmdbKey, "UTF-8")
        val req = Request.Builder()
            .url("${StreamyRelay.BASE_URL}/motn/shows/$encoded")
            .header("Authorization", "Bearer $token")
            .get()
            .build()
        http.newCall(req).execute().use { res ->
            val body = res.body?.string().orEmpty()
            if (res.code == 404) return@withContext emptyList()
            if (!res.isSuccessful) error("Direct links lookup failed (${res.code}).")
            val show = json.decodeFromString<MotnShow>(body)
            show.streamingOptions[country.lowercase()].orEmpty()
        }
    }

    suspend fun searchYouTube(query: String): List<YouTubeVideo> = withContext(Dispatchers.IO) {
        val q = URLEncoder.encode(query, "UTF-8")
        val req = Request.Builder()
            .url("https://www.youtube.com/results?search_query=$q")
            .header("User-Agent", "Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/131.0.0.0 Mobile Safari/537.36")
            .header("Accept-Language", "en-US,en;q=0.9")
            .get()
            .build()
        val html = http.newCall(req).execute().use { res ->
            if (!res.isSuccessful) return@withContext emptyList()
            res.body?.string().orEmpty()
        }
        val marker = "var ytInitialData = "
        val start = html.indexOf(marker)
        if (start < 0) return@withContext emptyList()
        val end = html.indexOf(";</script>", start + marker.length)
        if (end < 0) return@withContext emptyList()
        val blob = html.substring(start + marker.length, end)
        val videos = mutableListOf<YouTubeVideo>()
        val seen = mutableSetOf<String>()
        val regex = Regex("\"videoId\":\"([A-Za-z0-9_-]{11})\".*?\"title\":\\{\"runs\":\\[\\{\"text\":\"([^\"]+)\"")
        for (match in regex.findAll(blob)) {
            val id = match.groupValues[1]
            if (!seen.add(id)) continue
            val title = match.groupValues[2]
                .replace("\\u0026", "&")
                .replace("\\\"", "\"")
            videos.add(
                YouTubeVideo(
                    id = id,
                    title = title,
                    channel = "YouTube",
                    url = "https://www.youtube.com/watch?v=$id",
                    artworkUrl = "https://i.ytimg.com/vi/$id/hqdefault.jpg",
                )
            )
            if (videos.size >= 10) break
        }
        videos
    }

    private fun tmdbGet(path: String, query: Map<String, String> = emptyMap()): String {
        val qs = if (query.isEmpty()) "" else "?" + query.entries.joinToString("&") { (k, v) ->
            "${URLEncoder.encode(k, "UTF-8")}=${URLEncoder.encode(v, "UTF-8")}"
        }
        val req = Request.Builder()
            .url("${StreamyRelay.BASE_URL}/tmdb/3/$path$qs")
            .get()
            .build()
        http.newCall(req).execute().use { res ->
            val body = res.body?.string().orEmpty()
            if (!res.isSuccessful) error("Catalog request failed (${res.code}).")
            return body
        }
    }
}
