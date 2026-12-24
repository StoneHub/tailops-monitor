package dev.tailops.companion.ui

import android.appwidget.AppWidgetManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Wifi
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import dev.tailops.companion.adb.DebugState
import dev.tailops.companion.adb.DebugSurfaces
import dev.tailops.companion.adb.DebugWidgetProvider
import dev.tailops.companion.adb.Reconnect
import dev.tailops.companion.adb.WirelessDebugging

/** Setup for the reconnect widget, and the same controls. */
@Composable
internal fun WirelessDebuggingCard(resumeTick: Int) {
    val context = LocalContext.current
    val debugging = remember { WirelessDebugging(context) }
    LaunchedEffect(resumeTick) { DebugSurfaces.refresh(context, verify = true) }
    val version by DebugSurfaces.version.collectAsState()
    val state = remember(version, resumeTick) { debugging.state() }
    val granted = remember(version, resumeTick) { debugging.canWriteSecureSettings() }
    val canControl = granted && !state.needsSetup && state != DebugState.Reconnecting
    var copied by remember { mutableStateOf(false) }
    var widgetHint by remember { mutableStateOf(false) }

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
                ok = state is DebugState.On && state.endpoint != null,
                actionLabel = when {
                    !canControl -> null
                    state.isOn -> "Reconnect"
                    else -> "Turn on"
                },
                onAction = { Reconnect.start(context) }
            )

            if (!granted) {
                val command = WirelessDebugging.grantCommand(context.packageName)
                Text(
                    text = "To reconnect from this phone, run this once on a computer it is connected to:",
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
                                val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                clipboard.setPrimaryClip(ClipData.newPlainText("ADB command", command))
                                copied = true
                            }
                        ) {
                            Icon(Icons.Rounded.ContentCopy, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(6.dp))
                            Text(if (copied) "Copied" else "Copy ADB")
                        }
                    }
                }
            } else {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = { widgetHint = !requestWidget(context) }) {
                        Text("Add widget")
                    }
                    if (canControl && state.isOn) {
                        TextButton(onClick = { DebugSurfaces.turnOff(context) }) {
                            Text("Turn off")
                        }
                    }
                }
                if (widgetHint) {
                    Text(
                        text = "Long-press your home screen, choose Widgets, and add TailOps.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }
        }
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
    DebugState.DeveloperOptionsOff -> "Turn on Developer options in Settings first"
}

private fun requestWidget(context: Context): Boolean {
    val manager = AppWidgetManager.getInstance(context)
    return manager.isRequestPinAppWidgetSupported && runCatching {
        manager.requestPinAppWidget(ComponentName(context, DebugWidgetProvider::class.java), null, null)
    }.getOrDefault(false)
}
