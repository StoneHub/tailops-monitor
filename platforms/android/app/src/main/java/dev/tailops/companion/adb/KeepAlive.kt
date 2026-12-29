package dev.tailops.companion.adb

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.edit

/**
 * Keeps wireless debugging reachable across Wi-Fi changes, in two ways because
 * Android changed. Android 17 leaves the switch on when Wi-Fi drops, but its
 * service can stay stopped afterwards; [StayConnectedJob] looks for that.
 * Earlier versions turn the switch off whenever Wi-Fi drops. For those,
 * [AdbSettingWatcher] notices the setting flip while Wi-Fi is gone and
 * arms a one-shot PendingIntent network callback. When Wi-Fi returns the
 * system wakes [WifiReceiver], which turns wireless debugging back on.
 * ConnectivityService releases the callback after it fires, so it never repeats
 * while Wi-Fi stays up. Turning debugging off by hand while on Wi-Fi is
 * respected.
 */
object KeepAlive {

    private const val PREFS = "keep_alive"
    private const val KEY_ON = "on"
    private const val SETTLE_DELAY_MS = 3_000L

    fun isOn(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_ON, false)

    fun setOn(context: Context, on: Boolean) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit { putBoolean(KEY_ON, on) }
        if (on) {
            AdbSettingWatcher.schedule(context)
            StayConnectedJob.schedule(context)
            if (!enableIfPossible(context) && !WirelessDebugging(context).onWifi()) arm(context)
        } else {
            unregister(context)
            StayConnectedJob.cancel(context)
        }
    }

    /**
     * After a reboot or update: watch the setting again and catch the next Wi-Fi connection. Only a
     * reboot turns debugging on right away; an update leaves it off if it was turned off by hand.
     */
    fun rearm(context: Context, afterReboot: Boolean) {
        if (!isOn(context)) return
        AdbSettingWatcher.schedule(context)
        StayConnectedJob.schedule(context)
        val enabled = afterReboot && enableIfPossible(context)
        if (!enabled && !WirelessDebugging(context).onWifi()) arm(context)
    }

    /** Called when wireless debugging turned off; only re-arms if Android did it because Wi-Fi left. */
    fun onDebuggingTurnedOff(context: Context) {
        if (isOn(context) && !WirelessDebugging(context).onWifi()) arm(context)
    }

    fun enableIfPossible(context: Context): Boolean {
        val debugging = WirelessDebugging(context)
        if (!isOn(context) || debugging.isOn() || Reconnect.inProgress || !canEnable(context)) return false
        return debugging.setOn(true).also { if (it) DebugSurfaces.refresh(context) }
    }

    fun canEnable(context: Context): Boolean = WirelessDebugging(context).let {
        it.canWriteSecureSettings() && it.developerOptionsOn() && it.onWifi()
    }

    /** One-shot: fires once on the next Wi-Fi connection, then the system releases it. */
    private fun arm(context: Context) {
        val cm = context.getSystemService(ConnectivityManager::class.java) ?: return
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .build()
        runCatching { cm.registerNetworkCallback(request, pendingIntent(context)) }
    }

    private fun unregister(context: Context) {
        val cm = context.getSystemService(ConnectivityManager::class.java) ?: return
        runCatching { cm.unregisterNetworkCallback(pendingIntent(context)) }
    }

    // Mutable so the system can attach the Network extra; the intent is explicit to this app.
    private fun pendingIntent(context: Context): PendingIntent = PendingIntent.getBroadcast(
        context,
        1,
        Intent(context, WifiReceiver::class.java),
        PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0),
    )

    class WifiReceiver : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            val pending = goAsync()
            // Give Android a moment to finish its own network-change handling first.
            Handler(Looper.getMainLooper()).postDelayed({
                enableIfPossible(context)
                pending.finish()
            }, SETTLE_DELAY_MS)
        }
    }

    /** Boot and app-update hook. */
    class RearmReceiver : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED -> {
                    rearm(context, afterReboot = intent.action == Intent.ACTION_BOOT_COMPLETED)
                    if (DebugWidgetProvider.ids(context).isNotEmpty()) AdbSettingWatcher.schedule(context)
                }
            }
        }
    }
}
