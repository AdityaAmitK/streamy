package com.aditya.streamy.ui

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
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.BookmarkAdd
import androidx.compose.material.icons.filled.Clear
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.AssistChip
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import coil.compose.AsyncImage
import com.aditya.streamy.data.CatalogTitle
import com.aditya.streamy.data.StreamingService
import com.aditya.streamy.data.StreamyWorkspace
import com.aditya.streamy.data.YouTubeVideo
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private enum class SearchScope(val label: String) { ALL("All"), FILMS("Films"), SERIES("Series") }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SearchScreen(
    workspace: StreamyWorkspace,
    onOpenTitle: (CatalogTitle) -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    val favorites by workspace.favorites.collectAsState()
    val history by workspace.history.collectAsState()
    val discoveryFilms by workspace.discoveryFilms.collectAsState()
    val discoverySeries by workspace.discoverySeries.collectAsState()
    val services = workspace.activeServices()

    var query by remember { mutableStateOf("") }
    var searchScope by remember { mutableStateOf(SearchScope.ALL) }
    var catalogResults by remember { mutableStateOf<List<CatalogTitle>>(emptyList()) }
    var catalogPage by remember { mutableIntStateOf(1) }
    var hasMore by remember { mutableStateOf(false) }
    var catalogLoading by remember { mutableStateOf(false) }
    var catalogError by remember { mutableStateOf<String?>(null) }

    var youtubeResults by remember { mutableStateOf<List<YouTubeVideo>>(emptyList()) }
    var youtubeLoading by remember { mutableStateOf(false) }

    val term = query.trim()

    LaunchedEffect(term) {
        if (term.length < 2) {
            catalogResults = emptyList()
            youtubeResults = emptyList()
            catalogError = null
            hasMore = false
            return@LaunchedEffect
        }
        delay(350)
        catalogLoading = true
        catalogError = null
        catalogPage = 1
        launch {
            runCatching { workspace.catalogClient.searchMulti(term, 1) }
                .onSuccess { (items, more) ->
                    catalogResults = items
                    hasMore = more
                }
                .onFailure { catalogError = it.message ?: "Search failed." }
            catalogLoading = false
        }
        launch {
            youtubeLoading = true
            youtubeResults = runCatching { workspace.catalogClient.searchYouTube(term) }.getOrDefault(emptyList())
            youtubeLoading = false
        }
    }

    val filteredCatalog = catalogResults.filter {
        when (searchScope) {
            SearchScope.ALL -> true
            SearchScope.FILMS -> it.kind == "movie"
            SearchScope.SERIES -> it.kind == "tv"
        }
    }

    val libraryMatches = if (term.isEmpty()) emptyList() else {
        val fromHistory = history.filter { it.displayTitle.contains(term, ignoreCase = true) }
            .map { Triple(it.displayTitle, it.resolvedService, it.url) to it.artwork }
        val fromFavs = favorites.filter { it.displayTitle.contains(term, ignoreCase = true) }
            .map { Triple(it.displayTitle, it.resolvedService, it.url) to it.artwork }
        (fromHistory + fromFavs).distinctBy { it.first.third }.take(8)
    }

    Scaffold(
        topBar = {
            TopAppBar(title = { Text("Search", fontWeight = FontWeight.Bold) })
        },
    ) { padding ->
        LazyColumn(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding),
            contentPadding = PaddingValues(bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(18.dp),
        ) {
            item {
                Column(modifier = Modifier.padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(
                        value = query,
                        onValueChange = { query = it },
                        placeholder = { Text("Films, series, YouTube, your library") },
                        leadingIcon = { Icon(Icons.Default.Search, contentDescription = null) },
                        trailingIcon = {
                            if (query.isNotEmpty()) {
                                IconButton(onClick = { query = "" }) {
                                    Icon(Icons.Default.Clear, contentDescription = "Clear")
                                }
                            }
                        },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    if (term.isNotEmpty()) {
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            SearchScope.entries.forEach { sc ->
                                FilterChip(
                                    selected = searchScope == sc,
                                    onClick = { searchScope = sc },
                                    label = { Text(sc.label) },
                                )
                            }
                        }
                    }
                }
            }

            if (term.isEmpty()) {
                val suggestions = (discoveryFilms.take(10) + discoverySeries.take(10)).shuffled()
                if (suggestions.isNotEmpty()) {
                    item {
                        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                            SectionHeader("Popular on Your Services")
                            LazyRow(
                                contentPadding = PaddingValues(horizontal = 16.dp),
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                            ) {
                                items(suggestions, key = { it.key }) { title ->
                                    PosterCard(workspace = workspace, title = title, showsKind = true, onClick = { onOpenTitle(title) })
                                }
                            }
                        }
                    }
                }
            } else {
                if (libraryMatches.isNotEmpty()) {
                    item {
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            SectionHeader("In Your Library")
                            Column(
                                modifier = Modifier.padding(horizontal = 16.dp),
                                verticalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                libraryMatches.forEach { (triple, artwork) ->
                                    val (title, svc, url) = triple
                                    Surface(
                                        shape = RoundedCornerShape(10.dp),
                                        color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.6f),
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .clip(RoundedCornerShape(10.dp))
                                            .clickable { openExternalUrl(context, url) },
                                    ) {
                                        Row(
                                            modifier = Modifier.padding(10.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                                        ) {
                                            if (artwork != null) {
                                                AsyncImage(
                                                    model = artwork,
                                                    contentDescription = title,
                                                    contentScale = ContentScale.Crop,
                                                    modifier = Modifier.size(width = 72.dp, height = 40.dp).clip(RoundedCornerShape(6.dp)),
                                                )
                                            } else {
                                                ServiceBadge(svc, size = 28.dp)
                                            }
                                            Column(modifier = Modifier.weight(1f)) {
                                                Text(title, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis)
                                                Text(svc.displayName, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                            }
                                            PlayOnAction(workspace, title, url)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                item {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        SectionHeader(if (searchScope == SearchScope.ALL) "Films & Series" else searchScope.label)
                        if (catalogLoading && filteredCatalog.isEmpty()) {
                            Box(modifier = Modifier.fillMaxWidth().padding(20.dp), contentAlignment = Alignment.Center) {
                                CircularProgressIndicator()
                            }
                        } else if (catalogError != null) {
                            NoticeCard(title = "Catalog search failed", body = catalogError.orEmpty())
                        } else if (filteredCatalog.isEmpty() && term.length >= 2) {
                            Text(
                                text = "No matching films or series.",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.padding(horizontal = 16.dp),
                            )
                        } else {
                            LazyRow(
                                contentPadding = PaddingValues(horizontal = 16.dp),
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                            ) {
                                items(filteredCatalog, key = { it.key }) { title ->
                                    PosterCard(workspace = workspace, title = title, showsKind = searchScope == SearchScope.ALL, onClick = { onOpenTitle(title) })
                                }
                            }
                            if (hasMore) {
                                OutlinedButton(
                                    onClick = {
                                        val nextPage = catalogPage + 1
                                        scope.launch {
                                            catalogLoading = true
                                            runCatching { workspace.catalogClient.searchMulti(term, nextPage) }
                                                .onSuccess { (moreItems, more) ->
                                                    catalogPage = nextPage
                                                    catalogResults = (catalogResults + moreItems).distinctBy { it.key }
                                                    hasMore = more
                                                }
                                            catalogLoading = false
                                        }
                                    },
                                    modifier = Modifier.padding(horizontal = 16.dp),
                                ) {
                                    Text(if (catalogLoading) "Loading…" else "Load More Results")
                                }
                            }
                        }
                    }
                }

                item {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        SectionHeader(
                            title = "YouTube",
                            actionLabel = "Open YouTube",
                            onAction = { openExternalUrl(context, StreamingService.YOUTUBE.searchUrl(term)) },
                        )
                        if (youtubeLoading && youtubeResults.isEmpty()) {
                            Box(modifier = Modifier.fillMaxWidth().padding(16.dp), contentAlignment = Alignment.Center) {
                                CircularProgressIndicator()
                            }
                        } else if (youtubeResults.isNotEmpty()) {
                            LazyRow(
                                contentPadding = PaddingValues(horizontal = 16.dp),
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                            ) {
                                items(youtubeResults, key = { it.id }) { video ->
                                    Column {
                                        WideCard(
                                            title = video.title,
                                            subtitle = video.channel,
                                            artworkUrl = video.artworkUrl,
                                            service = StreamingService.YOUTUBE,
                                            onClick = {
                                                workspace.recordOpened(StreamingService.YOUTUBE, video.url, video.title, video.artworkUrl)
                                                openExternalUrl(context, video.url)
                                            },
                                        )
                                        PlayOnAction(workspace, video.title, video.url)
                                        Spacer(Modifier.height(4.dp))
                                        AssistChip(
                                            onClick = { workspace.addFavorite(video.title, StreamingService.YOUTUBE, video.url, video.artworkUrl) },
                                            leadingIcon = { Icon(Icons.Default.BookmarkAdd, contentDescription = null, modifier = Modifier.size(16.dp)) },
                                            label = { Text("Save") },
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                item {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        SectionHeader("Search Inside a Source", detail = "Opens the app's own search")
                        LazyRow(
                            contentPadding = PaddingValues(horizontal = 16.dp),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            items(services, key = { it.id }) { svc ->
                                AssistChip(
                                    onClick = { openExternalUrl(context, svc.searchUrl(term)) },
                                    leadingIcon = { ServiceBadge(svc, size = 18.dp) },
                                    label = { Text(svc.displayName) },
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}
