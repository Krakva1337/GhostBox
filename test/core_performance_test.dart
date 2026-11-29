import "dart:async";
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghostbox/core/core_process.dart';
import 'package:ghostbox/models/core_settings.dart';
import 'package:ghostbox/models/server_profile.dart';

void main() {
  const payload = 'GhostBox benchmark';
  const cycles = int.fromEnvironment('GHOSTBOX_BENCH_CYCLES');
  test('bundled cores serve local traffic through repeated switches', () async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((request) async {
      request.response.contentLength = payload.length;
      request.response.write(payload);
      await request.response.close();
    });
    final reservation =
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = reservation.port;
    await reservation.close();
    final suffix = Platform.isWindows ? '.exe' : '';
    final cores = [
      for (final name in ['sing-box', 'xray'])
        CoreProcessBackend(
          name: name,
          executable: File('vendor/bin/$name$suffix').absolute.path,
          configPath: '',
        )..settings = CoreSettings(
            connectionMode: 'proxy', routing: 'rules', localPort: port),
    ];
    final measurements = <String, List<int>>{};
    try {
      for (var i = 0; i < cycles; i++) {
        final core = cores[(i ~/ 4) % 2];
        final profileId = i % 4 == 1 || i % 4 == 2 ? 1 : 0;
        final profile = ServerProfile(
          id: '$profileId',
          name: 'Benchmark $profileId',
          protocol: 'socks',
          address: '127.0.0.1',
          port: http.port,
        );
        final category = i == 0
            ? 'cold'
            : i % 4 == 0
                ? 'cross-core'
                : i % 4 == 2
                    ? 'reconnect'
                    : 'same-core';
        final timer = Stopwatch()..start();
        final oldPids = cores.map((item) => item.pid).whereType<int>().toList();
        await core.connect(jsonEncode(profile.toJson()));
        if (Platform.isLinux) {
          for (final pid in oldPids) {
            expect(Directory('/proc/$pid').existsSync(), false);
          }
        }
        final socket = await Socket.connect('127.0.0.1', port);
        final bytes = StreamIterator<int>(socket.expand((chunk) => chunk));
        Future<List<int>> read(int count) async => [
              for (var j = 0; j < count; j++)
                if (await bytes.moveNext().timeout(const Duration(seconds: 3)))
                  bytes.current,
            ];
        try {
          socket.add([5, 1, 0]);
          expect(await read(2), [5, 0]);
          socket
              .add([5, 1, 0, 1, 127, 0, 0, 1, http.port >> 8, http.port & 255]);
          final reply = await read(4);
          expect(reply.take(2), [5, 0]);
          await read(reply[3] == 4 ? 18 : 6);
          socket.write('GET / HTTP/1.0\r\nHost: localhost\r\n\r\n');
          final response = <int>[];
          while (await bytes.moveNext().timeout(const Duration(seconds: 3))) {
            response.add(bytes.current);
            if (response.length >= payload.length &&
                String.fromCharCodes(
                        response.skip(response.length - payload.length)) ==
                    payload) {
              break;
            }
          }
          expect(utf8.decode(response), contains('GhostBox benchmark'));
          (measurements[category] ??= []).add(timer.elapsedMicroseconds);
        } finally {
          socket.destroy();
          await bytes.cancel();
        }
        if (i % 4 == 1 || i == cycles - 1) {
          timer.reset();
          final pid = core.pid;
          await core.disconnect();
          expect(core.pid, isNull);
          if (Platform.isLinux)
            expect(Directory('/proc/$pid').existsSync(), false);
          (measurements['stop'] ??= []).add(timer.elapsedMicroseconds);
        }
      }
    } finally {
      for (final core in cores) {
        await core.disconnect();
      }
      await http.close(force: true);
    }
    for (final entry in measurements.entries) {
      final values = entry.value..sort();
      final median =
          (values[(values.length - 1) ~/ 2] + values[values.length ~/ 2]) / 2;
      final p95 = values[max(0, (values.length * .95).ceil() - 1)];
      print('${entry.key} n=${values.length} median_us=$median p95_us=$p95');
    }
  }, skip: cycles < 1, timeout: const Timeout(Duration(minutes: 5)));
}
