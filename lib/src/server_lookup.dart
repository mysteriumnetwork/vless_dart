import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Finds the VLESS server when the system resolver cannot.
///
/// A network that blocks the server's domain by DNS answers nothing for it,
/// or an address nobody can dial, so the connect fails before any tunnel
/// exists. Two public DNS-over-HTTPS resolvers, reached by address so blocking
/// a name cannot stop them, are asked instead. They are asked only then: a
/// name the system resolves is left for the platform, which knows its own
/// network (NAT64 included).
class ServerLookup {
  ServerLookup({
    Future<List<InternetAddress>> Function(String host)? lookup,
    Future<String> Function(Uri url)? fetch,
    bool? ipv6Dialable,
    this.timeout = const Duration(seconds: 3),
  }) : _lookup = lookup ?? InternetAddress.lookup,
       _fetch = fetch ?? ((url) => _get(url, timeout)),
       _ipv6Dialable = ipv6Dialable ?? (Platform.isIOS || Platform.isMacOS);

  final Future<List<InternetAddress>> Function(String host) _lookup;
  final Future<String> Function(Uri url) _fetch;

  /// Android and Windows dial the server over IPv4 only; Apple also takes an
  /// IPv6 answer, which is all an IPv6-only network with NAT64 gives.
  final bool _ipv6Dialable;

  /// How long the system resolver gets, then each DNS-over-HTTPS resolver.
  final Duration timeout;

  static final _resolvers = [
    Uri.parse('https://1.1.1.1/dns-query'),
    Uri.parse('https://8.8.8.8/resolve'),
  ];

  /// [host], or an IPv4 address for it when only DNS-over-HTTPS has one.
  Future<String> addressFor(String host) async {
    try {
      final dialed = _dialed(await _lookup(host).timeout(timeout));
      if (dialed != null && _dialable(dialed)) {
        return host;
      }
    } on SocketException {
      // Blocked or not, the resolvers below decide.
    } on TimeoutException {
      // As above: a resolver this slow is as good as none.
    }
    final answers = Stream.fromFutures(_resolvers.map((resolver) => _ask(resolver, host)));
    // Unresolved here too: the platform fails on the name with its own message.
    return await answers.firstWhere((answer) => answer != null, orElse: () => null) ?? host;
  }

  /// The answer the platform dials: its first IPv4 one, else on Apple its first IPv6 one.
  InternetAddress? _dialed(List<InternetAddress> answers) =>
      answers.where((address) => address.type == InternetAddressType.IPv4).firstOrNull ??
      (_ipv6Dialable ? answers.firstOrNull : null);

  /// False for the sinkhole answers a blocking resolver gives.
  bool _dialable(InternetAddress address) =>
      !address.isLoopback &&
      address.rawAddress.any((byte) => byte != 0) &&
      (address.type == InternetAddressType.IPv4 || _ipv6Dialable);

  Future<String?> _ask(Uri resolver, String host) async {
    try {
      final url = resolver.replace(queryParameters: {'name': host, 'type': 'A'});
      final reply = jsonDecode(await _fetch(url).timeout(timeout)) as Map<String, dynamic>;
      if (reply['Status'] != 0) {
        return null;
      }
      for (final record in (reply['Answer'] as List).cast<Map<String, dynamic>>()) {
        final address = InternetAddress.tryParse('${record['data']}');
        if (record['type'] == 1 &&
            address?.type == InternetAddressType.IPv4 &&
            _dialable(address!)) {
          return address.address;
        }
      }
      return null;
    } catch (_) {
      // Best effort: an unanswered fallback leaves the connect as it was.
      return null;
    }
  }

  static Future<String> _get(Uri url, Duration timeout) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      // Timed out here, not only by the caller, so the client below is closed.
      return await _read(client, url).timeout(timeout);
    } finally {
      client.close(force: true);
    }
  }

  static Future<String> _read(HttpClient client, Uri url) async {
    final request = await client.getUrl(url);
    request.headers.set(HttpHeaders.acceptHeader, 'application/dns-json');
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('status ${response.statusCode}', uri: url);
    }
    return response.transform(utf8.decoder).join();
  }
}
