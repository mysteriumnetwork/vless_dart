import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vless_dart/src/server_lookup.dart';

const host = 'supervpn-us-102.mysterium.network';
const exitIp = '5.161.113.101';

String answer(List<Map<String, Object>> records, {int status = 0}) =>
    jsonEncode({'Status': status, 'Answer': records});

final found = answer([
  {'type': 1, 'data': exitIp},
]);

Future<List<InternetAddress>> unresolved(String host) =>
    throw const SocketException('Failed host lookup');

Never unexpected(Object _) => throw StateError('not expected to be called');

void main() {
  test('a name the system resolves is left for the platform to resolve', () async {
    final lookup = ServerLookup(lookup: (_) async => [InternetAddress(exitIp)], fetch: unexpected);
    expect(await lookup.addressFor(host), host);
  });

  test('a name the system cannot resolve gets an IPv4 address over HTTPS', () async {
    final asked = <Uri>[];
    final lookup = ServerLookup(
      lookup: unresolved,
      fetch: (url) async {
        asked.add(url);
        return found;
      },
    );

    expect(await lookup.addressFor(host), exitIp);
    expect(asked.first.host, '1.1.1.1');
    expect(asked.first.queryParameters, {'name': host, 'type': 'A'});
  });

  test('an empty system answer counts as unresolved', () async {
    final lookup = ServerLookup(lookup: (_) async => [], fetch: (_) async => found);
    expect(await lookup.addressFor(host), exitIp);
  });

  test('a sinkhole answer from the system counts as unresolved', () async {
    for (final sinkhole in ['0.0.0.0', '127.0.0.1', '::', '::1']) {
      final lookup = ServerLookup(
        lookup: (_) async => [InternetAddress(sinkhole)],
        fetch: (_) async => found,
        ipv6Dialable: true,
      );
      expect(await lookup.addressFor(host), exitIp, reason: sinkhole);
    }
  });

  test('a sinkhole IPv4 answer counts as unresolved even beside a real IPv6 one', () async {
    // The platform dials an IPv4 answer whenever there is one.
    final lookup = ServerLookup(
      lookup: (_) async => [InternetAddress('2a01:4ff:f0:1::1'), InternetAddress('0.0.0.0')],
      fetch: (_) async => found,
      ipv6Dialable: true,
    );
    expect(await lookup.addressFor(host), exitIp);
  });

  test('an IPv6-only system answer is enough only where IPv6 can be dialled', () async {
    Future<List<InternetAddress>> v6Only(String _) async => [InternetAddress('2a01:4ff::1')];

    final apple = ServerLookup(lookup: v6Only, fetch: unexpected, ipv6Dialable: true);
    expect(await apple.addressFor(host), host);

    final android = ServerLookup(lookup: v6Only, fetch: (_) async => found, ipv6Dialable: false);
    expect(await android.addressFor(host), exitIp);
  });

  test('a system resolver that does not answer in time is given up on', () async {
    final lookup = ServerLookup(
      lookup: (_) => Completer<List<InternetAddress>>().future,
      fetch: (_) async => found,
      timeout: const Duration(milliseconds: 20),
    );
    expect(await lookup.addressFor(host), exitIp);
  });

  test('the second resolver answers when the first fails', () async {
    final lookup = ServerLookup(
      lookup: unresolved,
      fetch: (url) async =>
          url.host == '1.1.1.1' ? throw const SocketException('Connection refused') : found,
    );
    expect(await lookup.addressFor(host), exitIp);
  });

  test('the first answer is used without waiting for a slower resolver', () async {
    final lookup = ServerLookup(
      lookup: unresolved,
      fetch: (url) => url.host == '1.1.1.1' ? Completer<String>().future : Future.value(found),
      timeout: const Duration(minutes: 1),
    );
    expect(await lookup.addressFor(host).timeout(const Duration(seconds: 1)), exitIp);
  });

  test('a sinkhole answer over HTTPS waits for the other resolver', () async {
    final lookup = ServerLookup(
      lookup: unresolved,
      fetch: (url) async => url.host == '1.1.1.1'
          ? answer([
              {'type': 1, 'data': '0.0.0.0'},
            ])
          : found,
    );
    expect(await lookup.addressFor(host), exitIp);
  });

  test('a CNAME chain yields its address record', () async {
    final lookup = ServerLookup(
      lookup: unresolved,
      fetch: (_) async => answer([
        {'type': 5, 'data': 'edge.example.net.'},
        {'type': 1, 'data': exitIp},
      ]),
    );
    expect(await lookup.addressFor(host), exitIp);
  });

  test('a name nobody can resolve is left for the platform to fail on', () async {
    final lookup = ServerLookup(lookup: unresolved, fetch: (_) async => answer([], status: 3));
    expect(await lookup.addressFor(host), host);
  });

  test('an answer that is not an address is ignored', () async {
    for (final body in [
      'not json',
      '[]',
      '{"Status":0}',
      answer([
        {'type': 1, 'data': 'x'},
      ]),
    ]) {
      final lookup = ServerLookup(lookup: unresolved, fetch: (_) async => body);
      expect(await lookup.addressFor(host), host, reason: body);
    }
  });

  test('a resolver that does not answer in time is given up on', () async {
    final lookup = ServerLookup(
      lookup: unresolved,
      fetch: (_) => Completer<String>().future,
      timeout: const Duration(milliseconds: 20),
    );
    expect(await lookup.addressFor(host), host);
  });
}
