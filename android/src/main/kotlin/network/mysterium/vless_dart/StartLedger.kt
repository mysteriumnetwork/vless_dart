package network.mysterium.vless_dart

/**
 * One [VlessVpnService] instance's starts, across a retire.
 *
 * The system's VPN binding can keep a stopped service alive and hand it the
 * next start, which then has to find it as a fresh instance would.
 */
internal class StartLedger {
    /** Main thread only. */
    var inForeground = false

    /** Main thread only. */
    var sessionAccepted = false

    @Volatile
    var lastStartId = -1
        private set

    @Volatile
    private var retired = false

    /** Records a start; true when it reached a retired instance and reset it. */
    fun begin(startId: Int): Boolean {
        lastStartId = startId
        if (!retired) {
            return false
        }
        retired = false
        inForeground = false
        sessionAccepted = false
        return true
    }

    /** The id to stop with: a start queued after it keeps the service running. */
    fun retire(): Int {
        retired = true
        return lastStartId
    }
}
