package com.aditya.streamy.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Bookmark
import androidx.compose.material.icons.filled.BookmarkBorder
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Link
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import coil.compose.AsyncImage
import com.aditya.streamy.data.CatalogMetadata
import com.aditya.streamy.data.CatalogTitle
import com.aditya.streamy.data.RegionalAvailability
import com.aditya.streamy.data.StreamingDestination
import com.aditya.streamy.data.StreamingService
import com.aditya.streamy.data.StreamyWorkspace
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun TitleDetailScreen(
    title: CatalogTitle,
    workspace: StreamyWorkspace,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val snackbar = remember { SnackbarHostState() }

    val country by workspace.country.collectAsState()
    val favorites by workspace.favorites.collectAsState()
    val followed by workspace.followed.collectAsState()
    val user by workspace.account.user.collectAsState()
    val services = workspace.activeServices()

    var metadata by remember { mutableStateOf<CatalogMetadata?>(null) }
    var availability by remember { mutableStateOf<RegionalAvailability?>(null) }
    var directLinks by remember { mutableStateOf<List<StreamingDestination>>(emptyList()) }
    var loadingAvail by remember { mutableStateOf(true) }
    var loadingLinks by remember { mutableStateOf(false) }
    var linksError by remember { mutableStateOf<String?>(null) }
    var expandedSynopsis by remember { mutableStateOf(false) }

    val isFollowing = followed.any { it.key == title.key }
    val isSaved = favorites.any { it.title == title.displayTitle }
    val watchSources = availability?.sources(services).orEmpty()

    LaunchedEffect(title.key, country) {
        loadingAvail = true
        launch { metadata = runCatching { workspace.catalogClient.metadata(title) }.getOrNull() }
        launch {
            availability = runCatching { workspace.catalogClient.availability(title, country) }.getOrNull()
            loadingAvail = false
        }
    }

    fun exactLink(svc: StreamingService): StreamingDestination? =
        directLinks.firstOrNull { it.matchedService == svc && it.link.startsWith("https://") }

    fun openWatch(svc: StreamingService) {
        val url = exactLink(svc)?.link ?: svc.searchUrl(title.displayTitle)
        workspace.recordOpened(svc, url, title.displayTitle, title.artworkUrl)
        openExternalUrl(context, url)
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(title.displayTitle, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                    }
                },
                actions = {
                    availability?.link?.let { link ->
                        IconButton(onClick = { shareUrl(context, title.displayTitle, link) }) {
                            Icon(Icons.Default.Share, contentDescription = "Share")
                        }
                    }
                },
            )
        },
        snackbarHost = { SnackbarHost(snackbar) },
    ) { padding ->
        LazyColumn(
            modifier = Modifier.fillMaxSize().padding(padding),
            contentPadding = PaddingValues(16.dp),
            verticalArrangement = Arrangement.spacedBy(20.dp),
        ) {
            item {
                Row(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.Bottom) {
                    AsyncImage(
                        model = title.artworkUrl,
                        contentDescription = title.displayTitle,
                        contentScale = ContentScale.Crop,
                        modifier = Modifier
                            .size(width = 120.dp, height = 180.dp)
                            .clip(RoundedCornerShape(12.dp))
                            .background(MaterialTheme.colorScheme.surfaceVariant),
                    )
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(title.displayTitle, style = MaterialTheme.typography.headlineSmall.copy(fontWeight = FontWeight.Bold))
                        val facts = buildList {
                            if (title.year.isNotBlank()) add(title.year)
                            add(title.kindLabel)
                            val mins = metadata?.runtime ?: metadata?.episodeRunTime?.firstOrNull()
                            if (mins != null && mins > 0) add(if (mins >= 60) "${mins / 60}h ${mins % 60}m" else "${mins}m")
                            metadata?.numberOfSeasons?.let { add(if (it == 1) "1 season" else "$it seasons") }
                            val rating = metadata?.voteAverage
                            if (rating != null && (metadata?.voteCount ?: 0) > 0) add("★ %.1f".format(rating))
                        }.joinToString(" · ")
                        Text(facts, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        metadata?.genres?.take(3)?.takeIf { it.isNotEmpty() }?.let { g ->
                            Text(g.joinToString(", ") { it.name }, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                }
            }

            item {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    PlayOnAction(
                        workspace, title.displayTitle,
                        url = directLinks.filter { it.link.startsWith("https://") }
                            .minByOrNull { listOf("subscription", "free", "addon", "rent", "buy").indexOf(it.type).let { rank -> if (rank < 0) 5 else rank } }?.link,
                        catalogTitle = title,
                    )
                    val primarySvc = watchSources.firstOrNull()?.first
                    if (primarySvc != null) {
                        val hasExact = exactLink(primarySvc) != null
                        Button(
                            onClick = { openWatch(primarySvc) },
                            modifier = Modifier.fillMaxWidth().height(48.dp),
                        ) {
                            ServiceBadge(primarySvc, size = 20.dp)
                            Spacer(Modifier.width(8.dp))
                            Text(if (hasExact) "Watch on ${primarySvc.displayName}" else "Find on ${primarySvc.displayName}")
                        }
                    } else if (loadingAvail) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                            Text("Checking where to watch…", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }

                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                        OutlinedButton(
                            onClick = {
                                val svc = primarySvc ?: services.firstOrNull() ?: StreamingService.YOUTUBE
                                val url = exactLink(svc)?.link ?: svc.searchUrl(title.displayTitle)
                                val added = workspace.addFavorite(title.displayTitle, svc, url, title.artworkUrl)
                                scope.launch {
                                    snackbar.showSnackbar(if (added) "Saved to Watchlist" else "Already in Watchlist")
                                }
                            },
                            modifier = Modifier.weight(1f),
                        ) {
                            Icon(if (isSaved) Icons.Default.Bookmark else Icons.Default.BookmarkBorder, contentDescription = null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(6.dp))
                            Text(if (isSaved) "Saved" else "Save")
                        }
                        if (title.kind == "tv") {
                            OutlinedButton(
                                onClick = { workspace.toggleFollow(title) },
                                modifier = Modifier.weight(1f),
                            ) {
                                if (isFollowing) {
                                    Icon(Icons.Default.Check, contentDescription = null, modifier = Modifier.size(18.dp))
                                    Spacer(Modifier.width(6.dp))
                                }
                                Text(if (isFollowing) "Following" else "Follow")
                            }
                        }
                    }

                    val activeParty by workspace.watchParty.party.collectAsState()
                    if (activeParty != null) {
                        OutlinedButton(
                            onClick = {
                                val svc = primarySvc ?: services.firstOrNull() ?: StreamingService.YOUTUBE
                                val url = exactLink(svc)?.link ?: svc.searchUrl(title.displayTitle)
                                scope.launch {
                                    val ok = workspace.watchParty.addToQueue(
                                        title = title.displayTitle,
                                        mediaUrl = url,
                                        service = svc,
                                        posterUrl = title.artworkUrl,
                                        playNow = false,
                                    )
                                    snackbar.showSnackbar(if (ok) "Queued in ${activeParty!!.displayName}" else "Couldn't add to party queue")
                                }
                            },
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Text("Add to ${activeParty!!.displayName} Queue")
                        }
                    }
                }
            }

            val overview = metadata?.overview?.takeIf { it.isNotBlank() } ?: title.overview.orEmpty()
            if (overview.isNotBlank()) {
                item {
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        metadata?.tagline?.takeIf { it.isNotBlank() }?.let {
                            Text(it, style = MaterialTheme.typography.titleSmall.copy(fontStyle = FontStyle.Italic), color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Text(
                            text = overview,
                            style = MaterialTheme.typography.bodyMedium,
                            maxLines = if (expandedSynopsis) Int.MAX_VALUE else 5,
                            overflow = TextOverflow.Ellipsis,
                        )
                        if (overview.length > 240) {
                            TextButton(onClick = { expandedSynopsis = !expandedSynopsis }) {
                                Text(if (expandedSynopsis) "Show Less" else "Show More")
                            }
                        }
                    }
                }
            }

            item {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text("Where to Watch ($country)", style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.Bold))
                    if (directLinks.isNotEmpty()) {
                        directLinks.forEach { opt ->
                            Surface(
                                shape = RoundedCornerShape(12.dp),
                                color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.6f),
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Row(
                                    modifier = Modifier.padding(12.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                                ) {
                                    opt.matchedService?.let { ServiceBadge(it, size = 32.dp) }
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(opt.service.name, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.SemiBold))
                                        Text(opt.description, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    }
                                    PlayOnAction(workspace, title.displayTitle, opt.link)
                                    Button(onClick = { openExternalUrl(context, opt.link) }) {
                                        Text("Open")
                                    }
                                }
                            }
                        }
                    } else if (watchSources.isNotEmpty()) {
                        watchSources.forEach { (svc, accessLabel) ->
                            Surface(
                                shape = RoundedCornerShape(12.dp),
                                color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.6f),
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Row(
                                    modifier = Modifier.padding(12.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                                ) {
                                    ServiceBadge(svc, size = 32.dp)
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(svc.displayName, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.SemiBold))
                                        Text(accessLabel, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    }
                                    OutlinedButton(onClick = { openWatch(svc) }) {
                                        Text("Find")
                                    }
                                }
                            }
                        }
                    } else if (!loadingAvail) {
                        Text("No streaming services are listed for $country.", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }

                    if (linksError != null) {
                        Text(linksError.orEmpty(), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                    }

                    OutlinedButton(
                        enabled = !loadingLinks,
                        onClick = {
                            if (user == null) {
                                scope.launch { workspace.account.startSignIn(context) }
                                return@OutlinedButton
                            }
                            scope.launch {
                                loadingLinks = true
                                linksError = null
                                runCatching { workspace.catalogClient.directLinks(title, country) }
                                    .onSuccess { directLinks = it }
                                    .onFailure { linksError = it.message }
                                loadingLinks = false
                            }
                        },
                    ) {
                        Icon(Icons.Default.Link, contentDescription = null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text(
                            when {
                                loadingLinks -> "Checking Direct Links…"
                                user == null -> "Sign In to Get Direct Links"
                                directLinks.isEmpty() -> "Get Direct Links to This Title"
                                else -> "Refresh Direct Links"
                            }
                        )
                    }
                }
            }

            val cast = metadata?.cast.orEmpty()
            if (cast.isNotEmpty()) {
                item {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text("Cast", style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.Bold))
                        LazyRow(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            items(cast.take(20)) { person ->
                                Column(modifier = Modifier.width(88.dp)) {
                                    Box(
                                        modifier = Modifier
                                            .size(width = 88.dp, height = 118.dp)
                                            .clip(RoundedCornerShape(10.dp))
                                            .background(MaterialTheme.colorScheme.surfaceVariant),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        if (person.artworkUrl != null) {
                                            AsyncImage(model = person.artworkUrl, contentDescription = person.name, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
                                        } else {
                                            Icon(Icons.Default.Person, contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                                        }
                                    }
                                    Spacer(Modifier.height(4.dp))
                                    Text(person.name, style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold), maxLines = 2, overflow = TextOverflow.Ellipsis)
                                    Text(person.description, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        }
                    }
                }
            }

            item {
                Text(
                    text = "Catalog data from TMDB. Availability by JustWatch. Direct links by Movie of the Night.",
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}
