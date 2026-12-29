package dev.tailops.companion.adb

import android.content.ComponentName
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.service.quicksettings.TileService
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/** Keeps the app's card, the Quick Settings tile and every placed widget showing the same state. */
object DebugSurfaces {

    private val changes = MutableStateFlow(0)

    /** Changes whenever [WirelessDebugging.state] is worth reading again. */
    val version: StateFlow<Int> = changes.asStateFlow()

    /**
     * Shows what is known now, then looks up the port if it is unknown. With
     * [verify], a remembered port counts as unknown until it answers.
     */
    fun refresh(context: Context, verify: Boolean = false, onDone: () -> Unit = {}) {
        val app = context.applicationContext
        if (Looper.myLooper() != Looper.getMainLooper()) {
            Handler(Looper.getMainLooper()).post { refresh(app, verify, onDone) }
            return
        }
        val state = WirelessDebugging(app).state().whileChecking(verify)
        show(app, state)
        if (state.followup() != Followup.FIND_PORT) return onDone()
        PortFinder(app).findAsync {
            try {
                show(app, WirelessDebugging(app).state())
            } finally {
                onDone()
            }
        }
    }

    /** Plain on/off for the tile. Turning on waits for the service to answer. */
    fun toggle(context: Context, onDone: () -> Unit = {}) {
        if (WirelessDebugging(context).isOn()) turnOff(context, onDone) else Reconnect.start(context, onDone)
    }

    fun turnOff(context: Context, onDone: () -> Unit = {}) {
        if (WirelessDebugging(context).setOn(false)) PortFinder(context).clearCache()
        refresh(context)
        onDone()
    }

    private fun show(context: Context, state: DebugState) {
        changes.update { it + 1 }
        DebugWidgetProvider.updateAll(context, state)
        if (state.followup() == Followup.WAIT_FOR_WIFI) {
            WidgetWifiRefresh.arm(context)
        } else {
            WidgetWifiRefresh.cancel(context)
        }
        // The tile reads the state itself when Android next lets it.
        runCatching {
            TileService.requestListeningState(context, ComponentName(context, WirelessDebuggingTileService::class.java))
        }
    }
}
