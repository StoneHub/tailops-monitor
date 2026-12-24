package dev.tailops.companion.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Computer
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.NotificationsActive
import androidx.compose.material.icons.rounded.QrCodeScanner
import androidx.compose.material.icons.rounded.Security
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.VpnKey
import androidx.compose.material.icons.rounded.WarningAmber
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.journeyapps.barcodescanner.ScanContract
import com.journeyapps.barcodescanner.ScanOptions
import dev.tailops.companion.BuildConfig
import dev.tailops.companion.net.CompanionSendResult
import dev.tailops.companion.net.TailOpsCompanionClient
import dev.tailops.companion.protocol.CompanionPairingPayload
import dev.tailops.companion.service.TailOpsNotificationListenerService
import dev.tailops.companion.storage.CompanionActivityEntry
import dev.tailops.companion.storage.PairedMac
import dev.tailops.companion.storage.PairingStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.text.DateFormat
import java.util.Date
import kotlin.random.Random

private val TailOpsDarkScheme = darkColorScheme(
    primary = Color(0xFF4CC9F0),
    onPrimary = Color(0xFF00202A),
    primaryContainer = Color(0xFF0B3A4C),
    onPrimaryContainer = Color(0xFFC5F0FF),
    secondary = Color(0xFF8ECAE6),
    background = Color(0xFF0B1117),
    surface = Color(0xFF121A22),
    surfaceVariant = Color(0xFF1A2530),
    onBackground = Color(0xFFE6EDF3),
    onSurface = Color(0xFFE6EDF3),
    onSurfaceVariant = Color(0xFF9FB0C0)
)

private val TailOpsLightScheme = lightColorScheme(
    primary = Color(0xFF006783),
    onPrimary = Color.White,
    primaryContainer = Color(0xFFBCE9FF),
    onPrimaryContainer = Color(0xFF001F29),
    secondary = Color(0xFF4C616B),
    background = Color(0xFFF5F8FA),
    surface = Color.White,
    surfaceVariant = Color(0xFFE7EFF4),
    onBackground = Color(0xFF121920),
    onSurface = Color(0xFF121920),
    onSurfaceVariant = Color(0xFF4C5E6B)
)

class MainActivity : ComponentActivity() {
    private val pendingDeepLink = mutableStateOf<CompanionPairingPayload?>(null)
    private val deepLinkError = mutableStateOf<String?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        handleIncomingIntent(intent)
        setContent {
            TailOpsTheme {
                TailOpsCompanionScreen(
                    pendingDeepLink = pendingDeepLink.value,
                    deepLinkError = deepLinkError.value,
                    onConsumeDeepLink = {
                        pendingDeepLink.value = null
                        deepLinkError.value = null
                    }
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIncomingIntent(intent)
    }

    private fun handleIncomingIntent(intent: Intent?) {
        val data = intent?.data ?: return
        if (!"tailops".equals(data.scheme, ignoreCase = true)) return
        val parsed = CompanionPairingPayload.parse(data.toString())
        if (parsed != null) {
            pendingDeepLink.value = parsed
            deepLinkError.value = null
        } else {
            deepLinkError.value = "Invalid TailOps pairing link."
        }
    }
}

@Composable
private fun TailOpsTheme(content: @Composable () -> Unit) {
    val scheme = if (isSystemInDarkTheme()) TailOpsDarkScheme else TailOpsLightScheme
    MaterialTheme(colorScheme = scheme, content = content)
}

@Composable
private fun TailOpsCompanionScreen(
    pendingDeepLink: CompanionPairingPayload?,
    deepLinkError: String?,
    onConsumeDeepLink: () -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current

    val stateVersion by PairingStore.stateVersion.collectAsState()
    var resumeTick by remember { mutableStateOf(0) }

    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                resumeTick++
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val pairedMac = remember(stateVersion, resumeTick) { PairingStore.loadPairing(context) }
    val forwardingEnabled = remember(stateVersion) { PairingStore.isForwardingEnabled(context) }
    val activityLog = remember(stateVersion) { PairingStore.loadActivity(context) }
    val redactionSeenAt = remember(stateVersion) { PairingStore.lastRedactionSeenAt(context) }

    val notificationAccess = remember(resumeTick) {
        TailOpsNotificationListenerService.isNotificationAccessEnabled(context)
    }
    val vpnActive = remember(resumeTick) {
        TailOpsNotificationListenerService.isVpnActive(context)
    }
    val sensitiveAccess = remember(resumeTick) {
        TailOpsNotificationListenerService.hasSensitiveNotificationAccess(context)
    }

    var actionBusy by remember { mutableStateOf(false) }
    var feedbackBanner by remember { mutableStateOf<Pair<Boolean, String>?>(null) }
    var showPasteDialog by remember { mutableStateOf(false) }
    var showUnpairDialog by remember { mutableStateOf(false) }
    var adbCopied by remember { mutableStateOf(false) }

    val qrLauncher = rememberLauncherForActivityResult(ScanContract()) { result ->
        val raw = result.contents ?: return@rememberLauncherForActivityResult
        val parsed = CompanionPairingPayload.parse(raw)
        if (parsed != null) {
            PairingStore.savePairing(context, parsed)
            feedbackBanner = true to "Paired with ${parsed.name}"
        } else {
            feedbackBanner = false to "QR code is not a valid TailOps pairing link."
        }
    }

    fun launchQrScan() {
        val options = ScanOptions().apply {
            setDesiredBarcodeFormats(ScanOptions.QR_CODE)
            setPrompt("Scan pairing QR in TailOps Settings → Companion")
            setBeepEnabled(false)
            setOrientationLocked(false)
        }
        qrLauncher.launch(options)
    }

    val overallReady = pairedMac != null && forwardingEnabled && notificationAccess && vpnActive

    Scaffold(containerColor = MaterialTheme.colorScheme.background) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp, vertical = 14.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            HeaderRow(
                pairedMac = pairedMac,
                forwardingEnabled = forwardingEnabled,
                overallReady = overallReady
            )

            feedbackBanner?.let { (ok, message) ->
                StatusBanner(ok = ok, text = message)
            }

            deepLinkError?.let { error ->
                StatusBanner(ok = false, text = error)
            }

            if (pairedMac == null) {
                PairMacCard(
                    onScanQr = ::launchQrScan,
                    onPasteLink = { showPasteDialog = true }
                )
            } else {
                PairedMacCard(
                    mac = pairedMac,
                    forwardingEnabled = forwardingEnabled,
                    busy = actionBusy,
                    onToggleForwarding = { PairingStore.setForwardingEnabled(context, it) },
                    onPing = {
                        actionBusy = true
                        scope.launch {
                            val result = withContext(Dispatchers.IO) {
                                TailOpsCompanionClient.sendPing(context, pairedMac)
                            }
                            actionBusy = false
                            when (result) {
                                is CompanionSendResult.Delivered -> {
                                    PairingStore.appendActivity(
                                        context,
                                        CompanionActivityEntry(
                                            timestampMillis = System.currentTimeMillis(),
                                            kind = "ping",
                                            source = "TailOps Android",
                                            status = "Connected to ${pairedMac.name}",
                                            succeeded = true,
                                            isTest = true
                                        )
                                    )
                                    feedbackBanner = true to "Connected to ${pairedMac.name}"
                                }
                                is CompanionSendResult.Failed -> {
                                    PairingStore.appendActivity(
                                        context,
                                        CompanionActivityEntry(
                                            timestampMillis = System.currentTimeMillis(),
                                            kind = "ping",
                                            source = "TailOps Android",
                                            status = result.reason,
                                            succeeded = false,
                                            isTest = true
                                        )
                                    )
                                    feedbackBanner = false to result.reason
                                }
                            }
                        }
                    },
                    onSendTestOtp = {
                        actionBusy = true
                        val testCode = Random.nextInt(100_000, 999_999).toString()
                        scope.launch {
                            val result = withContext(Dispatchers.IO) {
                                TailOpsCompanionClient.sendOtp(
                                    context = context,
                                    pairedMac = pairedMac,
                                    code = testCode,
                                    source = "TailOps Test",
                                    isTest = true
                                )
                            }
                            actionBusy = false
                            when (result) {
                                is CompanionSendResult.Delivered -> {
                                    PairingStore.appendActivity(
                                        context,
                                        CompanionActivityEntry(
                                            timestampMillis = System.currentTimeMillis(),
                                            kind = "otp",
                                            source = "TailOps Test",
                                            status = "Test code copied on ${pairedMac.name}",
                                            succeeded = true,
                                            isTest = true
                                        )
                                    )
                                    feedbackBanner = true to "Test code sent to ${pairedMac.name} clipboard"
                                }
                                is CompanionSendResult.Failed -> {
                                    PairingStore.appendActivity(
                                        context,
                                        CompanionActivityEntry(
                                            timestampMillis = System.currentTimeMillis(),
                                            kind = "otp",
                                            source = "TailOps Test",
                                            status = result.reason,
                                            succeeded = false,
                                            isTest = true
                                        )
                                    )
                                    feedbackBanner = false to result.reason
                                }
                            }
                        }
                    },
                    onRePair = ::launchQrScan,
                    onUnpair = { showUnpairDialog = true }
                )
            }

            DiagnosticsCard(
                notificationAccess = notificationAccess,
                vpnActive = vpnActive,
                sensitiveAccess = sensitiveAccess,
                redactionSeen = redactionSeenAt > 0L,
                adbCopied = adbCopied,
                onOpenNotificationSettings = {
                    context.startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
                },
                onOpenAppInfo = {
                    val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                        data = Uri.fromParts("package", context.packageName, null)
                    }
                    context.startActivity(intent)
                },
                onCopyAdbCommand = {
                    val cmd = "adb shell appops set ${context.packageName} RECEIVE_SENSITIVE_NOTIFICATIONS allow"
                    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    clipboard.setPrimaryClip(ClipData.newPlainText("ADB command", cmd))
                    adbCopied = true
                }
            )

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                WirelessDebuggingCard(resumeTick = resumeTick)
            }

            RecentActivityCard(entries = activityLog)

            Text(
                text = "TailOps Android ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})",
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = 4.dp, vertical = 4.dp)
            )
        }
    }

    if (showPasteDialog) {
        PastePairingDialog(
            onDismiss = { showPasteDialog = false },
            onPair = { raw ->
                val parsed = CompanionPairingPayload.parse(raw)
                if (parsed != null) {
                    PairingStore.savePairing(context, parsed)
                    feedbackBanner = true to "Paired with ${parsed.name}"
                    showPasteDialog = false
                } else {
                    feedbackBanner = false to "Invalid pairing link (requires tailops://pair with Tailscale host)."
                }
            }
        )
    }

    if (showUnpairDialog) {
        AlertDialog(
            onDismissRequest = { showUnpairDialog = false },
            title = { Text("Unpair Mac?") },
            text = { Text("Removes the stored pairing key from this phone.") },
            confirmButton = {
                TextButton(
                    onClick = {
                        PairingStore.clearPairing(context)
                        showUnpairDialog = false
                        feedbackBanner = true to "Unpaired"
                    }
                ) {
                    Text("Unpair", color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                TextButton(onClick = { showUnpairDialog = false }) {
                    Text("Cancel")
                }
            }
        )
    }

    if (pendingDeepLink != null) {
        AlertDialog(
            onDismissRequest = onConsumeDeepLink,
            title = { Text("Pair with ${pendingDeepLink.name}?") },
            text = { Text("${pendingDeepLink.host}:${pendingDeepLink.port}") },
            confirmButton = {
                Button(
                    onClick = {
                        PairingStore.savePairing(context, pendingDeepLink)
                        feedbackBanner = true to "Paired with ${pendingDeepLink.name}"
                        onConsumeDeepLink()
                    }
                ) {
                    Text("Pair")
                }
            },
            dismissButton = {
                TextButton(onClick = onConsumeDeepLink) {
                    Text("Cancel")
                }
            }
        )
    }
}

@Composable
private fun HeaderRow(
    pairedMac: PairedMac?,
    forwardingEnabled: Boolean,
    overallReady: Boolean
) {
    val (label, dotColor) = when {
        pairedMac == null -> "Unpaired" to MaterialTheme.colorScheme.onSurfaceVariant
        !forwardingEnabled -> "Paused" to Color(0xFFF59E0B)
        overallReady -> "Ready" to Color(0xFF22C55E)
        else -> "Setup needed" to Color(0xFFF59E0B)
    }

    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Column {
            Text(
                text = "TailOps",
                style = MaterialTheme.typography.headlineSmall,
                fontWeight = FontWeight.SemiBold
            )
            Text(
                text = "Android Companion",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }

        Surface(
            shape = RoundedCornerShape(999.dp),
            color = dotColor.copy(alpha = 0.14f)
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                Box(
                    modifier = Modifier
                        .size(8.dp)
                        .clip(CircleShape)
                        .background(dotColor)
                )
                Text(
                    text = label,
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = FontWeight.Medium
                )
            }
        }
    }
}

@Composable
private fun StatusBanner(ok: Boolean, text: String) {
    val tint = if (ok) Color(0xFF22C55E) else Color(0xFFEF4444)
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = tint.copy(alpha = 0.14f),
        modifier = Modifier.fillMaxWidth()
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Icon(
                imageVector = if (ok) Icons.Rounded.CheckCircle else Icons.Rounded.ErrorOutline,
                contentDescription = null,
                tint = tint,
                modifier = Modifier.size(18.dp)
            )
            Text(text = text, style = MaterialTheme.typography.bodySmall)
        }
    }
}

@Composable
private fun PairMacCard(
    onScanQr: () -> Unit,
    onPasteLink: () -> Unit
) {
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
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                Icon(
                    imageVector = Icons.Rounded.Computer,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.primary
                )
                Text(
                    text = "Pair Mac",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold
                )
            }

            Text(
                text = "Open TailOps Settings → Companion on your Mac and scan the QR code.",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                Button(
                    onClick = onScanQr,
                    modifier = Modifier.weight(1f)
                ) {
                    Icon(Icons.Rounded.QrCodeScanner, contentDescription = null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text("Scan QR")
                }
                OutlinedButton(
                    onClick = onPasteLink,
                    modifier = Modifier.weight(1f)
                ) {
                    Icon(Icons.Rounded.Link, contentDescription = null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text("Paste Link")
                }
            }
        }
    }
}

@Composable
private fun PairedMacCard(
    mac: PairedMac,
    forwardingEnabled: Boolean,
    busy: Boolean,
    onToggleForwarding: (Boolean) -> Unit,
    onPing: () -> Unit,
    onSendTestOtp: () -> Unit,
    onRePair: () -> Unit,
    onUnpair: () -> Unit
) {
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
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    modifier = Modifier.weight(1f)
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Computer,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.primary
                    )
                    Column {
                        Text(
                            text = mac.name,
                            style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.SemiBold,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        Text(
                            text = "${mac.host}:${mac.port}",
                            style = MaterialTheme.typography.bodySmall,
                            fontFamily = FontFamily.Monospace,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }

                Switch(
                    checked = forwardingEnabled,
                    onCheckedChange = onToggleForwarding
                )
            }

            HorizontalDivider(color = MaterialTheme.colorScheme.surfaceVariant)

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                FilledTonalButton(
                    onClick = onPing,
                    enabled = !busy,
                    modifier = Modifier.weight(1f)
                ) {
                    Text("Ping Mac")
                }
                Button(
                    onClick = onSendTestOtp,
                    enabled = !busy,
                    modifier = Modifier.weight(1f)
                ) {
                    Icon(Icons.AutoMirrored.Rounded.Send, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("Test OTP")
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                TextButton(onClick = onRePair) {
                    Text("Re-pair")
                }
                TextButton(onClick = onUnpair) {
                    Text("Unpair", color = MaterialTheme.colorScheme.error)
                }
            }
        }
    }
}

@Composable
private fun DiagnosticsCard(
    notificationAccess: Boolean,
    vpnActive: Boolean,
    sensitiveAccess: Boolean,
    redactionSeen: Boolean,
    adbCopied: Boolean,
    onOpenNotificationSettings: () -> Unit,
    onOpenAppInfo: () -> Unit,
    onCopyAdbCommand: () -> Unit
) {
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
                text = "Status",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold
            )

            DiagnosticRow(
                icon = Icons.Rounded.NotificationsActive,
                title = "Notification access",
                detail = if (notificationAccess) "Enabled" else "Required to read OTP notifications",
                ok = notificationAccess,
                actionLabel = if (notificationAccess) null else "Enable",
                onAction = onOpenNotificationSettings
            )

            DiagnosticRow(
                icon = Icons.Rounded.VpnKey,
                title = "Tailscale VPN",
                detail = if (vpnActive) "Active" else "Connect Tailscale to reach your Mac",
                ok = vpnActive
            )

            if (Build.VERSION.SDK_INT >= 35) {
                val showWarning = !sensitiveAccess || redactionSeen
                DiagnosticRow(
                    icon = Icons.Rounded.Security,
                    title = "Android ${Build.VERSION.RELEASE} OTP access",
                    detail = when {
                        sensitiveAccess -> "Sensitive notifications allowed"
                        redactionSeen -> "Android hid an OTP notification — grant access via ADB"
                        else -> "May redact real 2FA codes until granted via ADB"
                    },
                    ok = sensitiveAccess
                )

                if (showWarning) {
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
                                text = "adb shell appops set ${BuildConfig.APPLICATION_ID} RECEIVE_SENSITIVE_NOTIFICATIONS allow",
                                style = MaterialTheme.typography.bodySmall,
                                fontFamily = FontFamily.Monospace
                            )
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                OutlinedButton(onClick = onCopyAdbCommand) {
                                    Icon(Icons.Rounded.ContentCopy, contentDescription = null, modifier = Modifier.size(16.dp))
                                    Spacer(Modifier.width(6.dp))
                                    Text(if (adbCopied) "Copied" else "Copy ADB")
                                }
                                TextButton(onClick = onOpenAppInfo) {
                                    Text("App Info")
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
internal fun DiagnosticRow(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    title: String,
    detail: String,
    ok: Boolean,
    actionLabel: String? = null,
    onAction: (() -> Unit)? = null
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = if (ok) Color(0xFF22C55E) else Color(0xFFF59E0B),
            modifier = Modifier.size(20.dp)
        )
        Column(modifier = Modifier.weight(1f)) {
            Text(text = title, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            Text(
                text = detail,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
        if (actionLabel != null && onAction != null) {
            FilledTonalButton(onClick = onAction) {
                Text(actionLabel)
            }
        }
    }
}

@Composable
private fun RecentActivityCard(entries: List<CompanionActivityEntry>) {
    Card(
        shape = RoundedCornerShape(16.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surface)
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Text(
                text = "Recent Activity",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold
            )

            if (entries.isEmpty()) {
                Text(
                    text = "No events yet.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            } else {
                val timeFormat = remember { DateFormat.getTimeInstance(DateFormat.SHORT) }
                entries.take(6).forEachIndexed { index, entry ->
                    if (index > 0) {
                        HorizontalDivider(color = MaterialTheme.colorScheme.surfaceVariant)
                    }
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        Icon(
                            imageVector = when {
                                entry.succeeded -> Icons.Rounded.CheckCircle
                                entry.kind == "redacted" -> Icons.Rounded.WarningAmber
                                else -> Icons.Rounded.ErrorOutline
                            },
                            contentDescription = null,
                            tint = when {
                                entry.succeeded -> Color(0xFF22C55E)
                                entry.kind == "redacted" -> Color(0xFFF59E0B)
                                else -> Color(0xFFEF4444)
                            },
                            modifier = Modifier.size(18.dp)
                        )
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = entry.source,
                                style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.Medium,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                            Text(
                                text = entry.status,
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                        Text(
                            text = timeFormat.format(Date(entry.timestampMillis)),
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun PastePairingDialog(
    onDismiss: () -> Unit,
    onPair: (String) -> Unit
) {
    var link by remember { mutableStateOf("") }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Paste Pairing Link") },
        text = {
            OutlinedTextField(
                value = link,
                onValueChange = { link = it },
                placeholder = { Text("tailops://pair?v=1&...") },
                singleLine = false,
                maxLines = 4,
                modifier = Modifier.fillMaxWidth()
            )
        },
        confirmButton = {
            Button(
                onClick = { onPair(link) },
                enabled = link.isNotBlank()
            ) {
                Text("Pair")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("Cancel")
            }
        }
    )
}
