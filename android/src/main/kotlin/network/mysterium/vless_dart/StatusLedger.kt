package network.mysterium.vless_dart

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * What the plugin's process knows of the tunnel: the core's last word, and what
 * it means when the core's process dies without one.
 *
 * Written from the main thread and from the one that connects.
 */
internal class StatusLedger {
    private val flow = MutableStateFlow(StatusUpdate(ConnectionStatus.disconnected))
    val updates: StateFlow<StatusUpdate> = flow.asStateFlow()

    private var starts = 0

    /** The start that no core has said anything about yet. */
    private var unanswered: Int? = null

    /** A start is on its way. `connecting` is assumed until the core says so itself. */
    @Synchronized
    fun startSent() {
        unanswered = ++starts
        flow.value = StatusUpdate(ConnectionStatus.connecting)
    }

    /** The core has spoken. */
    @Synchronized
    fun heard(update: StatusUpdate) {
        unanswered = null
        flow.value = update
    }

    /**
     * The core's process died. That ends the session it had, except for a start
     * it had not taken: the system hands that one to the next process.
     *
     * Returns such a start, for [giveUp], or null when there is none.
     */
    @Synchronized
    fun coreDied(reason: String): Int? {
        if (unanswered == null) {
            lost(reason)
        }
        return unanswered
    }

    /**
     * Ends a start that no core has taken by now, unless a later one replaced it.
     * [callOff] comes first: once the failure is out, the next start may follow.
     */
    @Synchronized
    fun giveUp(start: Int, reason: String, callOff: () -> Unit) {
        if (unanswered == start) {
            callOff()
            lost(reason)
        }
    }

    /** The tunnel is gone, or never came, and no core is left to say so. */
    @Synchronized
    fun lost(reason: String?) {
        unanswered = null
        if (flow.value.status != ConnectionStatus.disconnected) {
            flow.value = StatusUpdate(ConnectionStatus.disconnected, reason)
        }
    }
}
