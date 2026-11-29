import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

/// Shared bounded journal for application and core output.
/// Writes are serialized because both the UI and core processes append to it.
class GhostBoxLogStore {
  GhostBoxLogStore._();

  static final instance = GhostBoxLogStore._();
  Future<void> _queue = Future<void>.value();
  int _retainedConnections = 10;
  int _maxBytes = 5 * 1024 * 1024;
  bool _includeCoreOutput = true;
  final List<String> _pending = <String>[];
  Timer? _flushTimer;
  bool _writing = false;
  int _dropped = 0;

  Future<File> file() async {
    final env = Platform.environment;
    final separator = Platform.pathSeparator;
    String? base;
    if (Platform.isLinux) {
      base = env['XDG_STATE_HOME'];
      if (base == null || base.isEmpty) {
        final home = env['HOME'];
        if (home != null && home.isNotEmpty) {
          base = '$home${separator}.local${separator}state';
        }
      }
    } else if (Platform.isWindows) {
      base = env['APPDATA'];
      if (base == null || base.isEmpty) {
        final home = env['USERPROFILE'];
        if (home != null && home.isNotEmpty) {
          base = '$home${separator}AppData${separator}Roaming';
        }
      }
    } else {
      base = env['HOME'];
    }
    base ??= Directory.systemTemp.path;
    final directory = Directory('$base${separator}GhostBox${separator}logs');
    await directory.create(recursive: true);
    return File('${directory.path}${separator}ghostbox.log');
  }

  Future<void> configure({
    required int retainedConnections,
    required int maxSizeMb,
    required bool includeCoreOutput,
  }) async {
    _retainedConnections = retainedConnections.clamp(1, 100).toInt();
    _maxBytes = maxSizeMb.clamp(1, 50).toInt() * 1024 * 1024;
    _includeCoreOutput = includeCoreOutput;
    await _enqueue(_compact);
  }

  Future<void> append(String line, {bool core = false}) {
    if (core && !_includeCoreOutput) return Future<void>.value();
    // A malformed core can emit an enormous line; cap both memory and disk cost.
    if (_pending.length >= 512) {
      _pending.removeAt(0);
      _dropped++;
    }
    _pending.add(line.length > 16 * 1024 ? line.substring(0, 16 * 1024) : line);
    if (_pending.length >= 64 && !_writing) return _flushPending();
    _flushTimer ??= Timer(const Duration(milliseconds: 250), () {
      _flushTimer = null;
      _flushPending();
    });
    return Future<void>.value();
  }

  Future<void> clear() async {
    await flush();
    await _enqueue(() async {
      final log = await file();
      await log.writeAsString('', flush: true);
    });
  }

  Future<void> flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    return _queue.then((_) => _flushPending());
  }

  Future<void> _flushPending() {
    if (_writing || _pending.isEmpty) return _queue;
    final batch = <String>[
      if (_dropped > 0)
        '[GhostBox] Skipped $_dropped log lines during output flood',
      ..._pending
    ];
    _dropped = 0;
    _writing = true;
    _pending.clear();
    return _enqueue(() async {
      final log = await file();
      await log.writeAsString('${batch.join('\n')}\n', mode: FileMode.append);
      if (batch.any((line) => line.contains('  Подключение: ')) ||
          await log.length() > _maxBytes) await _compact();
    }).whenComplete(() {
      _writing = false;
      if (_pending.isNotEmpty) {
        _flushTimer ??= Timer(const Duration(milliseconds: 250), () {
          _flushTimer = null;
          _flushPending();
        });
      }
    });
  }

  Future<void> _compact() async {
    final log = await file();
    if (!await log.exists()) return;
    final path = log.path;
    final limit = _maxBytes;
    final connections = _retainedConnections;
    await Isolate.run(() => _compactJournal(path, limit, connections));
  }

  Future<void> _enqueue(Future<void> Function() work) {
    _queue = _queue.then((_) async {
      try {
        await work();
      } on Object {
        // Journal I/O must never prevent the VPN core from starting or stopping.
      }
    });
    return _queue;
  }
}

Future<void> _compactJournal(String path, int maxBytes, int connections) async {
  final log = File(path);
  final original = await log.readAsString();
  final lines = original.split('\n');
  var first = 0;
  var seen = 0;
  for (var i = lines.length - 1; i >= 0; i--) {
    if (!lines[i].contains('  Подключение: ')) continue;
    seen++;
    if (seen == connections) first = i;
    if (seen > connections) break;
  }
  if (seen <= connections) first = 0;
  var bytes = 0;
  for (var i = lines.length - 1; i >= first; i--) {
    bytes += utf8.encode(lines[i]).length + (i < lines.length - 1 ? 1 : 0);
    if (bytes <= maxBytes) continue;
    first = i + 1;
    break;
  }
  if (first > 0) await log.writeAsString(lines.skip(first).join('\n'));
}
