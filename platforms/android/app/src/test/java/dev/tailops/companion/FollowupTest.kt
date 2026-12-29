package dev.tailops.companion

import dev.tailops.companion.adb.DebugState
import dev.tailops.companion.adb.Endpoint
import dev.tailops.companion.adb.Followup
import dev.tailops.companion.adb.followup
import dev.tailops.companion.adb.whileChecking
import org.junit.Assert.assertEquals
import org.junit.Test

class FollowupTest {

    @Test
    fun shouldCheckAgain_whenWifiReturns_evenIfAPortWasRemembered() {
        val remembered = Endpoint("192.0.2.10", 37001)
        assertEquals(Followup.WAIT_FOR_WIFI, state(onWifi = false, endpoint = remembered).followup())
        val checking = state(onWifi = true, endpoint = remembered).whileChecking(verify = true)
        assertEquals(DebugState.On(null), checking)
        assertEquals(Followup.FIND_PORT, checking.followup())

        val found = state(onWifi = true, endpoint = Endpoint("192.0.2.10", 37002))
        assertEquals(found, found.whileChecking(verify = false))
        assertEquals(Followup.NONE, found.followup())
    }

    @Test
    fun shouldWaitAgain_whenWifiDropsBeforeTheCheck() {
        assertEquals(Followup.WAIT_FOR_WIFI, state(onWifi = false).whileChecking(true).followup())
        assertEquals(Followup.FIND_PORT, state(onWifi = true).whileChecking(true).followup())
    }

    @Test
    fun shouldDoNothing_whenOffReconnectingOrNotSetUp() {
        listOf(
            DebugState.Off,
            DebugState.Reconnecting,
            DebugState.NeedsPermission,
            DebugState.DeveloperOptionsOff,
        ).forEach { assertEquals(Followup.NONE, it.whileChecking(true).followup()) }
    }

    private fun state(onWifi: Boolean, endpoint: Endpoint? = null): DebugState = DebugState.from(
        canWriteSecureSettings = true,
        developerOptionsOn = true,
        wirelessDebuggingOn = true,
        endpoint = endpoint,
        onWifi = onWifi,
    )
}
