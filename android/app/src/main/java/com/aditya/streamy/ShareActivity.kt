package com.aditya.streamy

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.aditya.streamy.data.SharedWatchlistSummary
import com.aditya.streamy.data.StreamingService
import com.aditya.streamy.data.StreamyWorkspace
import com.aditya.streamy.data.WatchPartySavedRoom
import com.aditya.streamy.ui.StreamyTheme
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import okhttp3.Request
import java.net.URLEncoder

class ShareActivity : ComponentActivity() {
    private val workspace: StreamyWorkspace get() = (application as StreamyApp).workspace

    @Serializable
    private data class YouTubeOEmbed(val title: String, val thumbnail_url: String? = null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val sharedText = intent?.takeIf { it.action == Intent.ACTION_SEND }
            ?.getStringExtra(Intent.EXTRA_TEXT)
            .orEmpty()
        val extractedUrl = extractUrl(sharedText)

        setContent {
            StreamyTheme {
                val scope = rememberCoroutineScope()
                var title by remember { mutableStateOf("Save to Streamy") }
                var status by remember { mutableStateOf("Loading…") }
                var artwork by remember { mutableStateOf<String?>(null) }
                var sharedLists by remember { mutableStateOf<List<SharedWatchlistSummary>>(emptyList()) }
                var partyRooms by remember { mutableStateOf<List<WatchPartySavedRoom>>(emptyList()) }
                var ready by remember { mutableStateOf(false) }

                LaunchedEffect(Unit) {
                    if (extractedUrl == null) {
                        status = "Share a video link to save it to Streamy."
                        delay(1200)
                        finish()
                        return@LaunchedEffect
                    }

                    val canonical = canonicalizeUrl(extractedUrl)
                    val svc = StreamingService.fromUrl(canonical)
                    val (resolvedTitle, resolvedArt) = resolveDetails(canonical, svc)
                    title = resolvedTitle
                    artwork = resolvedArt

                    if (workspace.account.user.value != null) {
                        workspace.refreshSharedWatchlists()
                        workspace.watchParty.refreshSavedRooms()
                        sharedLists = workspace.sharedWatchlists.value
                        partyRooms = workspace.watchParty.savedRooms.value
                    }

                    if (sharedLists.isEmpty() && partyRooms.isEmpty()) {
                        status = "Saving to Personal Watchlist…"
                        workspace.addFavorite(resolvedTitle, svc, canonical, resolvedArt)
                        status = "Saved to Personal Watchlist"
                        delay(900)
                        finish()
                    } else {
                        status = "Choose a destination"
                        ready = true
                    }
                }

                Surface(
                    shape = RoundedCornerShape(20.dp),
                    color = MaterialTheme.colorScheme.surface,
                    tonalElevation = 6.dp,
                    modifier = Modifier.fillMaxWidth().padding(16.dp),
                ) {
                    Column(
                        modifier = Modifier.padding(20.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Text(title, style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.Bold), textAlign = TextAlign.Center)
                        Text(status, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)

                        if (!ready && status == "Loading…") {
                            Spacer(Modifier.height(4.dp))
                            CircularProgressIndicator()
                        }

                        if (ready && extractedUrl != null) {
                            val canonical = canonicalizeUrl(extractedUrl)
                            val svc = StreamingService.fromUrl(canonical)
                            Button(
                                modifier = Modifier.fillMaxWidth(),
                                onClick = {
                                    ready = false
                                    status = "Saving to Personal Watchlist…"
                                    scope.launch {
                                        workspace.addFavorite(title, svc, canonical, artwork)
                                        status = "Saved to Personal Watchlist"
                                        delay(800)
                                        finish()
                                    }
                                },
                            ) {
                                Text("Personal Watchlist")
                            }
                            partyRooms.take(3).forEach { room ->
                                OutlinedButton(
                                    modifier = Modifier.fillMaxWidth(),
                                    onClick = {
                                        ready = false
                                        status = "Queueing in ${room.displayName}…"
                                        scope.launch {
                                            val ok = workspace.watchParty.addToQueue(
                                                code = room.code,
                                                title = title,
                                                mediaUrl = canonical,
                                                service = svc,
                                                posterUrl = artwork,
                                                playNow = false,
                                            )
                                            status = if (ok) "Queued in ${room.displayName}" else "Couldn't add to party queue"
                                            delay(800)
                                            finish()
                                        }
                                    },
                                ) {
                                    Text("Party: ${room.displayName} (${room.code})")
                                }
                            }
                            sharedLists.take(5).forEach { list ->
                                OutlinedButton(
                                    modifier = Modifier.fillMaxWidth(),
                                    onClick = {
                                        ready = false
                                        status = "Saving to ${list.name}…"
                                        scope.launch {
                                            workspace.addSharedItem(list.id, title, canonical, svc, artwork)
                                            status = "Added to ${list.name}"
                                            delay(800)
                                            finish()
                                        }
                                    },
                                ) {
                                    Text("${list.name} (${list.toWatchCount})")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private fun extractUrl(text: String): String? {
        val regex = Regex("https?://\\S+")
        return regex.find(text)?.value?.trimEnd('.', ',', ')', ']')
    }

    private fun canonicalizeUrl(raw: String): String {
        val ytRegex = Regex("(?:youtube\\.com/(?:watch\\?v=|shorts/|live/|embed/)|youtu\\.be/)([A-Za-z0-9_-]{11})")
        val id = ytRegex.find(raw)?.groupValues?.getOrNull(1)
        return if (id != null) "https://www.youtube.com/watch?v=$id" else raw
    }

    private suspend fun resolveDetails(url: String, svc: StreamingService): Pair<String, String?> = withContext(Dispatchers.IO) {
        if (svc == StreamingService.YOUTUBE) {
            val encoded = URLEncoder.encode(url, "UTF-8")
            val req = Request.Builder().url("https://www.youtube.com/oembed?url=$encoded&format=json").get().build()
            runCatching {
                workspace.http.newCall(req).execute().use { res ->
                    if (!res.isSuccessful) return@use null
                    val oembed = workspace.json.decodeFromString<YouTubeOEmbed>(res.body?.string().orEmpty())
                    oembed.title to oembed.thumbnail_url
                }
            }.getOrNull()?.let { return@withContext it }
            return@withContext "YouTube video" to null
        }
        val host = runCatching { java.net.URI(url).host }.getOrNull() ?: svc.displayName
        host to null
    }
}
