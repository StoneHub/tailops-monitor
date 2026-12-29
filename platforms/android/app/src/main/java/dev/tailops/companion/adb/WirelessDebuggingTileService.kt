package dev.tailops.companion.adb

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import dev.tailops.companion.R
import dev.tailops.companion.ui.MainActivity

/** Turns wireless debugging on or off, and shows its port. The manifest leaves it out before Android 11. */
class WirelessDebuggingTileService : TileService() {

    private var listening = false

    override fun onStartListening() {
        super.onStartListening()
        listening = true
        val debugging = WirelessDebugging(this)
        render(debugging.state())
        if (debugging.isOn()) {
            PortFinder(this).findAsync { if (listening) render(debugging.state()) }
        }
    }

    override fun onStopListening() {
        listening = false
        super.onStopListening()
    }

    override fun onClick() {
        super.onClick()
        val debugging = WirelessDebugging(this)
        when {
            // Without the grant (even if debugging was turned on in Settings), setup explains the fix.
            !debugging.canWriteSecureSettings() || !debugging.developerOptionsOn() -> openSetup()
            else -> {
                qsTile?.apply {
                    state = Tile.STATE_UNAVAILABLE
                    updateTile()
                }
                val done = { if (listening) render(debugging.state()) }
                // Turning off a service that is not answering would only cost a second tap.
                if (debugging.state() == DebugState.NotAnswering) {
                    Reconnect.start(this, done)
                } else {
                    DebugSurfaces.toggle(this, done)
                }
            }
        }
    }

    @SuppressLint("StartActivityAndCollapseDeprecated")
    private fun openSetup() {
        val intent = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startActivityAndCollapse(
                PendingIntent.getActivity(this, 0, intent, PendingIntent.FLAG_IMMUTABLE),
            )
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }

    private fun render(state: DebugState) {
        val tile = qsTile ?: return
        val text = shortText(state)
        tile.state = when {
            state == DebugState.Reconnecting -> Tile.STATE_UNAVAILABLE
            state.isOn -> Tile.STATE_ACTIVE
            else -> Tile.STATE_INACTIVE
        }
        tile.label = getString(R.string.tile_label)
        tile.subtitle = text
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) tile.stateDescription = text
        tile.icon = Icon.createWithResource(
            this,
            if (state.needsSetup) R.drawable.ic_adb_locked else R.drawable.ic_adb_wifi,
        )
        tile.updateTile()
    }

    private fun shortText(state: DebugState): String = when (state) {
        DebugState.NeedsPermission -> getString(R.string.state_needs_permission)
        DebugState.DeveloperOptionsOff -> getString(R.string.state_dev_options_off)
        DebugState.Off -> getString(R.string.tile_state_off)
        DebugState.Reconnecting -> getString(R.string.state_reconnecting)
        DebugState.NotAnswering -> getString(R.string.state_not_answering)
        DebugState.WaitingForWifi -> getString(R.string.state_waiting_for_wifi)
        is DebugState.On -> state.endpoint?.let { getString(R.string.tile_state_on_port, it.port) }
            ?: getString(R.string.tile_state_on)
    }
}
