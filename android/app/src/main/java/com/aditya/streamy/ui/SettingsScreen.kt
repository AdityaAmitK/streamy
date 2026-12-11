package com.aditya.streamy.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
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
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Devices
import androidx.compose.material.icons.filled.Sync
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.aditya.streamy.BuildConfig
import com.aditya.streamy.data.CatalogLanguage
import com.aditya.streamy.data.FavoriteTeam
import com.aditya.streamy.data.StreamingService
import com.aditya.streamy.data.StreamyRelay
import com.aditya.streamy.data.StreamyWorkspace
import kotlinx.coroutines.launch

private val COMMON_REGIONS = listOf(
    "IN" to "India",
    "US" to "United States",
    "GB" to "United Kingdom",
    "CA" to "Canada",
    "AU" to "Australia",
    "DE" to "Germany",
    "FR" to "France",
    "JP" to "Japan",
    "SG" to "Singapore",
    "AE" to "United Arab Emirates",
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(workspace: StreamyWorkspace) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    val user by workspace.account.user.collectAsState()
    val isSigningIn by workspace.account.isSigningIn.collectAsState()
    val isDeleting by workspace.account.isDeleting.collectAsState()
    val accountError by workspace.account.error.collectAsState()

    val syncStatus by workspace.syncStatus.collectAsState()
    val isSyncRunning by workspace.isSyncRunning.collectAsState()
    val isSyncingNow by workspace.isSyncingNow.collectAsState()

    val country by workspace.country.collectAsState()
    val languagesRaw by workspace.languages.collectAsState()
    val visibleRaw by workspace.visibleServices.collectAsState()
    val showsLiveSports by workspace.showsLiveSports.collectAsState()
    val favoriteTeams by workspace.favoriteTeams.collectAsState()
    val devices by workspace.devices.collectAsState()

    var showDeleteConfirm by remember { mutableStateOf(false) }
    var showRegionPicker by remember { mutableStateOf(false) }
    var showLanguagesPicker by remember { mutableStateOf(false) }
    var showServicesPicker by remember { mutableStateOf(false) }
    var showTeamsPicker by remember { mutableStateOf(false) }

    val selectedLangs = CatalogLanguage.selected(languagesRaw)
    val visibleSet = visibleRaw.split(",").filter { it.isNotBlank() }.toSet()

    Scaffold(
        topBar = {
            TopAppBar(title = { Text("Settings", fontWeight = FontWeight.Bold) })
        },
    ) { padding ->
        LazyColumn(
            modifier = Modifier.fillMaxSize().padding(padding),
            contentPadding = PaddingValues(16.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            item {
                SettingsGroup("Streamy Account") {
                    if (user != null) {
                        Text("Signed in as ${user!!.displayName}", style = MaterialTheme.typography.bodyLarge.copy(fontWeight = FontWeight.SemiBold))
                        if (user!!.email.isNotBlank()) {
                            Text(user!!.email, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Spacer(Modifier.height(10.dp))
                        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            OutlinedButton(
                                enabled = !isDeleting,
                                onClick = { scope.launch { workspace.account.signOut() } },
                            ) {
                                Text("Sign Out")
                            }
                            TextButton(
                                enabled = !isDeleting,
                                colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                                onClick = { showDeleteConfirm = true },
                            ) {
                                Text(if (isDeleting) "Deleting…" else "Delete Account")
                            }
                        }
                    } else {
                        Text(
                            "Sign in to sync your watchlist, history, followed series, and Play-On devices across Mac, Windows, iOS, and Android.",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        Spacer(Modifier.height(10.dp))
                        Button(
                            enabled = !isSigningIn,
                            onClick = { scope.launch { workspace.account.startSignIn(context) } },
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            if (isSigningIn) {
                                CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                                Spacer(Modifier.width(8.dp))
                            }
                            Text(if (isSigningIn) "Signing In…" else "Continue with Google")
                        }
                    }
                    if (!accountError.isNullOrBlank()) {
                        Spacer(Modifier.height(6.dp))
                        Text(accountError.orEmpty(), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                    }
                }
            }

            if (user != null) {
                item {
                    SettingsGroup("Account Sync") {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            Icon(Icons.Default.Sync, contentDescription = null, tint = MaterialTheme.colorScheme.primary)
                            Column(modifier = Modifier.weight(1f)) {
                                Text(if (isSyncRunning) "Syncing With Your Account" else "Sync Off", style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.SemiBold))
                                Text(syncStatus, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            OutlinedButton(
                                enabled = isSyncRunning && !isSyncingNow,
                                onClick = { scope.launch { workspace.syncNow() } },
                            ) {
                                Text(if (isSyncingNow) "Syncing…" else "Sync Now")
                            }
                        }
                    }
                }
            }

            item {
                SettingsGroup("Home & Search") {
                    val regionLabel = COMMON_REGIONS.firstOrNull { it.first == country }?.second ?: country
                    SettingsRow("Country", regionLabel) { showRegionPicker = true }
                    HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                    SettingsRow("Languages", selectedLangs.joinToString(", ") { it.title }) { showLanguagesPicker = true }
                    HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                    SettingsRow("Services", "${visibleSet.size} shown") { showServicesPicker = true }
                }
            }

            item {
                SettingsGroup("Live Sports") {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text("Live Matches on Home", style = MaterialTheme.typography.bodyMedium)
                        Switch(checked = showsLiveSports, onCheckedChange = { workspace.setShowsLiveSports(it) })
                    }
                    HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                    SettingsRow(
                        "Favorite Teams",
                        if (favoriteTeams.isEmpty()) "None" else "${favoriteTeams.size} selected",
                    ) { showTeamsPicker = true }
                }
            }

            if (user != null) {
                item {
                    SettingsGroup("Play-On Devices") {
                        if (devices.isEmpty()) {
                            Text("No devices synced yet.", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        } else {
                            devices.forEachIndexed { idx, device ->
                                if (idx > 0) HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                                ) {
                                    Icon(Icons.Default.Devices, contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text(device.name, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.Medium))
                                        Text(
                                            if (device.deviceId == workspace.thisDeviceId) "This device · ANDROID" else device.platform.uppercase(),
                                            style = MaterialTheme.typography.bodySmall,
                                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                                        )
                                    }
                                    if (device.deviceId != workspace.thisDeviceId) {
                                        IconButton(onClick = { scope.launch { workspace.removeDevice(device) } }) {
                                            Icon(Icons.Default.Delete, contentDescription = "Remove device")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            item {
                SettingsGroup("About") {
                    SettingsRow("Privacy Policy", "Open") { openExternalUrl(context, "${StreamyRelay.WEB_URL}/privacy") }
                    HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                    SettingsRow("Terms of Use", "Open") { openExternalUrl(context, "${StreamyRelay.WEB_URL}/terms") }
                    HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                    SettingsRow("Version", BuildConfig.VERSION_NAME) {}
                }
            }
        }
    }

    if (showDeleteConfirm) {
        AlertDialog(
            onDismissRequest = { showDeleteConfirm = false },
            title = { Text("Delete your Streamy account?") },
            text = { Text("This permanently deletes your account, watchlist, history, settings, and devices. This can't be undone.") },
            confirmButton = {
                TextButton(
                    colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                    onClick = {
                        showDeleteConfirm = false
                        scope.launch { workspace.account.deleteAccount() }
                    },
                ) { Text("Delete Account") }
            },
            dismissButton = { TextButton(onClick = { showDeleteConfirm = false }) { Text("Cancel") } },
        )
    }

    if (showRegionPicker) {
        AlertDialog(
            onDismissRequest = { showRegionPicker = false },
            title = { Text("Select Country") },
            text = {
                Column {
                    COMMON_REGIONS.forEach { (code, name) ->
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    workspace.setCountry(code)
                                    showRegionPicker = false
                                }
                                .padding(vertical = 10.dp),
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text(name, fontWeight = if (code == country) FontWeight.Bold else FontWeight.Normal)
                            Text(code, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                }
            },
            confirmButton = { TextButton(onClick = { showRegionPicker = false }) { Text("Close") } },
        )
    }

    if (showLanguagesPicker) {
        val currentCodes = selectedLangs.map { it.code }.toMutableSet()
        AlertDialog(
            onDismissRequest = { showLanguagesPicker = false },
            title = { Text("Catalog Languages") },
            text = {
                LazyColumn(modifier = Modifier.height(320.dp)) {
                    items(CatalogLanguage.entries.size) { i ->
                        val lang = CatalogLanguage.entries[i]
                        val checked = lang.code in currentCodes
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable {
                                    val next = currentCodes.toMutableSet()
                                    if (checked && next.size > 1) next.remove(lang.code) else next.add(lang.code)
                                    workspace.setLanguages(next.joinToString(","))
                                }
                                .padding(vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Checkbox(checked = checked, onCheckedChange = null)
                            Spacer(Modifier.width(8.dp))
                            Text(lang.title)
                        }
                    }
                }
            },
            confirmButton = { TextButton(onClick = { showLanguagesPicker = false }) { Text("Done") } },
        )
    }

    if (showServicesPicker) {
        AlertDialog(
            onDismissRequest = { showServicesPicker = false },
            title = { Text("Streaming Services") },
            text = {
                Column {
                    StreamingService.entries.forEach { svc ->
                        val checked = svc.id in visibleSet
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { workspace.toggleServiceVisibility(svc, !checked) }
                                .padding(vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Checkbox(checked = checked, onCheckedChange = null)
                            Spacer(Modifier.width(8.dp))
                            ServiceBadge(svc, size = 22.dp)
                            Spacer(Modifier.width(10.dp))
                            Text(svc.displayName)
                        }
                    }
                }
            },
            confirmButton = { TextButton(onClick = { showServicesPicker = false }) { Text("Done") } },
        )
    }

    if (showTeamsPicker) {
        AlertDialog(
            onDismissRequest = { showTeamsPicker = false },
            title = { Text("Favorite Teams") },
            text = {
                LazyColumn(modifier = Modifier.height(340.dp)) {
                    items(FavoriteTeam.catalog.size) { i ->
                        val team = FavoriteTeam.catalog[i]
                        val checked = team.id in favoriteTeams
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { workspace.toggleFavoriteTeam(team.id) }
                                .padding(vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Checkbox(checked = checked, onCheckedChange = null)
                            Spacer(Modifier.width(8.dp))
                            Column {
                                Text(team.name, style = MaterialTheme.typography.bodyMedium)
                                Text(team.leagueHint, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                    }
                }
            },
            confirmButton = { TextButton(onClick = { showTeamsPicker = false }) { Text("Done") } },
        )
    }
}

@Composable
private fun SettingsGroup(title: String, content: @Composable () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(
            text = title,
            style = MaterialTheme.typography.labelLarge.copy(fontWeight = FontWeight.SemiBold),
            color = MaterialTheme.colorScheme.primary,
            modifier = Modifier.padding(horizontal = 4.dp),
        )
        Surface(
            shape = RoundedCornerShape(14.dp),
            color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.55f),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(modifier = Modifier.padding(14.dp)) {
                content()
            }
        }
    }
}

@Composable
private fun SettingsRow(label: String, value: String, onClick: () -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(label, style = MaterialTheme.typography.bodyMedium)
        Text(value, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}
