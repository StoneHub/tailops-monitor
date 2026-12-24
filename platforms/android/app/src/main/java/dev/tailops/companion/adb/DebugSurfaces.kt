package dev.tailops.companion.adb

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/** Keeps the app's card and every placed widget showing the same state. */
object DebugSurfaces {

    private val changes = MutableStateFlow(0)

    /** Changes whenever [WirelessDebugging.state] is worth reading again. */
    val version: StateFlow<Int> = changes.asStateFlow()

    /** Shows what is known now, then looks up the port if it is unknown or [verify] is set. */
    fun refresh(context: Context, verify: Boolean = false, onDone: () -> Unit = {}) {
        val app = context.applicationContext
        show(app)
        val debugging = WirelessDebugging(app)
        if (!debugging.isOn() || Reconnect.inProgress) return onDone()
        if (!debugging.onWifi()) {
            // The widget now says it is waiting, so look again once Wi-Fi is there.
            if (DebugWidgetProvider.ids(app).isNotEmpty()) refreshOnWifi(app)
            return onDone()
        }
        val finder = PortFinder(app)
        if (!verify && finder.cachedEndpoint() != null) return onDone()
        finder.findAsync {
            show(app)
            onDone()
        }
    }

    fun turnOff(context: Context, onDone: () -> Unit = {}) {
        if (WirelessDebugging(context).setOn(false)) PortFinder(context).clearCache()
        refresh(context)
        onDone()
    }

    /**
     * One-shot, and released by Android once it fires. A job would be simpler, but
     * after a restart its quota can hold it back for minutes.
     */
    private fun refreshOnWifi(context: Context) {
        val request = NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build()
        // Mutable so Android can attach the network; the intent only reaches this app.
        val intent = PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, ToggleReceiver::class.java).setAction(ToggleReceiver.ACTION_REFRESH),
            PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0),
        )
        runCatching {
            context.getSystemService(ConnectivityManager::class.java)?.registerNetworkCallback(request, intent)
        }
    }

    private fun show(context: Context) {
        changes.update { it + 1 }
        DebugWidgetProvider.updateAll(context)
    }
}
