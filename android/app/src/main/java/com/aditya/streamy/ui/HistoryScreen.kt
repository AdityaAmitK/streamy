package com.aditya.streamy.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.BookmarkAdd
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Devices
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import coil.compose.AsyncImage
import com.aditya.streamy.data.PlaybackItem
import com.aditya.streamy.data.StreamyWorkspace
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HistoryScreen(workspace: StreamyWorkspace) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val history by workspace.history.collectAsState()
    val devices by workspace.devices.collectAsState()
    val otherDevices = devices.filter { it.deviceId != workspace.thisDeviceId }

    var query by remember { mutableStateOf("") }
    var playOnTarget by remember { mutableStateOf<Pair<String, String>?>(null) }

    val term = query.trim().lowercase()
    val matches = if (term.isEmpty()) history else history.filter {
        it.displayTitle.lowercase().contains(term) || it.resolvedService.displayName.lowercase().contains(term)
    }
    val continuing = matches.filter { it.isInProgress }
    val rest = matches.filterNot { it.isInProgress }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("History", fontWeight = FontWeight.Bold) },
                actions = {
                    IconButton(onClick = { scope.launch { workspace.syncNow() } }) {
                        Icon(Icons.Default.Refresh, contentDescription = "Sync")
                    }
                },
            )
        },
    ) { padding ->
        Column(modifier = Modifier.fillMaxSize().padding(padding)) {
            if (history.isNotEmpty()) {
                OutlinedTextField(
                    value = query,
                    onValueChange = { query = it },
                    placeholder = { Text("Search History") },
                    singleLine = true,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 6.dp),
                )
            }

            if (history.isEmpty()) {
                Box(modifier = Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
                    NoticeCard(
                        title = "Nothing Played Yet",
                        body = "Titles you play on your Mac, Windows PC, or open from Streamy appear here.",
                    )
                }
            } else {
                LazyColumn(
                    contentPadding = PaddingValues(vertical = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    if (continuing.isNotEmpty()) {
                        item { SectionHeader("Continue Watching") }
                        items(continuing, key = { it.id }) { item ->
                            HistoryRow(
                                item = item,
                                hasOtherDevices = otherDevices.isNotEmpty(),
                                onOpen = { openExternalUrl(context, item.url) },
                                onSave = { workspace.addFavorite(item.displayTitle, item.resolvedService, item.url, item.artwork) },
                                onPlayOn = { playOnTarget = item.displayTitle to item.url },
                                onShare = { shareUrl(context, item.displayTitle, item.url) },
                                onRemove = { workspace.removeHistory(item) },
                            )
                        }
                    }
                    if (rest.isNotEmpty()) {
                        item { SectionHeader(if (continuing.isEmpty()) "Recently Played" else "Earlier") }
                        items(rest, key = { it.id }) { item ->
                            HistoryRow(
                                item = item,
                                hasOtherDevices = otherDevices.isNotEmpty(),
                                onOpen = { openExternalUrl(context, item.url) },
                                onSave = { workspace.addFavorite(item.displayTitle, item.resolvedService, item.url, item.artwork) },
                                onPlayOn = { playOnTarget = item.displayTitle to item.url },
                                onShare = { shareUrl(context, item.displayTitle, item.url) },
                                onRemove = { workspace.removeHistory(item) },
                            )
                        }
                    }
                }
            }
        }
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
private fun HistoryRow(
    item: PlaybackItem,
    hasOtherDevices: Boolean,
    onOpen: () -> Unit,
    onSave: () -> Unit,
    onPlayOn: () -> Unit,
    onShare: () -> Unit,
    onRemove: () -> Unit,
) {
    var menuOpen by remember { mutableStateOf(false) }
    val statusText = buildList {
        add(item.resolvedService.displayName)
        if (item.completed) add("Watched")
        else if (item.isInProgress && item.hasPlausibleDuration) add(item.remainingMinutes)
    }.joinToString(" · ")

    Surface(
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.55f),
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp)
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
                    .background(item.resolvedService.accentColor.copy(alpha = 0.22f)),
                contentAlignment = Alignment.Center,
            ) {
                if (!item.artwork.isNullOrBlank()) {
                    AsyncImage(model = item.artwork, contentDescription = item.displayTitle, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
                } else {
                    ServiceBadge(item.resolvedService, size = 26.dp)
                }
                if (item.isInProgress && item.hasPlausibleDuration) {
                    LinearProgressIndicator(
                        progress = { item.progress },
                        modifier = Modifier
                            .align(Alignment.BottomCenter)
                            .fillMaxWidth()
                            .padding(horizontal = 6.dp, vertical = 4.dp)
                            .height(3.dp),
                    )
                }
            }
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(item.displayTitle, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.SemiBold), maxLines = 2, overflow = TextOverflow.Ellipsis)
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                    ServiceBadge(item.resolvedService, size = 14.dp)
                    Text(statusText, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            Box {
                IconButton(onClick = { menuOpen = true }) {
                    Icon(Icons.Default.MoreVert, contentDescription = "Actions")
                }
                DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                    DropdownMenuItem(
                        leadingIcon = { Icon(Icons.Default.BookmarkAdd, contentDescription = null) },
                        text = { Text("Save to Watchlist") },
                        onClick = { menuOpen = false; onSave() },
                    )
                    if (hasOtherDevices) {
                        DropdownMenuItem(
                            leadingIcon = { Icon(Icons.Default.Devices, contentDescription = null) },
                            text = { Text("Play On Another Device") },
                            onClick = { menuOpen = false; onPlayOn() },
                        )
                    }
                    DropdownMenuItem(
                        leadingIcon = { Icon(Icons.Default.Share, contentDescription = null) },
                        text = { Text("Share Link") },
                        onClick = { menuOpen = false; onShare() },
                    )
                    DropdownMenuItem(
                        leadingIcon = { Icon(Icons.Default.Delete, contentDescription = null) },
                        text = { Text("Remove from History") },
                        onClick = { menuOpen = false; onRemove() },
                    )
                }
            }
        }
    }
}
