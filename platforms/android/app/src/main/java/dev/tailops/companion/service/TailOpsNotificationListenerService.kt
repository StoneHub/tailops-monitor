package dev.tailops.companion.service

import android.app.Notification
import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Process
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import dev.tailops.companion.otp.OtpDeduplicator
import dev.tailops.companion.otp.OtpExtractionResult
import dev.tailops.companion.otp.OtpExtractor
import dev.tailops.companion.net.CompanionSendResult
import dev.tailops.companion.net.TailOpsCompanionClient
import dev.tailops.companion.storage.CompanionActivityEntry
import dev.tailops.companion.storage.PairingStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

class TailOpsNotificationListenerService : NotificationListenerService() {
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val deduplicator = OtpDeduplicator()

    override fun onDestroy() {
        serviceScope.cancel()
        super.onDestroy()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        val notification = sbn?.notification ?: return
        val pkg = sbn.packageName ?: return
        if (pkg == packageName) return
        if (sbn.isOngoing) return
        if ((notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0) return

        if (!PairingStore.isForwardingEnabled(this)) return
        if (!PairingStore.hasPairing(this)) return

        val extras = notification.extras ?: return
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()
        val latestMessagingText = extractLatestMessagingText(extras)
        val bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()
        val text = extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()
        val body = listOfNotNull(latestMessagingText, bigText, text)
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .distinct()
            .joinToString("\n")

        val fallbackSource = resolveAppLabel(pkg)
        when (val result = OtpExtractor.extract(title = title, body = body, fallbackSource = fallbackSource)) {
            OtpExtractionResult.Ignored -> return
            is OtpExtractionResult.Redacted -> {
                PairingStore.recordRedactionSeen(this)
                PairingStore.appendActivity(
                    this,
                    CompanionActivityEntry(
                        timestampMillis = System.currentTimeMillis(),
                        kind = "redacted",
                        source = result.source,
                        status = "Android hid OTP content",
                        succeeded = false
                    )
                )
            }
            is OtpExtractionResult.Extracted -> {
                val appContext = applicationContext
                serviceScope.launch {
                    val pairedMac = PairingStore.loadPairing(appContext) ?: return@launch
                    if (!deduplicator.tryBegin(pairedMac.pairingID, result.code, result.source)) return@launch
                    when (val sent = TailOpsCompanionClient.sendOtp(appContext, pairedMac, result.code, result.source)) {
                        is CompanionSendResult.Delivered -> {
                            deduplicator.markDelivered(pairedMac.pairingID, result.code, result.source)
                            PairingStore.clearRedactionWarning(appContext)
                            PairingStore.appendActivity(
                                appContext,
                                CompanionActivityEntry(
                                    timestampMillis = System.currentTimeMillis(),
                                    kind = "otp",
                                    source = result.source,
                                    status = "Copied on ${pairedMac.name}",
                                    succeeded = true
                                )
                            )
                        }
                        is CompanionSendResult.Failed -> {
                            deduplicator.markFailed(pairedMac.pairingID, result.code, result.source)
                            PairingStore.appendActivity(
                                appContext,
                                CompanionActivityEntry(
                                    timestampMillis = System.currentTimeMillis(),
                                    kind = "otp",
                                    source = result.source,
                                    status = sent.reason,
                                    succeeded = false
                                )
                            )
                        }
                    }
                }
            }
        }
    }

    private fun extractLatestMessagingText(extras: android.os.Bundle): String? {
        @Suppress("DEPRECATION")
        val raw = extras.getParcelableArray(Notification.EXTRA_MESSAGES) ?: return null
        val lastBundle = raw.lastOrNull() as? android.os.Bundle ?: return null
        return lastBundle.getCharSequence("text")?.toString()
    }

    private fun resolveAppLabel(pkg: String): String = runCatching {
        val info = packageManager.getApplicationInfo(pkg, 0)
        packageManager.getApplicationLabel(info).toString()
    }.getOrDefault(pkg)

    companion object {
        fun isNotificationAccessEnabled(context: Context): Boolean {
            val enabled = Settings.Secure.getString(
                context.contentResolver,
                "enabled_notification_listeners"
            ).orEmpty()
            val expected = ComponentName(context, TailOpsNotificationListenerService::class.java)
            return enabled.split(':').any { token ->
                val cn = ComponentName.unflattenFromString(token.trim())
                cn != null && cn.packageName == expected.packageName && cn.className == expected.className
            }
        }

        fun isVpnActive(context: Context): Boolean {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return false
            val activeCaps = cm.getNetworkCapabilities(cm.activeNetwork)
            if (activeCaps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true) {
                return true
            }
            @Suppress("DEPRECATION")
            return cm.allNetworks.any { network ->
                val caps = cm.getNetworkCapabilities(network)
                caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
            }
        }

        /**
         * Returns true when Android 15+ sensitive notification redaction is explicitly bypassed
         * (or when running on Android 14 and below where redaction doesn't apply).
         */
        fun hasSensitiveNotificationAccess(context: Context): Boolean {
            if (Build.VERSION.SDK_INT < 35) return true
            if (context.checkSelfPermission("android.permission.RECEIVE_SENSITIVE_NOTIFICATIONS") ==
                PackageManager.PERMISSION_GRANTED
            ) {
                return true
            }
            val appOps = context.getSystemService(Context.APP_OPS_SERVICE) as? android.app.AppOpsManager
                ?: return false
            @Suppress("DEPRECATION")
            val mode = runCatching {
                appOps.unsafeCheckOpNoThrow(
                    "android:receive_sensitive_notifications",
                    Process.myUid(),
                    context.packageName
                )
            }.getOrDefault(android.app.AppOpsManager.MODE_DEFAULT)
            return mode == android.app.AppOpsManager.MODE_ALLOWED
        }
    }
}
