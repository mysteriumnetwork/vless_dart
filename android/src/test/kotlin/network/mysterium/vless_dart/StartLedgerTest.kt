package network.mysterium.vless_dart

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class StartLedgerTest {

    /**
     * The system's VPN binding can keep a stopped service alive and hand it the
     * next connect. Skipping startForeground there crashed `:vless` with
     * ForegroundServiceDidNotStartInTimeException.
     */
    @Test
    fun `a start after retire begins afresh`() {
        val ledger = live()
        ledger.retire()

        assertTrue(ledger.begin(2))
        assertFalse(ledger.inForeground)
        assertFalse(ledger.sessionAccepted)
    }

    @Test
    fun `a start on a live instance keeps its state`() {
        val ledger = live()

        assertFalse(ledger.begin(2))
        assertTrue(ledger.inForeground)
        assertTrue(ledger.sessionAccepted)
    }

    @Test
    fun `only the first start after retire begins afresh`() {
        val ledger = live()
        ledger.retire()
        ledger.begin(2)
        ledger.inForeground = true
        ledger.sessionAccepted = true

        assertFalse(ledger.begin(3))
        assertTrue(ledger.sessionAccepted)
    }

    /** A start Android queued after this id keeps the service alive to run. */
    @Test
    fun `retire stops at the last start delivered`() {
        val ledger = StartLedger()
        ledger.begin(3)

        assertEquals(3, ledger.retire())
    }

    @Test
    fun `retire before any start stops unconditionally`() {
        assertEquals(-1, StartLedger().retire())
    }

    private fun live() = StartLedger().apply {
        begin(1)
        inForeground = true
        sessionAccepted = true
    }
}
