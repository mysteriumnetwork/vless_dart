import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vless_dart/src/exceptions.dart';
import 'package:vless_dart/src/server_lookup.dart';
import 'package:vless_dart/src/xray_config.dart';
import 'package:vless_dart/vless_dart.dart';
import 'package:vless_dart/vpn_status.dart';

const testnetUri =
    'vless://f7422437-7044-4599-8165-5f7ae7311fc4@supervpn-testnet-01.mysterium.network:443'
    '?encryption=none&host=supervpn-testnet-01.mysterium.network&path=%2Fvless'
    '&security=tls&sni=supervpn-testnet-01.mysterium.network&type=ws#Mysterium%20VLESS';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('id.mysteriumvpn.vless_dart/vpncontrol');
  final calls = <MethodCall>[];

  Future<VlessDart> initialized({ServerLookup? lookup}) async {
    // Resolved by the system unless a test says otherwise, so nothing goes to the network.
    final vless = VlessDart(
      serverLookup: lookup ?? ServerLookup(lookup: (_) async => [InternetAddress('5.161.113.101')]),
    );
    await vless.initialize(
      providerBundleIdentifier: 'com.example.ext',
      localizedDescription: 'Example',
    );
    return vless;
  }

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (MethodCall call) async {
        calls.add(call);
        return switch (call.method) {
          'status' => 'connected',
          'checkTunnelConfiguration' => true,
          _ => null,
        };
      },
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      null,
    );
  });

  test('connect sends the built Xray config, not the raw URI', () async {
    final vless = await initialized();
    await vless.connect(testnetUri);

    final connect = calls.firstWhere((MethodCall c) => c.method == 'connect');
    final raw = (connect.arguments as Map<dynamic, dynamic>)['config'] as String;
    expect(raw.contains('vless://'), isFalse);

    final config = jsonDecode(raw) as Map<String, dynamic>;
    expect(config['outbounds'], isNotNull);
    expect(config['inbounds'], isNotNull);
  });

  test('connect dials the address found over HTTPS', () async {
    final vless = await initialized(
      lookup: ServerLookup(
        lookup: (_) => throw const SocketException('Failed host lookup'),
        fetch: (_) async => '{"Status":0,"Answer":[{"type":1,"data":"5.161.113.101"}]}',
      ),
    );
    await vless.connect(testnetUri);

    final connect = calls.firstWhere((MethodCall c) => c.method == 'connect');
    final raw = (connect.arguments as Map<dynamic, dynamic>)['config'] as String;
    final proxy = ((jsonDecode(raw) as Map<String, dynamic>)['outbounds'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .firstWhere((o) => o['tag'] == 'proxy');
    final vnext = ((proxy['settings'] as Map<String, dynamic>)['vnext'] as List<dynamic>).first;
    expect((vnext as Map<String, dynamic>)['address'], '5.161.113.101');
  });

  group('while the server is looked up', () {
    late Completer<List<InternetAddress>> answered;
    late VlessDart vless;
    late Future<void> connecting;

    setUp(() async {
      answered = Completer<List<InternetAddress>>();
      vless = await initialized(lookup: ServerLookup(lookup: (_) => answered.future));
      connecting = vless.connect(testnetUri);
    });

    Future<void> expectCancelled({int connects = 0}) async {
      answered.complete([InternetAddress('5.161.113.101')]);
      await expectLater(connecting, throwsStateError);
      expect(calls.where((MethodCall c) => c.method == 'connect'), hasLength(connects));
    }

    test('a disconnect cancels the connect', () async {
      await vless.disconnect();
      await expectCancelled();
    });

    test('a disconnect through another instance cancels it too', () async {
      await (await initialized()).disconnect();
      await expectCancelled();
    });

    test('removing the tunnel configuration cancels the connect', () async {
      await vless.removeTunnelConfiguration();
      await expectCancelled();
    });

    test('a newer connect replaces it', () async {
      await (await initialized()).connect(testnetUri);
      await expectCancelled(connects: 1);
    });
  });

  test('connect carries the chosen resolver into the Xray config', () async {
    final vless = await initialized();
    await vless.connect(testnetUri, dnsAddress: '1.1.1.3');

    final connect = calls.firstWhere((MethodCall c) => c.method == 'connect');
    final raw = (connect.arguments as Map<dynamic, dynamic>)['config'] as String;
    final config = jsonDecode(raw) as Map<String, dynamic>;

    expect((config['dns']! as Map<String, dynamic>)['servers'], <String>['1.1.1.3']);
  });

  test('connect without a resolver keeps the defaults', () async {
    final vless = await initialized();
    await vless.connect(testnetUri);

    final connect = calls.firstWhere((MethodCall c) => c.method == 'connect');
    final raw = (connect.arguments as Map<dynamic, dynamic>)['config'] as String;
    final config = jsonDecode(raw) as Map<String, dynamic>;

    expect((config['dns']! as Map<String, dynamic>)['servers'], XrayConfig.defaultDnsServers);
  });

  test('connect trims a padded resolver instead of handing it to Xray', () async {
    final vless = await initialized();
    await vless.connect(testnetUri, dnsAddress: ' 1.1.1.3 ');

    final connect = calls.firstWhere((MethodCall c) => c.method == 'connect');
    final raw = (connect.arguments as Map<dynamic, dynamic>)['config'] as String;
    final config = jsonDecode(raw) as Map<String, dynamic>;

    expect((config['dns']! as Map<String, dynamic>)['servers'], <String>['1.1.1.3']);
  });

  test('connect with a blank resolver keeps the defaults', () async {
    final vless = await initialized();
    await vless.connect(testnetUri, dnsAddress: '  ');

    final connect = calls.firstWhere((MethodCall c) => c.method == 'connect');
    final raw = (connect.arguments as Map<dynamic, dynamic>)['config'] as String;
    final config = jsonDecode(raw) as Map<String, dynamic>;

    expect((config['dns']! as Map<String, dynamic>)['servers'], XrayConfig.defaultDnsServers);
  });

  test('connect hands over the apps to leave out of the tunnel', () async {
    final vless = await initialized();
    await vless.connect(testnetUri, excludedApps: const <String>['com.a', 'com.b']);

    final connect = calls.firstWhere((MethodCall c) => c.method == 'connect');
    expect((connect.arguments as Map<dynamic, dynamic>)['excludedApps'], <String>[
      'com.a',
      'com.b',
    ]);
  });

  test('connect leaves no app out unless asked to', () async {
    final vless = await initialized();
    await vless.connect(testnetUri);

    final connect = calls.firstWhere((MethodCall c) => c.method == 'connect');
    expect((connect.arguments as Map<dynamic, dynamic>)['excludedApps'], isEmpty);
    expect((connect.arguments as Map<dynamic, dynamic>)['includedApps'], isEmpty);
  });

  group('a tunnel for chosen apps alone', () {
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    test('is for the apps handed over', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final vless = await initialized();
      final apps = [r'C:\Program Files\App\*'];
      final connecting = vless.connect(testnetUri, includedApps: apps);
      apps.clear();
      await connecting;

      final connect = calls.firstWhere((MethodCall c) => c.method == 'connect');
      expect((connect.arguments as Map<dynamic, dynamic>)['includedApps'], [
        r'C:\Program Files\App\*',
      ]);
      expect((connect.arguments as Map<dynamic, dynamic>)['excludedApps'], isEmpty);
    });

    test('is not replaced by one for all apps where there is none', () async {
      for (final platform in TargetPlatform.values.where((p) => p != TargetPlatform.windows)) {
        debugDefaultTargetPlatformOverride = platform;
        final vless = await initialized();
        await expectLater(
          vless.connect(testnetUri, includedApps: const ['com.a']),
          throwsUnsupportedError,
          reason: platform.name,
        );
      }
      expect(calls.where((MethodCall c) => c.method == 'connect'), isEmpty);
    });

    test('cannot leave apps out as well', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final vless = await initialized();
      await expectLater(
        vless.connect(testnetUri, excludedApps: const ['a'], includedApps: const ['b']),
        throwsArgumentError,
      );
      expect(calls.where((MethodCall c) => c.method == 'connect'), isEmpty);
    });
  });

  test('connect before initialize throws', () async {
    expect(() => VlessDart().connect(testnetUri), throwsStateError);
  });

  test('connect rejects an unsupported transport before touching the channel', () async {
    final vless = await initialized();
    await expectLater(
      vless.connect('vless://f7422437-7044-4599-8165-5f7ae7311fc4@a.com?type=grpc&security=tls'),
      throwsA(isA<UnsupportedVlessConfigException>()),
    );
    expect(calls.where((MethodCall c) => c.method == 'connect'), isEmpty);
  });

  test('getVPNStatus normalizes exactly as the stream does', () async {
    // Both paths share _strToStatus, so a polled read and a streamed one can
    // never disagree about the same wire value.
    for (final raw in <String?>[null, '', '   ', 'idle', 'INVALID', ' Invalid ']) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (MethodCall call) async => call.method == 'status' ? raw : null,
      );
      expect(
        await VlessDart().getVPNStatus(),
        ConnectionStatus.disconnected,
        reason: 'native status ${raw == null ? 'null' : '"$raw"'} should be disconnected',
      );
    }
  });

  test('getVPNStatus maps the native string', () async {
    expect(await VlessDart().getVPNStatus(), ConnectionStatus.connected);
  });

  test('checkTunnelConfiguration passes through', () async {
    expect(await VlessDart().checkTunnelConfiguration(), isTrue);
  });
}
