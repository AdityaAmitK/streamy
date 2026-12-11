package com.aditya.streamy

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Bookmark
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.lifecycle.lifecycleScope
import com.aditya.streamy.data.CatalogTitle
import com.aditya.streamy.data.StreamyWorkspace
import com.aditya.streamy.ui.HistoryScreen
import com.aditya.streamy.ui.HomeScreen
import com.aditya.streamy.ui.SearchScreen
import com.aditya.streamy.ui.SettingsScreen
import com.aditya.streamy.ui.StreamyTheme
import com.aditya.streamy.ui.TitleDetailScreen
import com.aditya.streamy.ui.WatchPartyScreen
import com.aditya.streamy.ui.WatchlistScreen
import com.aditya.streamy.ui.openExternalUrl
import kotlinx.coroutines.launch

private enum class AppTab(val label: String) {
    HOME("Home"),
    WATCHLIST("Watchlist"),
    PARTY("Party"),
    SEARCH("Search"),
    SETTINGS("Settings"),
}

class MainActivity : ComponentActivity() {
    private val workspace: StreamyWorkspace get() = (application as StreamyApp).workspace
    private val pendingSharedCode = mutableStateOf<String?>(null)
    private val pendingPartyCode = mutableStateOf<String?>(null)
    private val notificationPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { /* User decision handled by OS */ }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        StreamyMessagingService.ensurePlayChannel(this)
        workspace.onOpenExternalUrl = { url -> openExternalUrl(this, url) }
        handleIntent(intent)

        setContent {
            StreamyTheme {
                StreamyRoot(
                    workspace = workspace,
                    pendingSharedCode = pendingSharedCode.value,
                    onConsumedSharedCode = { pendingSharedCode.value = null },
                    pendingPartyCode = pendingPartyCode.value,
                    onConsumedPartyCode = { pendingPartyCode.value = null },
                    onSignedIn = { requestNotificationsIfNeeded() },
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        workspace.isAppInForeground = true
        workspace.account.cancelPendingSignInIfNeeded()
    }

    override fun onPause() {
        super.onPause()
        workspace.isAppInForeground = false
    }

    private fun requestNotificationsIfNeeded() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    private fun handleIntent(intent: Intent?) {
        val playUrl = intent?.getStringExtra(StreamyMessagingService.EXTRA_PLAY_URL)
        if (!playUrl.isNullOrBlank()) {
            val playId = intent.getStringExtra(StreamyMessagingService.EXTRA_PLAY_REQUEST_ID)
            workspace.handlePlayNotification(playId, playUrl)
            return
        }
        val uri: Uri = intent?.data ?: return
        if (uri.scheme != "streamy") return
        when (uri.host) {
            "auth" -> lifecycleScope.launch { workspace.account.handleAuthCallback(uri) }
            "list" -> {
                val code = uri.pathSegments.firstOrNull()
                if (code != null && code.length == 6) {
                    pendingSharedCode.value = code
                }
            }
            "party" -> {
                val code = uri.pathSegments.firstOrNull()
                if (code != null && code.length == 6) {
                    pendingPartyCode.value = code.uppercase()
                }
            }
        }
    }
}

@Composable
private fun StreamyRoot(
    workspace: StreamyWorkspace,
    pendingSharedCode: String?,
    onConsumedSharedCode: () -> Unit,
    pendingPartyCode: String?,
    onConsumedPartyCode: () -> Unit,
    onSignedIn: () -> Unit,
) {
    val user by workspace.account.user.collectAsState()
    val favorites by workspace.favorites.collectAsState()
    val activeParty by workspace.watchParty.party.collectAsState()
    val unwatchedCount = favorites.count { !it.isWatched }

    var activeTab by remember { mutableStateOf(AppTab.HOME) }
    var selectedTitle by remember { mutableStateOf<CatalogTitle?>(null) }
    var showHistory by remember { mutableStateOf(false) }

    LaunchedEffect(user?.id) {
        if (user != null) onSignedIn()
        workspace.followAccount(user?.id)
    }

    LaunchedEffect(pendingSharedCode) {
        if (pendingSharedCode != null) {
            activeTab = AppTab.WATCHLIST
            workspace.joinSharedWatchlist(pendingSharedCode)
            onConsumedSharedCode()
        }
    }

    LaunchedEffect(pendingPartyCode) {
        if (pendingPartyCode != null) {
            activeTab = AppTab.PARTY
            workspace.watchParty.joinParty(pendingPartyCode)
            onConsumedPartyCode()
        }
    }

    if (selectedTitle != null) {
        BackHandler { selectedTitle = null }
        TitleDetailScreen(
            title = selectedTitle!!,
            workspace = workspace,
            onBack = { selectedTitle = null },
        )
        return
    }

    if (showHistory) {
        BackHandler { showHistory = false }
        HistoryScreen(workspace = workspace)
        return
    }

    Scaffold(
        bottomBar = {
            NavigationBar {
                NavigationBarItem(
                    selected = activeTab == AppTab.HOME,
                    onClick = { activeTab = AppTab.HOME },
                    icon = { Icon(Icons.Default.Home, contentDescription = "Home") },
                    label = { Text("Home") },
                )
                NavigationBarItem(
                    selected = activeTab == AppTab.WATCHLIST,
                    onClick = { activeTab = AppTab.WATCHLIST },
                    icon = {
                        BadgedBox(
                            badge = {
                                if (unwatchedCount > 0) {
                                    Badge { Text(unwatchedCount.coerceAtMost(99).toString()) }
                                }
                            }
                        ) {
                            Icon(Icons.Default.Bookmark, contentDescription = "Watchlist")
                        }
                    },
                    label = { Text("Watchlist") },
                )
                NavigationBarItem(
                    selected = activeTab == AppTab.PARTY,
                    onClick = { activeTab = AppTab.PARTY },
                    icon = {
                        BadgedBox(
                            badge = {
                                if (activeParty != null) {
                                    Badge()
                                }
                            }
                        ) {
                            Icon(Icons.Default.Groups, contentDescription = "Party")
                        }
                    },
                    label = { Text("Party") },
                )
                NavigationBarItem(
                    selected = activeTab == AppTab.SEARCH,
                    onClick = { activeTab = AppTab.SEARCH },
                    icon = { Icon(Icons.Default.Search, contentDescription = "Search") },
                    label = { Text("Search") },
                )
                NavigationBarItem(
                    selected = activeTab == AppTab.SETTINGS,
                    onClick = { activeTab = AppTab.SETTINGS },
                    icon = { Icon(Icons.Default.Settings, contentDescription = "Settings") },
                    label = { Text("Settings") },
                )
            }
        }
    ) { padding ->
        Box(modifier = Modifier.fillMaxSize().padding(bottom = padding.calculateBottomPadding())) {
            when (activeTab) {
                AppTab.HOME -> HomeScreen(
                    workspace = workspace,
                    onOpenTitle = { selectedTitle = it },
                    onGoWatchlist = { activeTab = AppTab.WATCHLIST },
                    onOpenHistory = { showHistory = true },
                )
                AppTab.WATCHLIST -> WatchlistScreen(
                    workspace = workspace,
                    onGoHome = { activeTab = AppTab.HOME },
                    onGoSearch = { activeTab = AppTab.SEARCH },
                )
                AppTab.PARTY -> WatchPartyScreen(workspace = workspace)
                AppTab.SEARCH -> SearchScreen(
                    workspace = workspace,
                    onOpenTitle = { selectedTitle = it },
                )
                AppTab.SETTINGS -> SettingsScreen(workspace = workspace)
            }
        }
    }
}
