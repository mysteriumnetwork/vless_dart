import Foundation
import NetworkExtension
import os

#if os(iOS)
    import Flutter
#elseif os(macOS)
    import FlutterMacOS
#endif

/// Mirrors `TunnelProviderMessages.stats` in vless_tunnel_support.
///
/// Deliberately duplicated rather than imported: the plugin runs in the app
/// process, and importing the support module would pull the Xray core — and a
/// second Go runtime — in alongside WireGuard's, which fails to link.
private let vlessStatsProviderMessage = "VLESS_STATS"

/// Owns the `NETunnelProviderManager` lifecycle.
///
/// Adapted from `openvpn_dart`'s `VPNUtils`. The differences are deliberate:
/// the server address is read out of the Xray JSON rather than an `.ovpn`
/// `remote` line, and `.reasserting` maps to `connecting` so a provider that is
/// up but not yet forwarding never shows as connected.
class VPNUtils {
    var providerManager: NETunnelProviderManager?
    var providerBundleIdentifier: String?
    var localizedDescription: String?
    var status: FlutterEventSink?
    private var vpnStatusObserver: NSObjectProtocol?
    private var observedConnection: NEVPNConnection?

    /// The last status seen, so a drop is told from a repeat. Main queue only, like the observer.
    private var lastStatus = NEVPNStatus.invalid

    /// The drop whose reason is being read; its `disconnected` waits for it. Main queue only.
    private var pendingDrop: Int?
    private var drops = 0

    /// The generation the session began at, so a stopped one's late `disconnected` is no drop.
    private var sessionGeneration = 0
    /// The last error when the session came up; a drop that reads it again had none of its own.
    private var errorWhenUp: String?

    /// Invalidates a connect that is still settling its preferences or waiting
    /// on a retry. Without it a stop issued inside that window is a no-op on a
    /// connection that has not started yet, and the tunnel comes up afterwards.
    private var connectGeneration = 0
    private let connectGenerationLock = NSLock()
    /// The generation the last connect began at; a stop since has moved past it.
    private var connectStarted = 0

    /// NE completion handlers arrive on an unspecified queue, so the counter is
    /// guarded rather than confined to one.
    private func beginConnect() -> Int {
        connectGenerationLock.lock()
        defer { connectGenerationLock.unlock() }
        connectGeneration += 1
        connectStarted = connectGeneration
        return connectGeneration
    }

    /// The current generation, if nothing asked for a stop since the last connect began.
    private func unstoppedGeneration() -> Int? {
        connectGenerationLock.lock()
        defer { connectGenerationLock.unlock() }
        return connectGeneration == connectStarted ? connectGeneration : nil
    }

    private func cancelPendingConnect() {
        connectGenerationLock.lock()
        defer { connectGenerationLock.unlock() }
        connectGeneration += 1
    }

    private func currentGeneration() -> Int {
        connectGenerationLock.lock()
        defer { connectGenerationLock.unlock() }
        return connectGeneration
    }

    private func isCurrentConnect(_ generation: Int) -> Bool {
        connectGenerationLock.lock()
        defer { connectGenerationLock.unlock() }
        return connectGeneration == generation
    }

    /// Picks only our own manager. The host app also has WireGuard and OpenVPN
    /// configurations, and adopting one of those would make `configureVPN`
    /// overwrite another protocol's saved profile.
    private func ours(_ managers: [NETunnelProviderManager]?) -> NETunnelProviderManager? {
        guard let bundleId = providerBundleIdentifier else { return nil }
        return managers?.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                .providerBundleIdentifier == bundleId
        }
    }

    func loadProviderManager(completion: @escaping (Error?) -> Void) {
        NETunnelProviderManager.loadAllFromPreferences { managers, error in
            if let error {
                completion(error)
            } else {
                self.providerManager = self.ours(managers)
                // Observe from here, not from connect: a relaunch over a live
                // tunnel, or a change made in Settings, must still report status.
                self.observeStatus()
                completion(nil)
            }
        }
    }

    func currentStatus() -> String {
        guard let manager = providerManager else { return "disconnected" }
        return Self.string(from: manager.connection.status)
    }

    /// A provider that has started but is not yet forwarding sets `reasserting`,
    /// so mapping it to `connecting` is what keeps the UI honest — see the
    /// design spec, §9.
    private static func string(from status: NEVPNStatus) -> String {
        switch status {
        case .connected: return "connected"
        case .connecting, .reasserting: return "connecting"
        case .disconnecting: return "disconnecting"
        case .disconnected, .invalid: return "disconnected"
        @unknown default: return "unknown"
        }
    }

    func checkTunnelConfiguration(result: @escaping (NETunnelProviderManager?) -> Void) {
        guard let bundleId = providerBundleIdentifier else {
            result(nil)
            return
        }
        Task {
            do {
                let managers = try await NETunnelProviderManager.loadAllFromPreferences()
                let existing = managers.first {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                        .providerBundleIdentifier == bundleId
                }
                if let existing {
                    self.providerManager = existing
                    self.observeStatus()
                }
                result(existing)
            } catch {
                result(nil)
            }
        }
    }

    func setupTunnel(completion: @escaping (Error?) -> Void) {
        checkTunnelConfiguration { existing in
            if let existing {
                self.providerManager = existing
                completion(nil)
                return
            }

            guard let bundleId = self.providerBundleIdentifier else {
                completion(Self.error(-1, "providerBundleIdentifier not set"))
                return
            }

            let manager = NETunnelProviderManager()
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = bundleId
            proto.serverAddress = "127.0.0.1"
            proto.disconnectOnSleep = false

            manager.protocolConfiguration = proto
            manager.localizedDescription = self.localizedDescription
            manager.isEnabled = true

            manager.saveToPreferences { saveError in
                if let saveError {
                    completion(saveError)
                    return
                }
                NETunnelProviderManager.loadAllFromPreferences { managers, error in
                    if let error {
                        completion(error)
                        return
                    }
                    self.providerManager = self.ours(managers) ?? manager
                    self.observeStatus()
                    completion(nil)
                }
            }
        }
    }

    func configureVPN(config: String, completion: @escaping (Error?) -> Void) {
        guard let manager = providerManager else {
            completion(Self.error(-10, "Tunnel not initialized. Call setupTunnel first."))
            return
        }
        guard let configData = config.data(using: .utf8) else {
            completion(Self.error(-1, "Failed to encode Xray config"))
            return
        }

        let generation = beginConnect()

        manager.loadFromPreferences { [weak self] error in
            guard let self else { return }
            if let error {
                completion(error)
                return
            }
            guard self.isCurrentConnect(generation) else {
                completion(Self.connectCancelled)
                return
            }

            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = self.providerBundleIdentifier
            proto.serverAddress = Self.serverAddress(fromXrayConfig: configData)
            proto.disconnectOnSleep = false
            proto.providerConfiguration = ["config": configData]

            manager.protocolConfiguration = proto
            manager.localizedDescription = self.localizedDescription
            manager.isEnabled = true

            manager.saveToPreferences { saveError in
                if let saveError {
                    completion(saveError)
                    return
                }
                // saveToPreferences is not fully settled when its completion
                // fires; starting immediately races it.
                self.startTunnel(
                    on: manager,
                    attempt: 0,
                    generation: generation,
                    completion: completion
                )
            }
        }
    }

    /// Starts the tunnel, reloading preferences and retrying while the save is
    /// still settling.
    ///
    /// Replaces a fixed delay before the first attempt, which was simultaneously
    /// too long on a warm device — half a second added to every connect — and
    /// too short on a cold or loaded one, where it surfaced as "Failed to start
    /// VPN" and a connect the user had to tap twice.
    private func startTunnel(
        on manager: NETunnelProviderManager,
        attempt: Int,
        generation: Int,
        completion: @escaping (Error?) -> Void
    ) {
        guard isCurrentConnect(generation) else {
            completion(Self.connectCancelled)
            return
        }
        do {
            try manager.connection.startVPNTunnel(options: [:])
            observeStatus()
            completion(nil)
        } catch {
            guard attempt + 1 < Self.startAttemptLimit, Self.isUnsettledConfiguration(error) else {
                stopVPN()
                completion(error)
                return
            }
            // Best effort: a failed reload still leaves the retry worth taking,
            // and the start error is the one worth reporting if they run out.
            manager.loadFromPreferences { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.startRetryDelay) {
                    self.startTunnel(
                        on: manager,
                        attempt: attempt + 1,
                        generation: generation,
                        completion: completion
                    )
                }
            }
        }
    }

    /// Bounded at roughly 0.45 s total, well under the old unconditional 0.5 s.
    static let startAttemptLimit = 4
    static let startRetryDelay: TimeInterval = 0.15

    /// The NEVPNError cases that mean the saved configuration has not landed
    /// yet, as opposed to a configuration that is actually wrong.
    static func isUnsettledConfiguration(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == NEVPNErrorDomain else { return false }
        return error.code == NEVPNError.configurationInvalid.rawValue
            || error.code == NEVPNError.configurationStale.rawValue
    }

    /// Asks the extension for its byte counters. Hands back nil when the tunnel
    /// is down, the extension declines, or it never answers.
    func tunnelStatistics(completion: @escaping (String?) -> Void) {
        guard let session = providerManager?.connection as? NETunnelProviderSession,
              session.status == .connected
        else {
            completion(nil)
            return
        }

        // Both the reply and the timeout hop to the main queue, so this flag is
        // only ever touched there — a FlutterResult must not be called twice.
        var didRespond = false
        var timeout: DispatchWorkItem?
        let respond: (String?) -> Void = { json in
            DispatchQueue.main.async {
                guard !didRespond else { return }
                didRespond = true
                // cancel() alone leaves the work item — and through it this
                // closure and the completion — retained, so drop the reference.
                timeout?.cancel()
                timeout = nil
                completion(json)
            }
        }
        timeout = DispatchWorkItem { respond(nil) }

        do {
            try session.sendProviderMessage(Data(vlessStatsProviderMessage.utf8)) { response in
                respond(response.flatMap { String(data: $0, encoding: .utf8) })
            }
            // An extension that never replies would otherwise leave the Dart
            // future pending forever and stall the caller's poll loop.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: timeout!)
        } catch {
            respond(nil)
        }
    }

    func stopVPN() {
        cancelPendingConnect()
        providerManager?.connection.stopVPNTunnel()
    }

    func removeTunnelConfiguration(completion: @escaping (Error?) -> Void) {
        cancelPendingConnect()
        guard let manager = providerManager else {
            // Reporting success here would claim a removal that never happened.
            completion(Self.error(-11, "No tunnel configuration to remove"))
            return
        }
        manager.removeFromPreferences { error in
            if error == nil {
                self.providerManager = nil
            }
            completion(error)
        }
    }

    /// Shown in the system VPN settings. Read from the VLESS outbound so it
    /// names the real server rather than a placeholder.
    private static func serverAddress(fromXrayConfig data: Data) -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outbounds = root["outbounds"] as? [[String: Any]],
              let proxy = outbounds.first(where: { $0["tag"] as? String == "proxy" }),
              let settings = proxy["settings"] as? [String: Any],
              let vnext = (settings["vnext"] as? [[String: Any]])?.first,
              let address = vnext["address"] as? String
        else {
            return "127.0.0.1"
        }
        return address
    }

    /// Reported to a connect that a stop or removal overtook.
    static let connectCancelled = error(-12, "Connect cancelled")

    private static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "VlessDart", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func observeStatus() {
        let connection = providerManager?.connection
        guard connection !== observedConnection else { return }
        if let observer = vpnStatusObserver {
            NotificationCenter.default.removeObserver(observer)
            vpnStatusObserver = nil
        }
        observedConnection = connection
        guard let connection else { return }
        vpnStatusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: connection,
            queue: .main
        ) { [weak self] _ in
            self?.statusChanged()
        }
        // A tunnel found running is the baseline, or its first drop would read as a repeat.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lastStatus = connection.status
            self.sessionGeneration = self.currentGeneration()
            if connection.status == .connected, #available(iOS 16.0, *) {
                self.recordErrorWhenUp(of: connection)
            }
        }
    }

    private func statusChanged() {
        let connection = providerManager?.connection
        let raw = connection?.status ?? .invalid
        let current = Self.string(from: raw)
        os_log("[VPNUTILS] status: %@", current)

        let dropped = raw == .disconnected
            && [.connecting, .connected, .reasserting, .disconnecting].contains(lastStatus)
        if raw == .connecting, lastStatus != .connecting {
            sessionGeneration = currentGeneration()
            errorWhenUp = nil
        }
        if raw == .connected, lastStatus != .connected, let connection, #available(iOS 16.0, *) {
            recordErrorWhenUp(of: connection)
        }
        lastStatus = raw
        if let held = pendingDrop {
            // A repeat waits for the reason; a newer status sends the held `disconnected` first.
            if raw == .disconnected { return }
            releaseDrop(held)
        }
        guard dropped, let generation = unstoppedGeneration(), generation == sessionGeneration,
              let connection, #available(iOS 16.0, *)
        else {
            status?(current)
            return
        }
        drops += 1
        let drop = drops
        pendingDrop = drop
        reportDrop(drop, of: connection, generation: generation)
        // Sent anyway if the reason never comes, or Dart would show the tunnel up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.releaseDrop(drop)
        }
    }

    /// Sends why a tunnel nobody stopped went down, then its `disconnected`.
    @available(iOS 16.0, *)
    private func reportDrop(_ drop: Int, of connection: NEVPNConnection, generation: Int) {
        connection.fetchLastDisconnectError { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.pendingDrop == drop else { return }
                // Not once back up, after a connect or stop that would own it, or from before.
                if let error, connection.status == .disconnected,
                   self.isCurrentConnect(generation),
                   Self.fingerprint(error) != self.errorWhenUp {
                    os_log("[VPNUTILS] tunnel down: %@", error.localizedDescription)
                    self.status?(FlutterError(
                        code: "core_error", message: error.localizedDescription, details: nil
                    ))
                }
                self.releaseDrop(drop)
            }
        }
    }

    /// Sends the held `disconnected` of [drop], once.
    private func releaseDrop(_ drop: Int) {
        guard pendingDrop == drop else { return }
        pendingDrop = nil
        status?(Self.string(from: .disconnected))
    }

    /// The last error outlives the session, so a stop without one would read it as its reason.
    @available(iOS 16.0, *)
    private func recordErrorWhenUp(of connection: NEVPNConnection) {
        let session = sessionGeneration
        connection.fetchLastDisconnectError { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.sessionGeneration == session else { return }
                self.errorWhenUp = error.map(Self.fingerprint)
            }
        }
    }

    private static func fingerprint(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.domain)|\(error.code)|\(error.localizedDescription)"
    }
}
