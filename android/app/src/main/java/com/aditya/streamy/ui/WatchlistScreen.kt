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
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Devices
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import coil.compose.AsyncImage
import com.aditya.streamy.data.FavoriteItem
import com.aditya.streamy.data.SharedWatchlistItem
import com.aditya.streamy.data.StreamingService
import com.aditya.streamy.data.StreamyRelay
import com.aditya.streamy.data.StreamyWorkspace
import com.aditya.streamy.data.WatchlistSort
import com.aditya.streamy.data.WatchlistStatus
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WatchlistScreen(
    workspace: StreamyWorkspace,
    onGoHome: () -> Unit,
    onGoSearch: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    val favorites by workspace.favorites.collectAsState()
    val sharedLists by workspace.sharedWatchlists.collectAsState()
    val selectedSharedId by workspace.selectedSharedId.collectAsState()
    val sharedItemsMap by workspace.sharedItems.collectAsState()
    val sharedBanner by workspace.sharedBanner.collectAsState()
    val user by workspace.account.user.collectAsState()
    val devices by workspace.devices.collectAsState()
    val otherDevices = devices.filter { it.deviceId != workspace.thisDeviceId }

    var query by remember { mutableStateOf("") }
    var status by remember { mutableStateOf(WatchlistStatus.ALL) }
    var sort by remember { mutableStateOf(WatchlistSort.RECENT) }
    var switcherOpen by remember { mutableStateOf(false) }
    var showNewList by remember { mutableStateOf(false) }
    var showJoinList by remember { mutableStateOf(false) }
    var showAddLink by remember { mutableStateOf(false) }
    var playOnTarget by remember { mutableStateOf<Pair<String, String>?>(null) }

    val activeShared = sharedLists.firstOrNull { it.id == selectedSharedId }

    LaunchedEffect(user?.id) {
        workspace.refreshSharedWatchlists()
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.clickable { switcherOpen = true },
                    ) {
                        Text(activeShared?.name ?: "Watchlist", fontWeight = FontWeight.Bold)
                        if (user != null || sharedLists.isNotEmpty()) {
                            Icon(Icons.Default.ArrowDropDown, contentDescription = "Switch list")
                        }
                        DropdownMenu(expanded = switcherOpen, onDismissRequest = { switcherOpen = false }) {
                            DropdownMenuItem(
                                text = { Text("Personal (${favorites.count { !it.isWatched }})") },
                                onClick = {
                                    workspace.selectSharedWatchlist(null)
                                    switcherOpen = false
                                },
                            )
                            sharedLists.forEach { list ->
                                DropdownMenuItem(
                                    text = { Text("${list.name} (${list.toWatchCount})") },
                                    onClick = {
                                        workspace.selectSharedWatchlist(list.id)
                                        switcherOpen = false
                                    },
                                )
                            }
                            if (user != null) {
                                DropdownMenuItem(
                                    text = { Text("+ New Shared Watchlist") },
                                    onClick = { switcherOpen = false; showNewList = true },
                                )
                                DropdownMenuItem(
                                    text = { Text("Join with 6-char Code") },
                                    onClick = { switcherOpen = false; showJoinList = true },
                                )
                            }
                        }
                    }
                },
                actions = {
                    if (activeShared != null) {
                        IconButton(onClick = { showAddLink = true }) {
                            Icon(Icons.Default.Add, contentDescription = "Add Link")
                        }
                        IconButton(onClick = {
                            shareUrl(context, activeShared.name, "${StreamyRelay.WEB_URL}/list/${activeShared.code}")
                        }) {
                            Icon(Icons.Default.Share, contentDescription = "Share List")
                        }
                    }
                },
            )
        },
    ) { padding ->
        Column(modifier = Modifier.fillMaxSize().padding(padding)) {
            if (!sharedBanner.isNullOrBlank()) {
                Surface(color = MaterialTheme.colorScheme.primaryContainer, modifier = Modifier.fillMaxWidth()) {
                    Text(
                        text = sharedBanner.orEmpty(),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onPrimaryContainer,
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                    )
                }
            }

            OutlinedTextField(
                value = query,
                onValueChange = { query = it },
                placeholder = { Text(if (activeShared == null) "Search Watchlist" else "Filter List") },
                singleLine = true,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 6.dp),
            )

            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 4.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                WatchlistStatus.entries.forEach { st ->
                    FilterChip(
                        selected = status == st,
                        onClick = { status = st },
                        label = { Text(st.label) },
                    )
                }
            }

            if (activeShared != null) {
                val rawItems = sharedItemsMap[activeShared.id].orEmpty()
                val filtered = rawItems.filter { item ->
                    val statusOk = when (status) {
                        WatchlistStatus.ALL -> true
                        WatchlistStatus.UNWATCHED -> !item.isWatched
                        WatchlistStatus.WATCHED -> item.isWatched
                    }
                    val q = query.trim().lowercase()
                    statusOk && (q.isEmpty() || item.title.lowercase().contains(q) || item.addedByName.lowercase().contains(q))
                }
                Text(
                    text = "${activeShared.toWatchCount} to watch · ${activeShared.watchedCount} watched · Code ${activeShared.code}",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                )
                if (filtered.isEmpty()) {
                    Box(modifier = Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
                        NoticeCard(
                            title = "No videos here yet",
                            body = "Tap + to add a link or share code ${activeShared.code} so others can add videos too.",
                        )
                    }
                } else {
                    LazyColumn(
                        contentPadding = PaddingValues(16.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        items(filtered, key = { it.id }) { item ->
                            SharedWatchlistRow(
                                item = item,
                                hasOtherDevices = otherDevices.isNotEmpty(),
                                onOpen = {
                                    workspace.recordOpened(item.resolvedService, item.mediaUrl, item.title, item.artworkUrl)
                                    openExternalUrl(context, item.mediaUrl)
                                },
                                onToggleWatched = {
                                    scope.launch { workspace.setSharedItemWatched(activeShared.id, item.id, !item.isWatched) }
                                },
                                onPlayOn = { playOnTarget = item.title to item.mediaUrl },
                                onShare = { shareUrl(context, item.title, item.mediaUrl) },
                                onRemove = {
                                    scope.launch { workspace.removeSharedItem(activeShared.id, item.id) }
                                },
                            )
                        }
                    }
                }
            } else {
                val q = query.trim().lowercase()
                val filtered = favorites
                    .filter { item ->
                        val statusOk = when (status) {
                            WatchlistStatus.ALL -> true
                            WatchlistStatus.UNWATCHED -> !item.isWatched
                            WatchlistStatus.WATCHED -> item.isWatched
                        }
                        statusOk && (q.isEmpty() || item.displayTitle.lowercase().contains(q) || item.resolvedService.displayName.lowercase().contains(q))
                    }
                    .let { list ->
                        when (sort) {
                            WatchlistSort.RECENT -> list.sortedByDescending { it.dateAdded }
                            WatchlistSort.TITLE -> list.sortedBy { it.displayTitle.lowercase() }
                            WatchlistSort.SOURCE -> list.sortedBy { it.resolvedService.displayName }
                        }
                    }

                if (favorites.isEmpty()) {
                    Box(modifier = Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
                        NoticeCard(
                            title = "Your Watchlist Is Empty",
                            body = "Save films and series from Home or Search, or share any YouTube link to Streamy.",
                            actionLabel = "Browse Home",
                            onAction = onGoHome,
                        )
                    }
                } else {
                    LazyColumn(
                        contentPadding = PaddingValues(16.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        items(filtered, key = { it.id }) { item ->
                            PersonalWatchlistRow(
                                item = item,
                                hasOtherDevices = otherDevices.isNotEmpty(),
                                onOpen = {
                                    workspace.recordOpened(item.resolvedService, item.url, item.displayTitle, item.artwork)
                                    openExternalUrl(context, item.url)
                                },
                                onToggleWatched = { workspace.setFavoriteWatched(item.id, !item.isWatched) },
                                onPlayOn = { playOnTarget = item.displayTitle to item.url },
                                onShare = { shareUrl(context, item.displayTitle, item.url) },
                                onRemove = { workspace.removeFavorite(item.id) },
                            )
                        }
                    }
                }
            }
        }
    }

    if (showNewList) {
        var name by remember { mutableStateOf("") }
        AlertDialog(
            onDismissRequest = { showNewList = false },
            title = { Text("New Shared Watchlist") },
            text = {
                OutlinedTextField(value = name, onValueChange = { name = it }, label = { Text("List name") }, singleLine = true)
            },
            confirmButton = {
                TextButton(onClick = {
                    showNewList = false
                    scope.launch { workspace.createSharedWatchlist(name) }
                }) { Text("Create") }
            },
            dismissButton = { TextButton(onClick = { showNewList = false }) { Text("Cancel") } },
        )
    }

    if (showJoinList) {
        var code by remember { mutableStateOf("") }
        AlertDialog(
            onDismissRequest = { showJoinList = false },
            title = { Text("Join Shared Watchlist") },
            text = {
                OutlinedTextField(value = code, onValueChange = { code = it }, label = { Text("6-character code or link") }, singleLine = true)
            },
            confirmButton = {
                TextButton(onClick = {
                    showJoinList = false
                    scope.launch { workspace.joinSharedWatchlist(code) }
                }) { Text("Join") }
            },
            dismissButton = { TextButton(onClick = { showJoinList = false }) { Text("Cancel") } },
        )
    }

    if (showAddLink && activeShared != null) {
        var urlDraft by remember { mutableStateOf("") }
        var titleDraft by remember { mutableStateOf("") }
        AlertDialog(
            onDismissRequest = { showAddLink = false },
            title = { Text("Add Link") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(value = urlDraft, onValueChange = { urlDraft = it }, label = { Text("Video URL") }, singleLine = true)
                    OutlinedTextField(value = titleDraft, onValueChange = { titleDraft = it }, label = { Text("Title (optional)") }, singleLine = true)
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    val raw = urlDraft.trim()
                    val normalized = if (raw.contains("://")) raw else "https://$raw"
                    val svc = StreamingService.fromUrl(normalized)
                    val title = titleDraft.trim().ifBlank { svc.displayName }
                    showAddLink = false
                    scope.launch { workspace.addSharedItem(activeShared.id, title, normalized, svc) }
                }) { Text("Add") }
            },
            dismissButton = { TextButton(onClick = { showAddLink = false }) { Text("Cancel") } },
        )
    }

    playOnTarget?.let { (title, url) ->
        PlayOnDeviceDialog(
            title = title,
            devices = otherDevices,
            onSelect = { device ->
                playOnTarget = null
                scope.launch { runCatching { workspace.sendPlayOn(title, url, device) } }
            },
            onDismiss = { playOnTarget = null },
        )
    }
}

@Composable
private fun PersonalWatchlistRow(
    item: FavoriteItem,
    hasOtherDevices: Boolean,
    onOpen: () -> Unit,
    onToggleWatched: () -> Unit,
    onPlayOn: () -> Unit,
    onShare: () -> Unit,
    onRemove: () -> Unit,
) {
    var menuOpen by remember { mutableStateOf(false) }
    WatchlistItemCard(
        title = item.displayTitle,
        subtitle = item.resolvedService.displayName + if (item.isWatched) " · Watched" else "",
        artworkUrl = item.artwork,
        service = item.resolvedService,
        watched = item.isWatched,
        menuOpen = menuOpen,
        onMenuOpenChange = { menuOpen = it },
        hasOtherDevices = hasOtherDevices,
        onOpen = onOpen,
        onToggleWatched = onToggleWatched,
        onPlayOn = onPlayOn,
        onShare = onShare,
        onRemove = onRemove,
    )
}

@Composable
private fun SharedWatchlistRow(
    item: SharedWatchlistItem,
    hasOtherDevices: Boolean,
    onOpen: () -> Unit,
    onToggleWatched: () -> Unit,
    onPlayOn: () -> Unit,
    onShare: () -> Unit,
    onRemove: () -> Unit,
) {
    var menuOpen by remember { mutableStateOf(false) }
    WatchlistItemCard(
        title = item.title,
        subtitle = "${item.resolvedService.displayName} · ${item.addedByName}",
        artworkUrl = item.artworkUrl,
        service = item.resolvedService,
        watched = item.isWatched,
        menuOpen = menuOpen,
        onMenuOpenChange = { menuOpen = it },
        hasOtherDevices = hasOtherDevices,
        onOpen = onOpen,
        onToggleWatched = onToggleWatched,
        onPlayOn = onPlayOn,
        onShare = onShare,
        onRemove = onRemove,
    )
}

@Composable
private fun WatchlistItemCard(
    title: String,
    subtitle: String,
    artworkUrl: String?,
    service: StreamingService,
    watched: Boolean,
    menuOpen: Boolean,
    onMenuOpenChange: (Boolean) -> Unit,
    hasOtherDevices: Boolean,
    onOpen: () -> Unit,
    onToggleWatched: () -> Unit,
    onPlayOn: () -> Unit,
    onShare: () -> Unit,
    onRemove: () -> Unit,
) {
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.55f),
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .clickable(onClick = onOpen),
    ) {
        Row(
            modifier = Modifier.padding(10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Box(
                modifier = Modifier
                    .width(104.dp)
                    .height(58.dp)
                    .clip(RoundedCornerShape(8.dp))
                    .background(service.accentColor.copy(alpha = 0.22f)),
                contentAlignment = Alignment.Center,
            ) {
                if (!artworkUrl.isNullOrBlank()) {
                    AsyncImage(model = artworkUrl, contentDescription = title, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
                } else {
                    ServiceBadge(service, size = 26.dp)
                }
                if (watched) {
                    Box(modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.35f)))
                }
            }
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(
                    text = title,
                    style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.SemiBold),
                    color = if (watched) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.onSurface,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                    ServiceBadge(service, size = 14.dp)
                    Text(subtitle, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            if (watched) {
                Icon(Icons.Default.CheckCircle, contentDescription = "Watched", tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(18.dp))
            }
            Box {
                IconButton(onClick = { onMenuOpenChange(true) }) {
                    Icon(Icons.Default.MoreVert, contentDescription = "Actions")
                }
                DropdownMenu(expanded = menuOpen, onDismissRequest = { onMenuOpenChange(false) }) {
                    DropdownMenuItem(
                        text = { Text(if (watched) "Mark as To Watch" else "Mark as Watched") },
                        onClick = { onMenuOpenChange(false); onToggleWatched() },
                    )
                    if (hasOtherDevices) {
                        DropdownMenuItem(
                            leadingIcon = { Icon(Icons.Default.Devices, contentDescription = null) },
                            text = { Text("Play On Another Device") },
                            onClick = { onMenuOpenChange(false); onPlayOn() },
                        )
                    }
                    DropdownMenuItem(
                        leadingIcon = { Icon(Icons.Default.Share, contentDescription = null) },
                        text = { Text("Share Link") },
                        onClick = { onMenuOpenChange(false); onShare() },
                    )
                    DropdownMenuItem(
                        leadingIcon = { Icon(Icons.Default.Delete, contentDescription = null) },
                        text = { Text("Remove") },
                        onClick = { onMenuOpenChange(false); onRemove() },
                    )
                }
            }
        }
    }
}
