package com.aditya.streamy.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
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
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.aditya.streamy.data.CatalogTitle
import com.aditya.streamy.data.LiveMatch
import com.aditya.streamy.data.StreamyWorkspace
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HomeScreen(
    workspace: StreamyWorkspace,
    onOpenTitle: (CatalogTitle) -> Unit,
    onGoWatchlist: () -> Unit,
    onOpenHistory: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    val favorites by workspace.favorites.collectAsState()
    val history by workspace.history.collectAsState()
    val films by workspace.discoveryFilms.collectAsState()
    val series by workspace.discoverySeries.collectAsState()
    val genres by workspace.discoveryGenres.collectAsState()
    val loading by workspace.discoveryLoading.collectAsState()
    val error by workspace.discoveryError.collectAsState()
    val country by workspace.country.collectAsState()
    val languages by workspace.languages.collectAsState()
    val visibleServices by workspace.visibleServices.collectAsState()
    val discoveryFilter by workspace.discoveryFilter.collectAsState()
    val upcoming by workspace.upcomingEpisodes.collectAsState()
    val followed by workspace.followed.collectAsState()
    val liveMatches by workspace.liveMatches.collectAsState()

    val services = workspace.activeServices()
    val upNext = favorites.filterNot { it.isWatched }.take(12)

    LaunchedEffect(country, languages, visibleServices, discoveryFilter) {
        workspace.refreshDiscovery()
    }
    LaunchedEffect(followed) {
        workspace.refreshUpcoming()
    }
    LaunchedEffect(Unit) {
        workspace.refreshLiveSports()
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Home", fontWeight = FontWeight.Bold) },
                actions = {
                    IconButton(onClick = onOpenHistory) {
                        Icon(Icons.Default.History, contentDescription = "History")
                    }
                    IconButton(onClick = {
                        scope.launch {
                            workspace.syncNow()
                            workspace.refreshDiscovery()
                            workspace.refreshUpcoming()
                            workspace.refreshLiveSports()
                        }
                    }) {
                        Icon(Icons.Default.Refresh, contentDescription = "Refresh")
                    }
                },
            )
        },
    ) { padding ->
        LazyColumn(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding),
            contentPadding = PaddingValues(top = 8.dp, bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(22.dp),
        ) {
            if (liveMatches.isNotEmpty()) {
                item {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        SectionHeader("Live & Today's Matches")
                        LazyRow(
                            contentPadding = PaddingValues(horizontal = 16.dp),
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            items(liveMatches, key = { it.id }) { match ->
                                Column {
                                    LiveMatchCard(match) { openExternalUrl(context, match.watchUrl) }
                                    PlayOnAction(workspace, "${match.homeName} vs ${match.awayName}", match.watchUrl)
                                }
                            }
                        }
                    }
                }
            }

            val continuing = history.filter { it.isInProgress }.take(12)
            if (continuing.isNotEmpty()) {
                item {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        SectionHeader("Continue Watching")
                        LazyRow(
                            contentPadding = PaddingValues(horizontal = 16.dp),
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            items(continuing, key = { it.id }) { entry ->
                                Column {
                                    WideCard(
                                        title = entry.displayTitle,
                                        subtitle = entry.resolvedService.displayName,
                                        artworkUrl = entry.artwork,
                                        service = entry.resolvedService,
                                        progress = entry.progress,
                                        onClick = {
                                            workspace.recordOpened(entry.resolvedService, entry.url, entry.displayTitle, entry.artwork)
                                            openExternalUrl(context, entry.url)
                                        },
                                    )
                                    PlayOnAction(workspace, entry.displayTitle, entry.url)
                                }
                            }
                        }
                    }
                }
            }

            if (upNext.isNotEmpty()) {
                item {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        SectionHeader(
                            title = "Up Next",
                            detail = if (favorites.count { !it.isWatched } > upNext.size) "${favorites.count { !it.isWatched }} to watch" else null,
                            actionLabel = "See All",
                            onAction = onGoWatchlist,
                        )
                        LazyRow(
                            contentPadding = PaddingValues(horizontal = 16.dp),
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            items(upNext, key = { it.id }) { item ->
                                val entry = history.firstOrNull { it.url == item.url }
                                Column {
                                    WideCard(
                                        title = item.displayTitle,
                                        subtitle = item.resolvedService.displayName,
                                        artworkUrl = item.artwork ?: entry?.artwork,
                                        service = item.resolvedService,
                                        progress = entry?.takeIf { it.isInProgress }?.progress,
                                        onClick = {
                                            workspace.recordOpened(item.resolvedService, item.url, item.displayTitle, item.artwork)
                                            openExternalUrl(context, item.url)
                                        },
                                    )
                                    PlayOnAction(workspace, item.displayTitle, item.url)
                                }
                            }
                        }
                    }
                }
            }

            item {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    SectionHeader(title = "Popular on Your Services")
                    LazyRow(
                        contentPadding = PaddingValues(horizontal = 16.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        item {
                            FilterChip(
                                selected = discoveryFilter.isEmpty(),
                                onClick = { workspace.setDiscoveryFilter("") },
                                label = { Text("All") },
                            )
                        }
                        items(services, key = { it.id }) { svc ->
                            FilterChip(
                                selected = discoveryFilter == svc.id,
                                onClick = { workspace.setDiscoveryFilter(svc.id) },
                                leadingIcon = { ServiceBadge(svc, size = 16.dp) },
                                label = { Text(svc.displayName) },
                            )
                        }
                    }
                }
            }

            if (loading && films.isEmpty() && series.isEmpty()) {
                item {
                    Box(modifier = Modifier.fillMaxWidth().padding(32.dp), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator()
                    }
                }
            } else if (error != null && films.isEmpty() && series.isEmpty()) {
                item {
                    NoticeCard(
                        title = "Couldn't load catalog",
                        body = error ?: "Check your connection.",
                        actionLabel = "Try Again",
                        onAction = { scope.launch { workspace.refreshDiscovery() } },
                    )
                }
            }

            if (films.isNotEmpty()) {
                item {
                    RankedShelf("Top 10 Films", films.take(10), onOpenTitle, workspace)
                }
            }

            if (series.isNotEmpty()) {
                item {
                    RankedShelf("Top 10 Series", series.take(10), onOpenTitle, workspace)
                }
            }

            items(genres, key = { it.name }) { shelf ->
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    SectionHeader(shelf.name)
                    LazyRow(
                        contentPadding = PaddingValues(horizontal = 16.dp),
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        items(shelf.titles, key = { it.key }) { title ->
                            PosterCard(workspace = workspace, title = title, showsKind = true, onClick = { onOpenTitle(title) })
                        }
                    }
                }
            }

            if (upcoming.isNotEmpty()) {
                item {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        SectionHeader("Coming Up", detail = "Announced air dates")
                        Column(
                            modifier = Modifier.padding(horizontal = 16.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            upcoming.take(6).forEach { ep ->
                                Surface(
                                    shape = RoundedCornerShape(12.dp),
                                    color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.6f),
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(12.dp))
                                        .clickable { onOpenTitle(ep.series) },
                                ) {
                                    Row(
                                        modifier = Modifier.padding(10.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                                    ) {
                                        AsyncImage(
                                            model = ep.series.artworkUrl,
                                            contentDescription = ep.series.displayTitle,
                                            contentScale = ContentScale.Crop,
                                            modifier = Modifier.size(width = 40.dp, height = 60.dp).clip(RoundedCornerShape(6.dp)),
                                        )
                                        Column(modifier = Modifier.weight(1f)) {
                                            Text(ep.series.displayTitle, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis)
                                            Text("S${ep.season}, E${ep.episode} · ${ep.name}", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 2)
                                        }
                                        PlayOnAction(workspace, ep.series.displayTitle, catalogTitle = ep.series)
                                        Text(ep.airDate, style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold), color = MaterialTheme.colorScheme.primary)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if (followed.isNotEmpty()) {
                item {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        SectionHeader("Series You Follow")
                        LazyRow(
                            contentPadding = PaddingValues(horizontal = 16.dp),
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            items(followed, key = { it.key }) { title ->
                                PosterCard(workspace = workspace, title = title, onClick = { onOpenTitle(title) })
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun RankedShelf(
    title: String,
    titles: List<CatalogTitle>,
    onOpenTitle: (CatalogTitle) -> Unit,
    workspace: StreamyWorkspace,
) {
    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
        SectionHeader(title)
        LazyRow(
            contentPadding = PaddingValues(horizontal = 16.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            itemsIndexed(titles, key = { _, item -> item.key }) { index, item ->
                Row(verticalAlignment = Alignment.Bottom) {
                    Text(
                        text = "${index + 1}",
                        fontSize = 64.sp,
                        fontWeight = FontWeight.Black,
                        color = MaterialTheme.colorScheme.onBackground.copy(alpha = 0.22f),
                        modifier = Modifier.padding(end = 2.dp),
                    )
                    PosterCard(workspace = workspace, title = item, onClick = { onOpenTitle(item) })
                }
            }
        }
    }
}

@Composable
private fun LiveMatchCard(match: LiveMatch, onClick: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = MaterialTheme.colorScheme.surfaceVariant,
        modifier = Modifier
            .width(230.dp)
            .clip(RoundedCornerShape(14.dp))
            .clickable(onClick = onClick),
    ) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                if (match.isLive) {
                    Box(modifier = Modifier.size(8.dp).clip(CircleShape).background(Color(0xFF22C55E)))
                }
                Text(match.league, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, modifier = Modifier.weight(1f))
                Text(match.statusText, style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.Bold), color = if (match.isLive) Color(0xFF22C55E) else MaterialTheme.colorScheme.primary)
            }
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Text(match.homeName, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                Spacer(Modifier.width(8.dp))
                Text(match.homeScore, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.Bold))
            }
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Text(match.awayName, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                Spacer(Modifier.width(8.dp))
                Text(match.awayScore, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.Bold))
            }
        }
    }
}
