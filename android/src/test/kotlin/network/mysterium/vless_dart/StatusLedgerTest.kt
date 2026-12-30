package network.mysterium.vless_dart

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.fail

class StatusLedgerTest {
    private val ledger = StatusLedger()
    private val now get() = ledger.updates.value

    /**
     * Until Android 11 the system may end the idle process of the previous
     * session just as a start arrives for it, and hands that start to the next
     * one. The app reported a failed connect, and a second later the tunnel
     * was up behind it.
     */
    @Test
    fun `a start outlives a core that dies before taking it`() {
        ledger.startSent()

        assertNotNull(ledger.coreDied(DIED))
        assertEquals(StatusUpdate(ConnectionStatus.connecting), now)

        ledger.heard(StatusUpdate(ConnectionStatus.connecting))
        ledger.heard(StatusUpdate(ConnectionStatus.connected))
        assertEquals(StatusUpdate(ConnectionStatus.connected), now)
    }

    @Test
    fun `a start that no core takes fails with its reason`() {
        ledger.startSent()
        val start = assertNotNull(ledger.coreDied(DIED))

        var calledOffIn: ConnectionStatus? = null
        ledger.giveUp(start, DIED) { calledOffIn = now.status }

        assertEquals(StatusUpdate(ConnectionStatus.disconnected, DIED), now)
        assertEquals(ConnectionStatus.connecting, calledOffIn, "a new start could have been called off")
    }

    /** As when every process the system starts for it crashes. */
    @Test
    fun `the first limit counts when the next cores die as well`() {
        ledger.startSent()
        val start = assertNotNull(ledger.coreDied(DIED))

        assertEquals(start, ledger.coreDied(DIED))
        ledger.giveUp(start, DIED) {}
        assertNotGivenUp(start)
        assertEquals(StatusUpdate(ConnectionStatus.disconnected, DIED), now)
    }

    @Test
    fun `a start the next core took is not given up`() {
        ledger.startSent()
        val start = assertNotNull(ledger.coreDied(DIED))
        ledger.heard(StatusUpdate(ConnectionStatus.connecting))

        assertNotGivenUp(start)
        assertEquals(StatusUpdate(ConnectionStatus.connecting), now)
    }

    @Test
    fun `the limit of one start does not end a later one`() {
        ledger.startSent()
        val start = assertNotNull(ledger.coreDied(DIED))
        ledger.heard(StatusUpdate(ConnectionStatus.disconnected))
        ledger.startSent()

        assertNotGivenUp(start)
        assertEquals(StatusUpdate(ConnectionStatus.connecting), now)
    }

    /** The system has dropped the start for good: there is no next core to wait for. */
    @Test
    fun `a start the system gives up on fails at once`() {
        ledger.startSent()
        val start = assertNotNull(ledger.coreDied(DIED))

        ledger.lost("service gone")

        assertEquals(StatusUpdate(ConnectionStatus.disconnected, "service gone"), now)
        assertNotGivenUp(start)
    }

    @Test
    fun `a core that dies after taking the start is a failed start`() {
        ledger.startSent()
        ledger.heard(StatusUpdate(ConnectionStatus.connecting))

        assertNull(ledger.coreDied(DIED))
        assertEquals(StatusUpdate(ConnectionStatus.disconnected, DIED), now)
    }

    @Test
    fun `a core that dies while connected is a lost tunnel`() {
        ledger.startSent()
        ledger.heard(StatusUpdate(ConnectionStatus.connected))

        assertNull(ledger.coreDied(DIED))
        assertEquals(StatusUpdate(ConnectionStatus.disconnected, DIED), now)
    }

    /** A tunnel that was up before this process, which sent no start for it. */
    @Test
    fun `a core that dies in a session found running is a lost tunnel`() {
        ledger.heard(StatusUpdate(ConnectionStatus.connected))

        assertNull(ledger.coreDied(DIED))
        assertEquals(StatusUpdate(ConnectionStatus.disconnected, DIED), now)
    }

    @Test
    fun `a start the core fails keeps the core's reason`() {
        val failed = StatusUpdate(ConnectionStatus.disconnected, "probe: timeout")
        ledger.startSent()
        ledger.heard(StatusUpdate(ConnectionStatus.connecting))
        ledger.heard(failed)

        // The process ends some time later, with nothing to lose any more.
        assertNull(ledger.coreDied(DIED))
        assertEquals(failed, now)
    }

    @Test
    fun `a start the system refuses ends disconnected`() {
        ledger.startSent()
        ledger.lost(null)

        assertEquals(StatusUpdate(ConnectionStatus.disconnected), now)
        assertNull(ledger.coreDied(DIED))
    }

    private fun assertNotGivenUp(start: Int) {
        val before = now
        ledger.giveUp(start, "too late") { fail("called off") }
        assertEquals(before, now)
    }

    private companion object {
        const val DIED = "core process died"
    }
}
