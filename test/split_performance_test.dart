import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostbox/core/core_process.dart';
import 'package:ghostbox/models/core_settings.dart';
import 'package:ghostbox/models/route_rule_list.dart';
import 'package:ghostbox/models/routing_presets.dart';
import 'package:ghostbox/models/server_profile.dart';

const profile = ServerProfile(
  id: 'bench',
  name: 'Benchmark',
  protocol: 'socks',
  address: '127.0.0.1',
  port: 1080,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const runBenchmark = bool.fromEnvironment('GHOSTBOX_SPLIT_BENCH');
  test('bundled Russian rules and custom lists reach config worker', () async {
    await RoutingPreset.loadBundled();
    final settings = CoreSettings(
      routing: 'exclude',
      directPresetIds: const ['ru-banks'],
      directDomains: const [
        'full:exact.example',
        '*.suffix.example',
        '203.0.113.0/24'
      ],
    );
    final original = [...settings.directDomains]..sort();
    expect(original.length, greaterThan(3));
    final runtime = settings.forCoreConfig();
    final config = await Isolate.run(() {
      final backend = CoreProcessBackend(
        name: 'sing-box',
        executable: '',
        configPath: '',
      )..settings = runtime;
      return backend.makeConfig(profile);
    });
    final route = config['route'] as Map;
    final sets = route['rule_set'] as List;
    final rules = (sets.single as Map)['rules'] as List;
    final suffixes = (rules.last as Map)['domain_suffix'] as List;
    expect(suffixes, contains('.suffix.example'));
    expect((rules.first as Map)['domain'], contains('exact.example'));
    expect(
      suffixes,
      containsAll(original.where((rule) =>
          !rule.startsWith('full:') &&
          !rule.startsWith('*.') &&
          !rule.contains('/'))),
    );
    expect(
        route['rules'], contains(containsPair('ip_cidr', ['203.0.113.0/24'])));
    expect(settings.manualDirectDomains, hasLength(3));
  });

  test('sing-box applies the shared domain set to live DNS', () async {
    final ports = [
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    ];
    final proxyPort = ports.first.port;
    final dnsPort = ports.last.port;
    for (final reservation in ports) {
      await reservation.close();
    }
    final backend = CoreProcessBackend(
      name: 'sing-box',
      executable: File('vendor/bin/sing-box').absolute.path,
      configPath: '',
    )..settings = CoreSettings(
        core: 'sing-box',
        routing: 'rules',
        connectionMode: 'proxy',
        localPort: proxyPort,
        proxyDomains: const [
          'full:exact.example',
          '*.wild.example',
          'bare.example'
        ],
      );
    final config = backend.makeConfig(profile);
    (config['inbounds'] as List).insert(0, {
      'type': 'direct',
      'tag': 'dns-test',
      'listen': '127.0.0.1',
      'listen_port': dnsPort,
    });
    ((config['route'] as Map)['rules'] as List).insert(0, {
      'inbound': ['dns-test'],
      'action': 'hijack-dns'
    });
    // Non-matches use an empty response so the test needs no external DNS.
    ((config['dns'] as Map)['rules'] as List).add({
      'query_type': [1],
      'action': 'predefined',
      'rcode': 'NXDOMAIN'
    });
    final runtimeProfile = {
      ...profile.toJson(),
      'raw': {'_customSingBoxConfig': config},
    };
    try {
      await backend.connectProbe(jsonEncode(runtimeProfile));
      for (final (host, matches) in [
        ('exact.example', true),
        ('sub.exact.example', false),
        ('sub.wild.example', true),
        ('wild.example', false),
        ('bare.example', true),
        ('sub.bare.example', true),
      ]) {
        final socket =
            await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
        try {
          final response = socket
              .where((event) => event == RawSocketEvent.read)
              .map((_) => socket.receive()!.data)
              .first;
          socket.send([
            0x12,
            0x34,
            1,
            0,
            0,
            1,
            0,
            0,
            0,
            0,
            0,
            0,
            for (final label in host.split('.')) ...[
              label.length,
              ...label.codeUnits
            ],
            0,
            0,
            1,
            0,
            1,
          ], InternetAddress.loopbackIPv4, dnsPort);
          final reply = await response.timeout(const Duration(seconds: 3));
          expect(reply[3] & 15, matches ? 0 : 3, reason: host);
          expect(reply[7], matches ? 1 : 0, reason: host);
        } finally {
          socket.close();
        }
      }
    } finally {
      await backend.disconnect();
    }
  }, skip: !runBenchmark);

  test('large split lists generate valid bundled core configs', () async {
    final source =
        List.generate(20000, (i) => 'service$i.example\n*.service$i.example')
            .join('\n');
    final dir = await Directory.systemTemp.createTemp('ghostbox-split-test-');
    try {
      for (final name in ['sing-box', 'xray']) {
        final executable = File('vendor/bin/$name').absolute.path;
        final backend = CoreProcessBackend(
          name: name,
          executable: executable,
          configPath: '',
        );
        final samples = <int>[];
        var size = 0;
        var importUs = 0;
        var checkUs = 0;
        for (var run = 0; run < 11; run++) {
          final timer = Stopwatch()..start();
          final rules = RouteRuleList.parse(source);
          importUs = timer.elapsedMicroseconds;
          backend.settings = CoreSettings(
            core: name,
            routing: 'exclude',
            connectionMode: name == 'xray' ? 'proxy' : 'tun',
            directDomains: rules,
          );
          timer.reset();
          final config = jsonEncode(backend.makeConfig(profile));
          samples.add(timer.elapsedMicroseconds);
          size = utf8.encode(config).length;
          if (run == 10) {
            final file =
                await File('${dir.path}/config.json').writeAsString(config);
            timer.reset();
            final result = await Process.run(
                executable,
                [
                  'run',
                  if (name == 'xray') '-test',
                  '-c',
                  file.path,
                ]
                    .map((arg) =>
                        name == 'sing-box' && arg == 'run' ? 'check' : arg)
                    .toList());
            checkUs = timer.elapsedMicroseconds;
            expect(result.exitCode, 0,
                reason: '${result.stdout}\n${result.stderr}');
          }
        }
        samples.removeAt(0);
        samples.sort();
        // ignore: avoid_print
        print(
            '$name bytes=$size config_median_us=${(samples[4] + samples[5]) ~/ 2} config_p95_us=${samples.last} import_last_us=$importUs check_us=$checkUs');
      }
    } finally {
      await dir.delete(recursive: true);
    }
  }, skip: !runBenchmark);
}
