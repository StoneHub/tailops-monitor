package dev.tailops.companion.adb

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Not exported: only this app's widget can control wireless debugging. */
class ToggleReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val pending = goAsync()
        when (intent.action) {
            ACTION_TURN_OFF -> DebugSurfaces.turnOff(context) { pending.finish() }
            ACTION_RECONNECT -> Reconnect.start(context) { pending.finish() }
            // Version 0.1.0 could leave a "Wi-Fi is back" request behind; it must not reconnect.
            else -> pending.finish()
        }
    }

    companion object {
        const val ACTION_RECONNECT = "dev.tailops.companion.adb.RECONNECT"
        const val ACTION_TURN_OFF = "dev.tailops.companion.adb.TURN_OFF"
    }
}
