package dev.tailops.companion.ui

import android.app.StatusBarManager
import android.appwidget.AppWidgetManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.graphics.drawable.Icon as TileIcon
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.widget.Toast
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Wifi
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import dev.tailops.companion.R
import dev.tailops.companion.adb.DebugState
import dev.tailops.companion.adb.DebugSurfaces
import dev.tailops.companion.adb.DebugWidgetProvider
import dev.tailops.companion.adb.KeepAlive
import dev.tailops.companion.adb.Reconnect
import dev.tailops.companion.adb.WirelessDebugging
import dev.tailops.companion.adb.WirelessDebuggingTileService

/** Setup for the reconnect widget and tile, the same controls, and Stay connected. */
@Composable
internal fun WirelessDebuggingCard(resumeTick: Int) {
    val context = LocalContext.current
    val debugging = remember { WirelessDebugging(context) }
    LaunchedEffect(resumeTick) { DebugSurfaces.refresh(context, verify = true) }
    DisposableEffect(Unit) {
        // Switched in Settings, by the tile, or by another app while this is open.
        val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) = DebugSurfaces.refresh(context)
        }
        context.contentResolver.registerContentObserver(WirelessDebugging.enabledUri, false, observer)
        onDispose { context.contentResolver.unregisterContentObserver(observer) }
    }
    val version by DebugSurfaces.version.collectAsState()
    val state = remember(version, resumeTick) { debugging.state() }
    val granted = remember(version, resumeTick) { debugging.canWriteSecureSettings() }
    val canControl = granted && !state.needsSetup && state != DebugState.Reconnecting
    val stayConnected = remember(version, resumeTick) { KeepAlive.isOn(context) }
    val approvalsKept = remember(version, resumeTick) { !debugging.pairingsExpire() }
    val connectAndroidInstalled = remember(resumeTick) { isConnectAndroidInstalled(context) }
    val endpoint = (state as? DebugState.On)?.endpoint
    var copied by remember { mutableStateOf(false) }
    var addHint by remember { mutableStateOf<String?>(null) }

    Card(
        shape = RoundedCornerShape(16.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surface)
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            Text(
                text = "Wireless debugging",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold
            )

            DiagnosticRow(
                icon = Icons.Rounded.Wifi,
                title = title(state),
                detail = detail(state),
                ok = endpoint != null,
                actionLabel = when {
                    state == DebugState.DeveloperOptionsOff -> "Open"
                    !canControl -> null
                    state.isOn -> "Reconnect"
                    else -> "Turn on"
                },
                onAction = {
                    if (state == DebugState.DeveloperOptionsOff) openDeveloperOptions(context) else Reconnect.start(context)
                }
            )

            if (endpoint != null || (canControl && state.isOn)) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (endpoint != null) {
                        OutlinedButton(onClick = { copy(context, endpoint.connectCommand) }) {
                            Text("Copy adb connect")
                        }
                    }
                    if (canControl && state.isOn) {
                        TextButton(onClick = { DebugSurfaces.turnOff(context) }) {
                            Text("Turn off")
                        }
                    }
                }
            }

            if (!granted) {
                val command = WirelessDebugging.grantCommand(context.packageName)
                Text(
                    text = "To control wireless debugging from this phone, connect it to TailOps on a Mac once: Settings → Phones → Allow Phone Controls. Or run this on a computer it is connected to with adb. It can't be run on the phone.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
                Surface(
                    shape = RoundedCornerShape(10.dp),
                    color = MaterialTheme.colorScheme.surfaceVariant,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Column(
                        modifier = Modifier.padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Text(
                            text = command,
                            style = MaterialTheme.typography.bodySmall,
                            fontFamily = FontFamily.Monospace
                        )
                        OutlinedButton(
                            onClick = {
                                copy(context, command)
                                copied = true
                            }
                        ) {
                            Icon(Icons.Rounded.ContentCopy, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(6.dp))
                            Text(if (copied) "Copied" else "Copy ADB")
                        }
                    }
                }
            }

            HorizontalDivider(color = MaterialTheme.colorScheme.surfaceVariant)

            SwitchRow(
                title = "Stay connected",
                detail = "Reconnects by itself after Wi-Fi changes. Can take about 15 minutes.",
                checked = stayConnected,
                enabled = granted,
                onChange = {
                    KeepAlive.setOn(context, it)
                    DebugSurfaces.refresh(context)
                }
            )
            if (connectAndroidInstalled) {
                Text(
                    text = "Connect Android is installed too. Turn on Stay connected in only one of the two apps.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            SwitchRow(
                title = "Keep computer approvals from expiring",
                detail = "Android forgets them after 7 unused days.",
                checked = approvalsKept,
                enabled = granted,
                onChange = {
                    debugging.setPairingsExpire(!it)
                    DebugSurfaces.refresh(context)
                }
            )

            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton(onClick = {
                    addHint = if (requestWidget(context)) null else ADD_WIDGET_BY_HAND
                }) {
                    Text("Add widget")
                }
                OutlinedButton(onClick = { requestTile(context) { addHint = it } }) {
                    Text("Add tile")
                }
            }
            addHint?.let {
                Text(
                    text = it,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        }
    }
}

@Composable
private fun SwitchRow(title: String, detail: String, checked: Boolean, enabled: Boolean, onChange: (Boolean) -> Unit) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .toggleable(value = checked, enabled = enabled, role = Role.Switch, onValueChange = onChange),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(text = title, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            Text(
                text = detail,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
        Switch(checked = checked, enabled = enabled, onCheckedChange = null)
    }
}

private fun title(state: DebugState): String = when (state) {
    is DebugState.On -> if (state.endpoint != null) "Ready to connect" else "On"
    DebugState.WaitingForWifi -> "On"
    DebugState.Reconnecting -> "Reconnecting…"
    DebugState.NotAnswering -> "On, but not answering"
    DebugState.Off, DebugState.NeedsPermission -> "Off"
    DebugState.DeveloperOptionsOff -> "Developer options off"
}

private fun detail(state: DebugState): String = when (state) {
    is DebugState.On -> state.endpoint?.address ?: "Finding port…"
    DebugState.WaitingForWifi -> "Waiting for Wi-Fi"
    DebugState.Reconnecting -> "Off and on again"
    DebugState.NotAnswering -> "Android's debugging service stopped. Reconnect starts it again."
    DebugState.Off -> "Computers can't connect"
    DebugState.NeedsPermission -> "Needs one-time setup"
    DebugState.DeveloperOptionsOff -> "In Settings → About phone, tap Build number seven times. On Samsung it is under Software information."
}

private fun requestWidget(context: Context): Boolean {
    val manager = AppWidgetManager.getInstance(context)
    return manager.isRequestPinAppWidgetSupported && runCatching {
        manager.requestPinAppWidget(ComponentName(context, DebugWidgetProvider::class.java), null, null)
    }.getOrDefault(false)
}

/** Opens the system's own question. [onHint] gets what to do or what happened; Android 13 and newer can ask. */
private fun requestTile(context: Context, onHint: (String?) -> Unit) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return onHint(ADD_TILE_BY_HAND)
    runCatching {
        context.getSystemService(StatusBarManager::class.java).requestAddTileService(
            ComponentName(context, WirelessDebuggingTileService::class.java),
            context.getString(R.string.tile_label),
            TileIcon.createWithResource(context, R.drawable.ic_adb_wifi),
            context.mainExecutor,
        ) { result ->
            onHint(
                when (result) {
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ADDED,
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ALREADY_ADDED -> "The tile is in Quick Settings."
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_NOT_ADDED -> null
                    else -> ADD_TILE_BY_HAND
                }
            )
        }
    }.onFailure { onHint(ADD_TILE_BY_HAND) }
}

private fun openDeveloperOptions(context: Context) {
    runCatching { context.startActivity(Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)) }
}

private fun copy(context: Context, command: String) {
    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    clipboard.setPrimaryClip(ClipData.newPlainText("ADB command", command))
    // Newer versions show their own confirmation.
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
        Toast.makeText(context, "Copied", Toast.LENGTH_SHORT).show()
    }
}

private fun isConnectAndroidInstalled(context: Context): Boolean =
    listOf("com.monroestone.connectandroid", "com.monroestone.connectandroid.dev").any {
        try {
            context.packageManager.getPackageInfo(it, 0)
            true
        } catch (_: PackageManager.NameNotFoundException) {
            false
        }
    }

private const val ADD_WIDGET_BY_HAND = "Long-press your home screen, choose Widgets, and add TailOps."
private const val ADD_TILE_BY_HAND = "Edit Quick Settings and drag Wireless ADB into place."
