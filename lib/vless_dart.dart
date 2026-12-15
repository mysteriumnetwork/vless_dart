import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:vless_dart/src/vless_uri.dart';
import 'package:vless_dart/src/xray_config.dart';
import 'package:vless_dart/vpn_statistics.dart';
import 'package:vless_dart/vpn_status.dart';

/// Entry point for controlling a VLESS connection.
///
/// Call [initialize] once before any other method, then [connect] / [disconnect]
/// and observe progress via [statusStream] (or poll [getVPNStatus]). Live
/// traffic counters are available from [tunnelStatistics].
///
/// Supported platforms: iOS and macOS (NetworkExtension), Android
/// (VpnService) and Windows (wintun, via a helper process). The API mirrors
/// `openvpn_dart` method-for-method so the two engines are interchangeable
/// behind a shared repository.
class VlessDart {
  VlessDart();

  static bool get _isApple =>
      defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.macOS;

  static const String _eventChannelVpnStatus = 'id.mysteriumvpn.vless_dart/vpnstatus';
  static const String _methodChannelVpnControl = 'id.mysteriumvpn.vless_dart/vpncontrol';

  static const MethodChannel _channelControl = MethodChannel(_methodChannelVpnControl);

  static const EventChannel _statusChannel = EventChannel(_eventChannelVpnStatus);

  /// Created once: `receiveBroadcastStream()` re-registers the handler on every
  /// call, so a second listener would silently kill the first one's stream.
  static Stream<ConnectionStatus>? _statusStream;

  /// Whether [initialize] has run.
  bool initialized = false;

  /// Prepare the plugin. Required before anything else.
  ///
  /// Both arguments configure the NetworkExtension profile and are required
  /// on iOS and macOS. Android builds its tunnel from the config passed to
  /// [connect] and ignores them.
  Future<void> initialize({String? providerBundleIdentifier, String? localizedDescription}) async {
    assert(
      !_isApple || (providerBundleIdentifier != null && localizedDescription != null),
      'These values are required on iOS and macOS.',
    );

    try {
      await _channelControl.invokeMethod('initialize', <String, dynamic>{
        'providerBundleIdentifier': providerBundleIdentifier,
        'localizedDescription': localizedDescription,
      });
      initialized = true;
    } catch (e) {
      initialized = false;
      throw Exception('Failed to initialize VPN: $e');
    }
  }

  /// Connect to the VPN.
  ///
  /// [config] is the raw `vless://` URI from the API. It is parsed and turned
  /// into an Xray config here, so a malformed or unsupported URI fails before
  /// anything reaches the platform.
  ///
  /// [dnsAddress] names the resolver that answers inside the tunnel, so a
  /// caller offering content filtering can point it at a filtering resolver.
  /// Omitted or empty keeps [XrayConfig.defaultDnsServers].
  ///
  /// Resolves once the tunnel has been *requested to start*, not once it is
  /// connected. Progress and failures arrive via [statusStream].
  Future<void> connect(String config, {String? dnsAddress}) async {
    if (!initialized) {
      throw StateError('VlessDart must be initialized before connecting');
    }

    final xray = _xrayConfig(config, dnsAddress);

    try {
      await _channelControl.invokeMethod('connect', <String, dynamic>{'config': xray});
    } on PlatformException catch (e) {
      throw ArgumentError('Failed to connect VPN: ${e.message}');
    }
  }

  /// Moves a connected tunnel to the server in [config] without taking it
  /// down, so nothing leaves by the device's own address on the way. For a
  /// location change that lands on another server.
  ///
  /// [config] and [dnsAddress] are as for [connect]. Unlike [connect], this
  /// resolves only once the new server carries traffic.
  ///
  /// Returns false when the tunnel cannot be moved in place (Linux, or an Apple
  /// extension built before the switch): disconnect and connect instead. Throws
  /// when the move was tried and
  /// failed; the tunnel is then still up but carries nothing, and the caller
  /// disconnects or connects again.
  Future<bool> switchServer(String config, {String? dnsAddress}) async {
    if (!initialized) {
      throw StateError('VlessDart must be initialized before switching servers');
    }

    final xray = _xrayConfig(config, dnsAddress);

    try {
      final switched = await _channelControl.invokeMethod<bool>('switchServer', <String, dynamic>{
        'config': xray,
      });
      return switched ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      throw Exception('switchServer failed: ${e.message}');
    }
  }

  /// Parsed here so a malformed or unsupported URI fails before anything
  /// reaches the platform.
  static String _xrayConfig(String config, String? dnsAddress) => jsonEncode(
    XrayConfig.build(
      VlessUri.parse(config),
      dnsServers: dnsAddress == null ? XrayConfig.defaultDnsServers : <String>[dnsAddress],
    ),
  );

  /// Disconnect from the VPN.
  ///
  /// Awaitable so a failure surfaces to the caller; dropping the future turned
  /// one into an unhandled async error.
  Future<void> disconnect() async {
    try {
      await _channelControl.invokeMethod('disconnect');
    } on PlatformException catch (e) {
      throw Exception('disconnect failed: ${e.message}');
    }
  }

  /// Whether the tunnel is currently up.
  Future<bool> isConnected() async =>
      getVPNStatus().then((ConnectionStatus value) => value == ConnectionStatus.connected);

  /// Latest connection status.
  ///
  /// Shares [_strToStatus] with [statusStream] so a polled read and a streamed
  /// one can never disagree about the same wire value.
  Future<ConnectionStatus> getVPNStatus() async {
    final String? status = await _channelControl.invokeMethod('status');
    return _strToStatus(status);
  }

  /// Cumulative traffic statistics for the current session.
  ///
  /// Returns null when unavailable. Counters come from the tun2socks bridge in
  /// the tunnel provider, so they measure what actually crossed the tunnel.
  Future<VPNStatistics?> tunnelStatistics() async {
    try {
      final dynamic result = await _channelControl.invokeMethod('tunnelStatistics');
      if (result is! String || result.isEmpty) {
        return null;
      }
      return VPNStatistics.fromJson(jsonDecode(result) as Map<String, dynamic>);
    } on PlatformException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Status updates for the lifetime of the connection.
  Stream<ConnectionStatus> statusStream() => _statusStream ??= _statusChannel
      .receiveBroadcastStream()
      .cast<String>()
      .map(_strToStatus)
      .distinct()
      .asBroadcastStream();

  /// Whether a NetworkExtension tunnel configuration already exists.
  Future<bool> checkTunnelConfiguration() async {
    try {
      final dynamic result = await _channelControl.invokeMethod('checkTunnelConfiguration');
      return result == true;
    } on PlatformException catch (e) {
      throw Exception('checkTunnelConfiguration failed: ${e.message}');
    }
  }

  /// Remove the saved NetworkExtension tunnel configuration.
  Future<void> removeTunnelConfiguration() async {
    try {
      await _channelControl.invokeMethod('removeTunnelConfiguration');
    } on PlatformException catch (e) {
      throw Exception('removeTunnelConfiguration failed: ${e.message}');
    }
  }

  /// Create the NetworkExtension tunnel configuration before connecting.
  Future<void> setupTunnel() async {
    try {
      await _channelControl.invokeMethod('setupTunnel');
    } on PlatformException catch (e) {
      throw Exception('setupTunnel failed: ${e.message}');
    }
  }

  static ConnectionStatus _strToStatus(String? status) {
    final normalized = status?.trim().toLowerCase();
    if (normalized == null ||
        normalized.isEmpty ||
        normalized == 'idle' ||
        normalized == 'invalid') {
      return ConnectionStatus.disconnected;
    }
    return ConnectionStatus.fromString(normalized);
  }
}
