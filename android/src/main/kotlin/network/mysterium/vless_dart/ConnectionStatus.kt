package network.mysterium.vless_dart

/**
 * Connection lifecycle states.
 *
 * Names MUST match `lib/vpn_status.dart` exactly — they cross the event
 * channel as `status.name` and are matched there by string.
 */
enum class ConnectionStatus {
    connecting,
    connected,
    disconnecting,
    disconnected,
    unknown,
}

/** A status, and why the start or session that ended in it failed. */
data class StatusUpdate(val status: ConnectionStatus, val failure: String? = null)
