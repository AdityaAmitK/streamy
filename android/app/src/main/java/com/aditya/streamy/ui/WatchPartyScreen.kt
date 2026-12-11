package com.aditya.streamy.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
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
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ExitToApp
import androidx.compose.material.icons.automirrored.filled.OpenInNew
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Forward10
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Replay10
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.SkipNext
import androidx.compose.material.icons.filled.Tv
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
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
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import com.aditya.streamy.data.StreamingService
import com.aditya.streamy.data.StreamyWorkspace
import com.aditya.streamy.data.WatchPartyMessage
import com.aditya.streamy.data.WatchPartyRoom
import com.aditya.streamy.data.WatchPartySavedRoom
import com.aditya.streamy.data.YouTubePartyURL
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private val QUICK_REACTIONS = listOf("🔥", "😂", "😮", "👏", "❤️", "💀")

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WatchPartyScreen(workspace: StreamyWorkspace) {
    val store = workspace.watchParty
    val user by workspace.account.user.collectAsState()
    val party by store.party.collectAsState()
    val members by store.members.collectAsState()
    val queue by store.queue.collectAsState()
    val messages by store.messages.collectAsState()
    val savedRooms by store.savedRooms.collectAsState()
    val isBusy by store.isBusy.collectAsState()
    val error by store.error.collectAsState()

    val scope = rememberCoroutineScope()
    val context = LocalContext.current

    var showCreateDialog by remember { mutableStateOf(false) }
    var showMembersDialog by remember { mutableStateOf(false) }
    var showAddQueueDialog by remember { mutableStateOf(false) }

    LaunchedEffect(user?.id) {
        if (user != null) {
            store.refreshSavedRooms()
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Text(
                        party?.displayName ?: "Watch Party",
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                },
                actions = {
                    if (party != null) {
                        TextButton(onClick = { showMembersDialog = true }) {
                            Icon(Icons.Default.Groups, contentDescription = "Members", modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("${members.size.coerceAtLeast(1)}")
                        }
                    } else if (user != null) {
                        IconButton(onClick = { showCreateDialog = true }) {
                            Icon(Icons.Default.Add, contentDescription = "New Room")
                        }
                    }
                },
            )
        }
    ) { padding ->
        Box(modifier = Modifier.fillMaxSize().padding(padding)) {
            when {
                user == null -> SignedOutPartyState()
                party != null -> ActivePartyView(
                    party = party!!,
                    queue = queue,
                    messages = messages,
                    error = error,
                    currentUserId = user?.id,
                    workspace = workspace,
                    onAddQueue = { showAddQueueDialog = true },
                    onCopyCode = { code ->
                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                        cm.setPrimaryClip(ClipData.newPlainText("Party Code", code))
                    },
                    onShareInvite = {
                        store.inviteUrl()?.let { url ->
                            shareUrl(context, "Join ${party!!.displayName} on Streamy", url)
                        }
                    },
                )
                else -> PartyLobbyView(
                    savedRooms = savedRooms,
                    isBusy = isBusy,
                    error = error,
                    onJoin = { code -> scope.launch { store.joinParty(code) } },
                    onCreate = { showCreateDialog = true },
                    onRefresh = { scope.launch { store.refreshSavedRooms() } },
                    onForgetOrDelete = { room ->
                        scope.launch {
                            if (room.isCreator) store.deleteRoom(room.code) else store.forgetRoom(room.code)
                        }
                    },
                )
            }
        }
    }

    if (showCreateDialog) {
        CreatePartyDialog(
            workspace = workspace,
            onDismiss = { showCreateDialog = false },
            onCreate = { name, url, title, allowEveryone ->
                showCreateDialog = false
                scope.launch {
                    val trimmedUrl = url.trim().takeIf { it.isNotEmpty() }
                    val svc = trimmedUrl?.let { StreamingService.fromUrl(it) }
                    store.createParty(
                        name = name,
                        title = title.ifBlank { svc?.displayName.orEmpty() },
                        mediaUrl = trimmedUrl,
                        service = svc,
                        allowParticipantControl = allowEveryone,
                    )
                }
            },
        )
    }

    if (showMembersDialog && party != null) {
        PartyMembersDialog(
            party = party!!,
            members = members,
            canManage = store.isHost || store.isRoomCreator,
            onDismiss = { showMembersDialog = false },
            onRename = { newName -> scope.launch { store.renameRoom(newName) } },
            onLeave = {
                showMembersDialog = false
                scope.launch { store.leaveParty() }
            },
            onEnd = {
                showMembersDialog = false
                scope.launch { store.endParty() }
            },
        )
    }

    if (showAddQueueDialog && party != null) {
        AddQueueDialog(
            workspace = workspace,
            onDismiss = { showAddQueueDialog = false },
            onAdd = { title, url, svc, poster, playNow ->
                showAddQueueDialog = false
                scope.launch {
                    store.addToQueue(
                        title = title,
                        mediaUrl = url,
                        service = svc,
                        posterUrl = poster,
                        playNow = playNow,
                    )
                }
            },
        )
    }
}

@Composable
private fun SignedOutPartyState() {
    Column(
        modifier = Modifier.fillMaxSize().padding(32.dp),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Icon(Icons.Default.Groups, contentDescription = null, modifier = Modifier.size(56.dp), tint = MaterialTheme.colorScheme.primary)
        Spacer(Modifier.height(12.dp))
        Text("Sign in for Watch Party", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
        Spacer(Modifier.height(6.dp))
        Text(
            "Watch YouTube together in sync or use your phone as a live remote, chat, and queue companion for desktop Watch Parties.",
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun PartyLobbyView(
    savedRooms: List<WatchPartySavedRoom>,
    isBusy: Boolean,
    error: String?,
    onJoin: (String) -> Unit,
    onCreate: () -> Unit,
    onRefresh: () -> Unit,
    onForgetOrDelete: (WatchPartySavedRoom) -> Unit,
) {
    var codeInput by remember { mutableStateOf("") }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        if (!error.isNullOrBlank()) {
            item { NoticeCard(title = "Watch Party", body = error) }
        }

        item {
            Surface(
                shape = RoundedCornerShape(16.dp),
                tonalElevation = 2.dp,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text("Join a Room", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold)
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        OutlinedTextField(
                            value = codeInput,
                            onValueChange = { next ->
                                codeInput = next.uppercase().filter { it.isLetterOrDigit() }.take(6)
                            },
                            placeholder = { Text("6-letter code") },
                            singleLine = true,
                            textStyle = MaterialTheme.typography.bodyLarge.copy(
                                fontFamily = FontFamily.Monospace,
                                fontWeight = FontWeight.SemiBold,
                            ),
                            keyboardOptions = KeyboardOptions(
                                capitalization = KeyboardCapitalization.Characters,
                                imeAction = ImeAction.Go,
                            ),
                            keyboardActions = KeyboardActions(onGo = { if (codeInput.length == 6) onJoin(codeInput) }),
                            modifier = Modifier.weight(1f),
                        )
                        Button(
                            onClick = { onJoin(codeInput) },
                            enabled = codeInput.length == 6 && !isBusy,
                        ) {
                            if (isBusy) CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                            else Text("Join")
                        }
                    }
                }
            }
        }

        item {
            Surface(
                shape = RoundedCornerShape(16.dp),
                tonalElevation = 2.dp,
                modifier = Modifier.fillMaxWidth().clickable(onClick = onCreate),
            ) {
                Row(
                    modifier = Modifier.padding(14.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Box(
                        modifier = Modifier
                            .size(44.dp)
                            .clip(RoundedCornerShape(12.dp))
                            .background(MaterialTheme.colorScheme.primary),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(Icons.Default.Tv, contentDescription = null, tint = MaterialTheme.colorScheme.onPrimary)
                    }
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Start a Watch Party", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold)
                        Text(
                            "Watch YouTube in sync or queue up shows with friends",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
            }
        }

        item {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text("Your Rooms", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold)
                IconButton(onClick = onRefresh) {
                    Icon(Icons.Default.Refresh, contentDescription = "Refresh rooms", modifier = Modifier.size(20.dp))
                }
            }
        }

        if (savedRooms.isEmpty()) {
            item {
                Text(
                    "Rooms you create or join appear here so you can jump back in anytime.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        } else {
            items(savedRooms, key = { it.id }) { room ->
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    tonalElevation = 1.dp,
                    modifier = Modifier.fillMaxWidth().clickable { onJoin(room.code) },
                ) {
                    Row(
                        modifier = Modifier.padding(12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        val svc = room.resolvedService
                        if (svc != null) {
                            ServiceBadge(service = svc, size = 38.dp)
                        } else {
                            Box(
                                modifier = Modifier
                                    .size(38.dp)
                                    .clip(RoundedCornerShape(10.dp))
                                    .background(MaterialTheme.colorScheme.primaryContainer),
                                contentAlignment = Alignment.Center,
                            ) {
                                Icon(Icons.Default.Groups, contentDescription = null, tint = MaterialTheme.colorScheme.onPrimaryContainer)
                            }
                        }
                        Column(modifier = Modifier.weight(1f)) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                Text(room.displayName, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                if (room.memberCount > 0) {
                                    Box(modifier = Modifier.size(7.dp).clip(CircleShape).background(Color(0xFF22C55E)))
                                }
                            }
                            Text(
                                "${room.code} • ${room.memberCount} live" + if (room.queueCount > 0) " • ${room.queueCount} queued" else "",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        IconButton(onClick = { onForgetOrDelete(room) }) {
                            Icon(Icons.Default.Delete, contentDescription = "Remove room", modifier = Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ActivePartyView(
    party: WatchPartyRoom,
    queue: List<com.aditya.streamy.data.WatchPartyQueueItem>,
    messages: List<WatchPartyMessage>,
    error: String?,
    currentUserId: String?,
    workspace: StreamyWorkspace,
    onAddQueue: () -> Unit,
    onCopyCode: (String) -> Unit,
    onShareInvite: () -> Unit,
) {
    val store = workspace.watchParty
    val scope = rememberCoroutineScope()
    val context = LocalContext.current

    var selectedTab by remember { mutableStateOf(0) } // 0 = Chat, 1 = Queue
    var chatDraft by remember { mutableStateOf("") }
    var copied by remember { mutableStateOf(false) }
    var floatingEmoji by remember { mutableStateOf<String?>(null) }
    var lastReactionId by remember { mutableStateOf<String?>(null) }
    var nowMs by remember { mutableLongStateOf(System.currentTimeMillis()) }

    LaunchedEffect(party.isPlaying, party.updatedAt) {
        while (true) {
            nowMs = System.currentTimeMillis()
            delay(1000)
        }
    }

    LaunchedEffect(messages.lastOrNull()?.id) {
        val last = messages.lastOrNull() ?: return@LaunchedEffect
        if (last.isReaction && last.id != lastReactionId) {
            lastReactionId = last.id
            floatingEmoji = last.body
            delay(1400)
            if (floatingEmoji == last.body) floatingEmoji = null
        }
    }

    val ytVideoId = remember(party.mediaUrl) { YouTubePartyURL.videoId(party.mediaUrl) }

    Column(modifier = Modifier.fillMaxSize()) {
        if (!error.isNullOrBlank()) {
            NoticeCard(title = "Sync", body = error, modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp))
        }

        // Media stage
        Box(modifier = Modifier.fillMaxWidth()) {
            if (ytVideoId != null) {
                YouTubePartyPlayer(videoId = ytVideoId, store = store)
            } else {
                CompanionNowPlayingCard(
                    party = party,
                    positionSec = store.expectedPositionSec(nowMs),
                    onOpenExternal = { url -> openExternalUrl(context, url) },
                )
            }

            androidx.compose.animation.AnimatedVisibility(
                visible = floatingEmoji != null,
                enter = fadeIn(),
                exit = fadeOut(),
                modifier = Modifier.align(Alignment.Center),
            ) {
                Text(floatingEmoji.orEmpty(), fontSize = 44.sp)
            }
        }

        // Controls + Code + Reactions bar
        Surface(tonalElevation = 3.dp, modifier = Modifier.fillMaxWidth()) {
            Column(
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Surface(
                        shape = RoundedCornerShape(999.dp),
                        color = MaterialTheme.colorScheme.surfaceVariant,
                        modifier = Modifier.clickable {
                            onCopyCode(party.code)
                            copied = true
                            scope.launch { delay(1500); copied = false }
                        },
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Icon(Icons.Default.ContentCopy, contentDescription = null, modifier = Modifier.size(13.dp))
                            Text(
                                if (copied) "Copied" else party.code,
                                style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                                fontWeight = FontWeight.Bold,
                            )
                        }
                    }

                    Surface(
                        shape = RoundedCornerShape(999.dp),
                        color = MaterialTheme.colorScheme.surfaceVariant,
                        modifier = Modifier.clickable(onClick = onShareInvite),
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Icon(Icons.Default.Share, contentDescription = null, modifier = Modifier.size(13.dp))
                            Text("Invite", style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold)
                        }
                    }

                    Spacer(Modifier.weight(1f))

                    if (party.hasMedia && store.canControlPlayback) {
                        FilledTonalIconButton(
                            onClick = {
                                val target = (store.expectedPositionSec() - 10.0).coerceAtLeast(0.0)
                                scope.launch { store.syncPlayback(party.isPlaying, target, party.playbackRate) }
                            },
                            modifier = Modifier.size(34.dp),
                        ) {
                            Icon(Icons.Default.Replay10, contentDescription = "Rewind 10s", modifier = Modifier.size(18.dp))
                        }

                        FilledTonalIconButton(
                            onClick = {
                                val target = store.expectedPositionSec()
                                scope.launch { store.syncPlayback(!party.isPlaying, target, party.playbackRate) }
                            },
                            modifier = Modifier.size(36.dp),
                        ) {
                            Icon(
                                if (party.isPlaying) Icons.Default.Pause else Icons.Default.PlayArrow,
                                contentDescription = if (party.isPlaying) "Pause" else "Play",
                                modifier = Modifier.size(20.dp),
                            )
                        }

                        FilledTonalIconButton(
                            onClick = {
                                val target = store.expectedPositionSec() + 10.0
                                scope.launch { store.syncPlayback(party.isPlaying, target, party.playbackRate) }
                            },
                            modifier = Modifier.size(34.dp),
                        ) {
                            Icon(Icons.Default.Forward10, contentDescription = "Forward 10s", modifier = Modifier.size(18.dp))
                        }

                        if (store.hasNextInQueue) {
                            FilledTonalIconButton(
                                onClick = { scope.launch { store.advanceQueue(party.currentQueueItemId) } },
                                modifier = Modifier.size(34.dp),
                            ) {
                                Icon(Icons.Default.SkipNext, contentDescription = "Next in Queue", modifier = Modifier.size(18.dp))
                            }
                        }
                    }
                }

                // Quick reaction strip
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    QUICK_REACTIONS.forEach { emoji ->
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.7f),
                            modifier = Modifier
                                .weight(1f)
                                .clickable { scope.launch { store.sendMessage(emoji, kind = "reaction") } },
                        ) {
                            Text(
                                emoji,
                                fontSize = 18.sp,
                                textAlign = TextAlign.Center,
                                modifier = Modifier.padding(vertical = 5.dp),
                            )
                        }
                    }
                }
            }
        }

        // Chat / Queue segmented toggle
        SingleChoiceSegmentedButtonRow(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp),
        ) {
            SegmentedButton(
                selected = selectedTab == 0,
                onClick = { selectedTab = 0 },
                shape = SegmentedButtonDefaults.itemShape(0, 2),
            ) { Text("Chat") }
            SegmentedButton(
                selected = selectedTab == 1,
                onClick = { selectedTab = 1 },
                shape = SegmentedButtonDefaults.itemShape(1, 2),
            ) { Text("Queue (${queue.size})") }
        }

        if (selectedTab == 0) {
            val listState = rememberLazyListState()
            LaunchedEffect(messages.size) {
                if (messages.isNotEmpty()) listState.animateScrollToItem(messages.lastIndex)
            }

            LazyColumn(
                state = listState,
                modifier = Modifier.weight(1f).fillMaxWidth(),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (messages.isEmpty()) {
                    item {
                        Text(
                            "Say hi or send a reaction to the room.",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            textAlign = TextAlign.Center,
                            modifier = Modifier.fillMaxWidth().padding(top = 24.dp),
                        )
                    }
                } else {
                    items(messages, key = { it.id }) { msg ->
                        ChatMessageRow(msg = msg, isMe = msg.subject == currentUserId)
                    }
                }
            }

            HorizontalDivider()
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                OutlinedTextField(
                    value = chatDraft,
                    onValueChange = { chatDraft = it },
                    placeholder = { Text("Message the party…") },
                    singleLine = true,
                    shape = RoundedCornerShape(999.dp),
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                    keyboardActions = KeyboardActions(onSend = {
                        val text = chatDraft.trim()
                        if (text.isNotEmpty()) {
                            chatDraft = ""
                            scope.launch { store.sendMessage(text, kind = "chat") }
                        }
                    }),
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    enabled = chatDraft.isNotBlank(),
                    onClick = {
                        val text = chatDraft.trim()
                        if (text.isNotEmpty()) {
                            chatDraft = ""
                            scope.launch { store.sendMessage(text, kind = "chat") }
                        }
                    },
                ) {
                    Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
                }
            }
        } else {
            // Queue tab
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(
                    "${queue.size} ${if (queue.size == 1) "item" else "items"}",
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Button(onClick = onAddQueue, contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp)) {
                    Icon(Icons.Default.Add, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(4.dp))
                    Text("Add Video")
                }
            }

            if (queue.isEmpty()) {
                Box(modifier = Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                    Text(
                        "Queue is empty. Add a YouTube link or pick from your Watchlist.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        textAlign = TextAlign.Center,
                        modifier = Modifier.padding(24.dp),
                    )
                }
            } else {
                LazyColumn(
                    modifier = Modifier.weight(1f).fillMaxWidth(),
                    contentPadding = PaddingValues(12.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    itemsIndexed(queue, key = { _, item -> item.id }) { idx, item ->
                        val isCurrent = item.id == party.currentQueueItemId
                        Surface(
                            shape = RoundedCornerShape(12.dp),
                            tonalElevation = if (isCurrent) 4.dp else 1.dp,
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Row(
                                modifier = Modifier.padding(10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(10.dp),
                            ) {
                                item.resolvedService?.let { ServiceBadge(service = it, size = 32.dp) }
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(
                                        (if (isCurrent) "▶ " else "") + item.title,
                                        style = MaterialTheme.typography.bodyMedium,
                                        fontWeight = if (isCurrent) FontWeight.Bold else FontWeight.Normal,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    Text(
                                        "Added by ${item.addedByName}",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    )
                                }
                                if (!isCurrent) {
                                    IconButton(onClick = { scope.launch { store.playQueueItem(item.id) } }, modifier = Modifier.size(32.dp)) {
                                        Icon(Icons.Default.PlayArrow, contentDescription = "Play now", modifier = Modifier.size(20.dp))
                                    }
                                }
                                if (idx > 0) {
                                    IconButton(onClick = { scope.launch { store.moveQueueItem(item.id, -1) } }, modifier = Modifier.size(28.dp)) {
                                        Icon(Icons.Default.ArrowUpward, contentDescription = "Move up", modifier = Modifier.size(16.dp))
                                    }
                                }
                                if (idx + 1 < queue.size) {
                                    IconButton(onClick = { scope.launch { store.moveQueueItem(item.id, 1) } }, modifier = Modifier.size(28.dp)) {
                                        Icon(Icons.Default.ArrowDownward, contentDescription = "Move down", modifier = Modifier.size(16.dp))
                                    }
                                }
                                IconButton(onClick = { scope.launch { store.removeFromQueue(item.id) } }, modifier = Modifier.size(28.dp)) {
                                    Icon(Icons.Default.Delete, contentDescription = "Remove", modifier = Modifier.size(16.dp))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun CompanionNowPlayingCard(
    party: WatchPartyRoom,
    positionSec: Double,
    onOpenExternal: (String) -> Unit,
) {
    Surface(tonalElevation = 2.dp, modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier.padding(14.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            if (!party.posterUrl.isNullOrBlank()) {
                AsyncImage(
                    model = party.posterUrl,
                    contentDescription = party.title,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.size(width = 56.dp, height = 80.dp).clip(RoundedCornerShape(10.dp)),
                )
            } else if (party.resolvedService != null) {
                ServiceBadge(service = party.resolvedService!!, size = 48.dp)
            } else {
                Box(
                    modifier = Modifier.size(52.dp).clip(RoundedCornerShape(12.dp)).background(MaterialTheme.colorScheme.primaryContainer),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(Icons.Default.Tv, contentDescription = null, tint = MaterialTheme.colorScheme.onPrimaryContainer)
                }
            }

            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(
                    if (party.hasMedia) party.title.ifBlank { "Now Playing" } else "Queue is empty",
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.Bold,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                if (party.hasMedia) {
                    val statusText = (if (party.isPlaying) "Playing" else "Paused") +
                        " • ${formatDuration(positionSec)}" +
                        (party.resolvedService?.let { " • ${it.displayName}" } ?: "")
                    Text(statusText, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text(
                        "Companion mode — control playback or open in app",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                } else {
                    Text(
                        "Add a YouTube link to watch in sync here, or open a show on desktop.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }

            if (party.hasMedia) {
                IconButton(onClick = { onOpenExternal(party.mediaUrl) }) {
                    Icon(Icons.AutoMirrored.Filled.OpenInNew, contentDescription = "Open in app")
                }
            }
        }
    }
}

@Composable
private fun ChatMessageRow(msg: WatchPartyMessage, isMe: Boolean) {
    when {
        msg.isSystem -> {
            Text(
                msg.body,
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth().padding(vertical = 2.dp),
            )
        }
        msg.isReaction -> {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(msg.displayName, style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Text(msg.body, fontSize = 20.sp)
            }
        }
        else -> {
            Column(
                modifier = Modifier.fillMaxWidth(),
                horizontalAlignment = if (isMe) Alignment.End else Alignment.Start,
            ) {
                Text(msg.displayName, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.height(2.dp))
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    color = if (isMe) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surfaceVariant,
                ) {
                    Text(
                        msg.body,
                        style = MaterialTheme.typography.bodyMedium,
                        color = if (isMe) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun CreatePartyDialog(
    workspace: StreamyWorkspace,
    onDismiss: () -> Unit,
    onCreate: (name: String, url: String, title: String, allowEveryone: Boolean) -> Unit,
) {
    val favorites by workspace.favorites.collectAsState()
    var roomName by remember { mutableStateOf("") }
    var urlInput by remember { mutableStateOf("") }
    var titleInput by remember { mutableStateOf("") }
    var allowEveryone by remember { mutableStateOf(true) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("New Watch Party") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                OutlinedTextField(
                    value = roomName,
                    onValueChange = { roomName = it },
                    label = { Text("Room name (optional)") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = urlInput,
                    onValueChange = { urlInput = it },
                    label = { Text("YouTube or streaming URL (optional)") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                if (urlInput.isNotBlank()) {
                    OutlinedTextField(
                        value = titleInput,
                        onValueChange = { titleInput = it },
                        label = { Text("Title (optional)") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text("Everyone can control", style = MaterialTheme.typography.bodyMedium)
                    Switch(checked = allowEveryone, onCheckedChange = { allowEveryone = it })
                }
                val ytFavs = favorites.filter { it.resolvedService == StreamingService.YOUTUBE }.take(3)
                if (ytFavs.isNotEmpty()) {
                    Text("Quick pick from Watchlist:", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    ytFavs.forEach { fav ->
                        OutlinedButton(
                            onClick = {
                                urlInput = fav.url
                                titleInput = fav.title
                            },
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Text(fav.title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(onClick = { onCreate(roomName, urlInput, titleInput, allowEveryone) }) {
                Text("Create")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        },
    )
}

@Composable
private fun PartyMembersDialog(
    party: WatchPartyRoom,
    members: List<com.aditya.streamy.data.WatchPartyMember>,
    canManage: Boolean,
    onDismiss: () -> Unit,
    onRename: (String) -> Unit,
    onLeave: () -> Unit,
    onEnd: () -> Unit,
) {
    var renameDraft by remember(party.displayName) { mutableStateOf(party.displayName) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Room Info (${members.size})") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                members.forEach { m ->
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Column {
                            Text(
                                m.displayName + if (m.isHost) " (Host)" else "",
                                style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.Medium,
                            )
                            Text(
                                m.platform.uppercase(),
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                }

                if (canManage) {
                    HorizontalDivider()
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        OutlinedTextField(
                            value = renameDraft,
                            onValueChange = { renameDraft = it },
                            label = { Text("Room name") },
                            singleLine = true,
                            modifier = Modifier.weight(1f),
                        )
                        TextButton(onClick = { onRename(renameDraft) }) { Text("Save") }
                    }
                }

                HorizontalDivider()
                OutlinedButton(onClick = onLeave, modifier = Modifier.fillMaxWidth()) {
                    Icon(Icons.AutoMirrored.Filled.ExitToApp, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("Leave Room")
                }
                if (canManage) {
                    TextButton(onClick = onEnd, modifier = Modifier.fillMaxWidth()) {
                        Text("End Room for Everyone", color = MaterialTheme.colorScheme.error)
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text("Done") }
        },
    )
}

@Composable
private fun AddQueueDialog(
    workspace: StreamyWorkspace,
    onDismiss: () -> Unit,
    onAdd: (title: String, url: String, service: StreamingService?, posterUrl: String?, playNow: Boolean) -> Unit,
) {
    val favorites by workspace.favorites.collectAsState()
    var urlInput by remember { mutableStateOf("") }
    var titleInput by remember { mutableStateOf("") }
    var playNow by remember { mutableStateOf(false) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Add to Queue") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                OutlinedTextField(
                    value = urlInput,
                    onValueChange = { urlInput = it },
                    label = { Text("YouTube or streaming URL") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = titleInput,
                    onValueChange = { titleInput = it },
                    label = { Text("Title (optional)") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text("Play immediately", style = MaterialTheme.typography.bodyMedium)
                    Switch(checked = playNow, onCheckedChange = { playNow = it })
                }
                val picks = favorites.take(4)
                if (picks.isNotEmpty()) {
                    Text("From Watchlist:", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    picks.forEach { fav ->
                        OutlinedButton(
                            onClick = { onAdd(fav.title, fav.url, fav.resolvedService, fav.artwork, playNow) },
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Text(fav.title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(
                enabled = urlInput.trim().startsWith("http"),
                onClick = {
                    val trimmed = urlInput.trim()
                    val svc = StreamingService.fromUrl(trimmed)
                    onAdd(titleInput.ifBlank { svc.displayName }, trimmed, svc, null, playNow)
                },
            ) { Text("Add") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        },
    )
}

private fun formatDuration(seconds: Double): String {
    val total = seconds.toInt().coerceAtLeast(0)
    val h = total / 3600
    val m = (total % 3600) / 60
    val s = total % 60
    return if (h > 0) String.format("%d:%02d:%02d", h, m, s) else String.format("%d:%02d", m, s)
}
