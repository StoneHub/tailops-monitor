package dev.tailops.companion.adb

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper

/** Not exported: only this app's widget can control wireless debugging. */
class ToggleReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val pending = goAsync()
        when (intent.action) {
            ACTION_TURN_OFF -> DebugSurfaces.turnOff(context) { pending.finish() }
            // Give Android a moment to start listening on the new network first.
            ACTION_REFRESH -> Handler(Looper.getMainLooper()).postDelayed(
                { DebugSurfaces.refresh(context, verify = true) { pending.finish() } },
                SETTLE_MS,
            )
            else -> Reconnect.start(context) { pending.finish() }
        }
    }

    companion object {
        private const val SETTLE_MS = 3_000L
        const val ACTION_RECONNECT = "dev.tailops.companion.adb.RECONNECT"
        const val ACTION_REFRESH = "dev.tailops.companion.adb.REFRESH"
        const val ACTION_TURN_OFF = "dev.tailops.companion.adb.TURN_OFF"
    }
}
