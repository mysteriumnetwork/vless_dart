package network.mysterium.vless_dart

/** What a connect means to the service it reaches. */
internal enum class Accept {
    /** Nothing is live: bring its tunnel up. */
    bringUp,

    /** The live session is the one it asks for. */
    keep,

    /** The live session leaves other apps out of the tunnel than it asks for. */
    end,
}

/**
 * One [VlessVpnService] instance's starts, across a retire.
 *
 * The system's VPN binding can keep a stopped service alive and hand it the
 * next start, which then has to find it as a fresh instance would. Main
 * thread only, so a retire cannot interleave with a start.
 */
internal class StartLedger {
    var inForeground = false

    var sessionAccepted = false
        private set

    /** What the accepted session leaves out: Android fixes that when the tunnel comes up. */
    private var excludedApps = emptySet<String>()

    var lastStartId = -1
        private set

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

    /** Decides on a connect that leaves [apps] out, and records the session if it gets one. */
    fun accept(apps: Set<String>): Accept {
        if (sessionAccepted) {
            return if (apps == excludedApps) Accept.keep else Accept.end
        }
        sessionAccepted = true
        excludedApps = apps
        return Accept.bringUp
    }

    /** The id to stop with: a start queued after it keeps the service running. */
    fun retire(): Int {
        retired = true
        return lastStartId
    }
}
