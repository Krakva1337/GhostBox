import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import '../services/log_store.dart';
import '../models/server_profile.dart';
import '../models/core_settings.dart';
import '../platform/windows_core_lifecycle.dart';

import 'vpn_backend.dart';
import 'split_routing.dart';

/// Small process adapter shared by xray-core and sing-box.
///
/// The core is deliberately kept separate from the OS tunnel. Later, a
/// platform adapter can add TUN setup before [start] and tear it down after
/// [stop].
class CoreProcessBackend implements VpnBackend {
  static Future<void> _coreOperationQueue = Future<void>.value();
  static final Set<CoreProcessBackend> _runningCores = <CoreProcessBackend>{};

  static const MethodChannel _macKeychainChannel =
      MethodChannel('app.ghostbox.ghostbox/macos_keychain');
  CoreProcessBackend({
    required this.name,
    required this.executable,
    required this.configPath,
  });

  final String name;
  final String executable;
  final String configPath;
  Process? _process;
  VpnState _state = VpnState.disconnected;
  StreamSubscription<String>? _stderr;
  StreamSubscription<String>? _stdout;
  DateTime? _startedAt;
  File? _runtimeConfig;
  Directory? _runtimeDirectory;
  bool _shouldStayConnected = false;
  bool _initializing = false;
  bool _recoveryInProgress = false;
  int _generation = 0;
  int? _macElevatedPid;
  File? _macElevatedLog;
  Timer? _macElevatedMonitor;
  String? _macPreviousRouteInterface;
  String? _macTunnelInterface;
  Set<String> _macPreviousTunInterfaces = <String>{};
  int _macLogLineCount = 0;
  int _restartCount = 0;
  CoreSettings settings = const CoreSettings();
  String? _lastError;
  String? _cachedProfile;
  Map<String, dynamic>? _cachedSettings;
  List<String>? _cachedAdBlockDomains;
  (String, bool)? _cachedConfig;
  final List<String> _logs = <String>[];
  Future<void> _coreLogWriteQueue = Future<void>.value();
  void Function(String message, {bool error})? onRecoveryNotice;
  Future<void> Function(int pid, String executable)? onProcessStarted;

  /// Serializes connect/stop work across Xray and sing-box backend instances.
  /// This prevents two cores from racing through pre-connect cleanup.
  static Future<void> _serializeCoreOperation(
      Future<void> Function() operation) async {
    final previous = _coreOperationQueue;
    final release = Completer<void>();
    _coreOperationQueue = release.future;
    await previous;
    try {
      await operation();
    } finally {
      release.complete();
    }
  }

  Future<void> _stopAllRunningCores() async {
    for (final core in _runningCores.toList()) {
      await core._disconnect();
    }
    if (Platform.isWindows) await _stopWindowsGhostBoxOrphanCores();
    await _stopLinuxGhostBoxOrphanCores();
    if (Platform.isMacOS) await _stopMacGhostBoxOrphanCores();
  }

  /// A previous GhostBox process can outlive the Flutter backend instance.
  /// Inspect and stop bundled Windows cores before every ordinary connect;
  /// the native lifecycle matches their full executable paths and fails closed
  /// if it cannot confirm that they exited.
  Future<void> _stopWindowsGhostBoxOrphanCores() async {
    final directory = File(executable).absolute.parent.path;
    final suffix = Platform.isWindows ? '.exe' : '';
    final stopped = await WindowsCoreLifecycle.cleanupStaleCores(
      executables: [
        '$directory${Platform.pathSeparator}xray$suffix',
        '$directory${Platform.pathSeparator}sing-box$suffix',
      ],
    );
    if (stopped > 0) {
      _writeLifecycleLog('Очищены оставшиеся процессы VPN-ядер: $stopped');
    }
  }

  /// Starts a sibling core that belongs to the already-cleaned user session,
  /// such as the sing-box TUN bridge alongside an Xray proxy.
  Future<void> connectInSession(String profile) =>
      _connectWithoutGlobalDrain(profile);

  /// Starts a short-lived diagnostic core while the user's VPN stays active.
  Future<void> connectProbe(String profile) =>
      _connectWithoutGlobalDrain(profile);

  Future<void> _connectWithoutGlobalDrain(String profile) =>
      _serializeCoreOperation(() async {
        await _disconnect();
        await _connect(profile);
      });

  /// Stops app-owned cores and exact-path orphaned GhostBox processes. This is
  /// also used by the user's core-recovery action on desktop platforms.
  Future<void> cleanupGhostBoxCores() => _serializeCoreOperation(() async {
        await _stopAllRunningCores();
        await _disconnect();
      });

  /// App shutdown can leave a bundled core alive after the Flutter parent is
  /// gone. On Linux, match only executable paths inside GhostBox's known
  /// vendor directories; never signal unrelated system/user Xray processes.
  static Future<void> _stopLinuxGhostBoxOrphanCores() async {
    if (!Platform.isLinux) return;
    final candidates = await compute(
      _linuxOrphanCandidates,
      null,
      debugLabel: 'GhostBox orphan scan',
    );
    for (final (pid, executable) in candidates) {
      await _terminateLinuxCore(pid, executable);
    }
  }

  Future<void> _stopMacGhostBoxOrphanCores() async {
    final binaryDirectory = File(executable).absolute.parent.path;
    final executables = <String>{};
    for (final name in const ['xray', 'sing-box']) {
      final file = File('$binaryDirectory/$name');
      if (await file.exists()) {
        try {
          executables.add(await file.resolveSymbolicLinks());
        } on FileSystemException {
          executables.add(file.absolute.path);
        }
      }
    }
    if (executables.isEmpty) return;

    final listing = await Process.run('/bin/ps', ['-axo', 'pid=,command=']);
    if (listing.exitCode != 0) {
      throw StateError('Не удалось проверить процессы ядер GhostBox в macOS.');
    }
    final tempPrefix = '${Directory.systemTemp.path}/ghostbox-core-';
    for (final line in listing.stdout.toString().split('\n')) {
      final match = RegExp(r'^\s*(\d+)\s+(.+)$').firstMatch(line);
      if (match == null) continue;
      final pid = int.tryParse(match.group(1)!);
      final command = match.group(2)!.trim();
      if (pid == null || pid <= 1) continue;
      final executablePath = executables.cast<String?>().firstWhere(
            (path) =>
                path != null &&
                command.startsWith('$path run -c $tempPrefix') &&
                command.endsWith('/config.json') &&
                !command
                    .substring('$path run -c $tempPrefix'.length)
                    .replaceFirst(RegExp(r'[^/]+/config\.json$'), '')
                    .contains('/'),
            orElse: () => null,
          );
      if (executablePath == null) continue;
      await _terminateMacCore(pid, command);
    }
  }

  Future<void> _terminateMacCore(int pid, String observedCommand) async {
    Future<bool> isStillOwned() async =>
        await _macProcessCommand(pid) == observedCommand;

    if (!await isStillOwned()) return;
    Process.killPid(pid, ProcessSignal.sigterm);
    for (var attempt = 0; attempt < 20; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (!await isStillOwned()) return;
    }

    final expected = _shellQuote(observedCommand);
    final command =
        'owned() { [ "\$(/bin/ps -ww -p $pid -o command=)" = $expected ]; }; '
        'if owned; then /bin/kill -TERM $pid 2>/dev/null || true; '
        'i=0; while [ \$i -lt 120 ] && owned; do '
        '/bin/sleep 0.1; i=\$((i + 1)); done; fi';
    await _runMacAdminCommand(command);
    for (var attempt = 0; attempt < 20; attempt++) {
      if (!await isStillOwned()) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw StateError(
        'Не удалось завершить GhostBox-ядро macOS (PID $pid); новое подключение отменено.');
  }

  Future<String?> _macProcessCommand(int pid) async {
    try {
      final result =
          await Process.run('/bin/ps', ['-ww', '-p', '$pid', '-o', 'command=']);
      if (result.exitCode != 0) return null;
      final command = result.stdout.toString().trim();
      return command.isEmpty ? null : command;
    } on Object {
      return null;
    }
  }

  static Future<void> _terminateLinuxCore(int pid, String executable) async {
    Future<bool> isStillThisCore() async {
      try {
        var target = await Link('/proc/$pid/exe').target();
        if (target.endsWith(' (deleted)')) {
          target = target.substring(0, target.length - ' (deleted)'.length);
        }
        return File(target).absolute.path == executable;
      } on FileSystemException {
        return false;
      }
    }

    bool remains = await isStillThisCore();
    if (!remains) return;
    Process.killPid(pid, ProcessSignal.sigterm);
    for (var attempt = 0; attempt < 20; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      remains = await isStillThisCore();
      if (!remains) return;
    }
    Process.killPid(pid, ProcessSignal.sigkill);
    for (var attempt = 0; attempt < 20; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      remains = await isStillThisCore();
      if (!remains) return;
    }
    throw StateError(
        'Не удалось завершить GhostBox-ядро $executable (PID $pid); новое подключение отменено.');
  }

  @override
  VpnState get state => _state;
  DateTime? get startedAt => _startedAt;
  int? get pid => _process?.pid ?? _macElevatedPid;
  String? get macTunInterface => Platform.isMacOS ? _macTunnelInterface : null;
  String? get lastError => _lastError;
  List<String> get logs => List.unmodifiable(_logs);
  Future<void> flushLogs() async {
    await _coreLogWriteQueue;
    await GhostBoxLogStore.instance.flush();
  }

  void clearLogBuffer() {
    _logs.clear();
    _lastError = null;
  }

  bool get executableAvailable => File(executable).existsSync();
  Duration get uptime => _startedAt == null
      ? Duration.zero
      : DateTime.now().difference(_startedAt!);

  @override
  Future<void> connect(String profile) => _serializeCoreOperation(() async {
        final cleanup = Stopwatch()..start();
        await _stopAllRunningCores();
        _writeLifecycleLog(
          'perf stage=core_cleanup total_us=${cleanup.elapsedMicroseconds}',
        );
        await _connect(profile);
      });

  Future<void> _connect(String profile) async {
    if (Platform.isAndroid || Platform.isIOS) {
      _state = VpnState.error;
      _lastError = Platform.isAndroid
          ? 'Android cores must run through the native VpnService backend.'
          : 'iOS cores must run through the native VPN extension backend.';
      throw UnsupportedError(_lastError!);
    }
    if (Platform.isMacOS &&
        (_macElevatedPid != null || _macTunnelInterface != null)) {
      try {
        await _rollbackMacElevatedStart();
      } on Object catch (error) {
        _state = VpnState.error;
        _lastError = 'Не удалось очистить предыдущий macOS TUN: $error';
        throw StateError(_lastError!);
      }
    }
    _generation++;
    _shouldStayConnected = true;
    _initializing = true;
    _recoveryInProgress = false;
    _restartCount = 0;
    _state = VpnState.connecting;
    _lastError = null;
    _logs.clear();
    Object? lastError;
    try {
      await _startProcess(profile);
      _initializing = false;
      return;
    } on Object catch (error) {
      lastError = error;
      _process = null;
      try {
        await _rollbackMacElevatedStart();
      } on Object catch (rollbackError) {
        lastError =
            StateError('$error; macOS TUN rollback failed: $rollbackError');
      }
      await _cleanupConfig();
    }
    _initializing = false;
    _shouldStayConnected = false;
    _state = VpnState.error;
    _lastError = _formatStartError(lastError);
    throw FormatException(_lastError!);
  }

  Future<void> _startProcess(String profile) async {
    final timer = Stopwatch()..start();
    var previous = 0;
    void stage(String name) {
      final elapsed = timer.elapsedMicroseconds;
      _writeLifecycleLog(
          'perf stage=$name us=${elapsed - previous} total_us=$elapsed');
      previous = elapsed;
    }

    final binary = File(executable).absolute;
    if (!await binary.exists()) {
      throw ProcessException(executable, const [],
          'Core binary not found. Run tool/fetch_cores.sh first.');
    }
    final tunMode =
        settings.connectionMode == 'tun' || settings.connectionMode == 'mixed';
    if (Platform.isWindows && name == 'sing-box' && tunMode) {
      final wintun =
          File('${binary.parent.path}${Platform.pathSeparator}wintun.dll');
      if (!await wintun.exists()) {
        throw const FormatException(
            'Для TUN в Windows рядом с sing-box.exe нужен vendor/bin/wintun.dll. Переустановите GhostBox из полного Windows installer или ZIP.');
      }
    }
    final serverProfile = ServerProfile.fromJson(
        Map<String, dynamic>.from(jsonDecode(profile) as Map));
    _validateProfile(serverProfile);
    if (name == 'sing-box' &&
        serverProfile.security == 'tls' &&
        _rawString(serverProfile, 'fp', 'fingerprint') != null) {
      _logs.add(
          'Эта сборка sing-box не поддерживает uTLS. Отпечаток браузера не применяется; для него выберите Xray.');
    }
    stage('binary_and_profile');
    final configSettings = settings.forCoreConfig();
    final settingsKey = configSettings.toJson();
    final adBlockDomains = configSettings.adBlockDomains;
    final previousSettings = _cachedSettings;
    final cacheHit = _cachedConfig != null &&
        _cachedProfile == profile &&
        previousSettings != null &&
        settingsKey.entries.every((entry) {
          final current = entry.value;
          final previous = previousSettings[entry.key];
          return current is List && previous is List
              ? listEquals(current, previous)
              : current == previous;
        }) &&
        listEquals(_cachedAdBlockDomains, adBlockDomains);
    final config = cacheHit
        ? _cachedConfig!
        : await compute(
            _buildConfigInBackground,
            (name, serverProfile, configSettings),
            debugLabel: 'GhostBox connection config',
          );
    if (!cacheHit) {
      _cachedProfile = profile;
      _cachedSettings = settingsKey;
      _cachedAdBlockDomains = adBlockDomains;
      _cachedConfig = config;
    }
    stage(cacheHit ? 'config_cache' : 'config_build');
    await _cleanupConfig();
    _runtimeDirectory = await Directory.systemTemp.createTemp('ghostbox-core-');
    _runtimeConfig = File('${_runtimeDirectory!.path}/config.json');
    await _runtimeConfig!.writeAsString(config.$1);
    stage('config_write');
    // Both cores parse and validate their config as part of `run`. Running a
    // separate `check`/`-test` process first loaded the core twice for every
    // connect and server switch. The live process below remains monitored for
    // an early exit, whose captured output feeds the same startup diagnostics.
    if (Platform.isMacOS && tunMode) {
      await _startMacElevated(serverProfile);
      return;
    }
    _process = await Process.start(
      binary.path,
      ['run', '-c', _runtimeConfig!.path],
      // Wintun is loaded dynamically by sing-box. Keep its executable
      // directory as the working directory so Windows DLL loading also works
      // when GhostBox was launched from a shortcut or the Start menu with an
      // unrelated current directory.
      workingDirectory: binary.parent.path,
      runInShell: false,
      environment: {'GOMEMLIMIT': '${settings.memoryMb}MiB'},
    );
    stage('process_spawn');
    _runningCores.add(this);
    try {
      await onProcessStarted?.call(_process!.pid, binary.path);
    } on Object {
      final unsupervised = _process!;
      _process = null;
      unsupervised.kill(ProcessSignal.sigkill);
      await unsupervised.exitCode;
      _runningCores.remove(this);
      rethrow;
    }
    _stderr = _process!.stderr
        .transform<String>(const SystemEncoding().decoder)
        .transform(const LineSplitter())
        .listen((line) {
      _captureLog(line, serverProfile, toStderr: true);
    });
    _stdout = _process!.stdout
        .transform<String>(const SystemEncoding().decoder)
        .transform(const LineSplitter())
        .listen((line) {
      _captureLog(line, serverProfile);
    });
    _startedAt = DateTime.now();
    final running = _process!;
    running.exitCode.then((code) async {
      if (_process != running) return;
      _process = null;
      _runningCores.remove(this);
      _startedAt = null;
      await _cleanupConfig();
      if (!_shouldStayConnected) {
        _state = VpnState.disconnected;
        return;
      }
      if (_initializing) {
        _lastError = _configError(serverProfile, _logs.join('\n'));
        _state = VpnState.error;
        return;
      }
      _lastError =
          'Ядро завершилось с кодом $code: ${_logs.isEmpty ? 'см. журнал' : _logs.last}';
      if (_recoveryInProgress) return;
      _state = VpnState.connecting;
      _recoveryInProgress = true;
      _writeLifecycleLog(
          'Ядро $name завершилось (код $code); пробую поднять снова');
      onRecoveryNotice?.call(
        'Ядро неожиданно остановилось. Перезапускаю VPN…',
        error: false,
      );
      unawaited(_recoverProcess(profile, _generation));
    });
    try {
      if (Platform.isWindows && name == 'sing-box' && tunMode) {
        await _waitForStartup(running, WindowsCoreLifecycle.tunnelUp);
      } else if (config.$2) {
        await _waitForLocalListener(running);
      } else if (tunMode && Platform.isLinux) {
        await _waitForStartup(
            running, Directory('/sys/class/net/ghostbox0').exists);
      } else {
        // Custom configurations may have no app-owned readiness endpoint.
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
    } on Object {
      if (_process == running) {
        _process = null;
        running.kill(ProcessSignal.sigkill);
        await running.exitCode.timeout(const Duration(seconds: 5));
        _runningCores.remove(this);
        _startedAt = null;
      }
      await _stdout?.cancel();
      await _stderr?.cancel();
      _stdout = _stderr = null;
      rethrow;
    }
    stage('local_readiness');
    if (_process != running) {
      throw FormatException(_lastError ??
          'Ядро завершилось сразу после запуска. Проверьте журнал и локальный порт.');
    }
    _state = VpnState.connected;
    _lastError = null;
    _restartCount = 0;
  }

  Future<void> _waitForLocalListener(Process running) =>
      _waitForStartup(running, () async {
        try {
          final socket = await Socket.connect(
            InternetAddress.loopbackIPv4,
            settings.localPort,
            timeout: const Duration(milliseconds: 250),
          );
          socket.destroy();
          return true;
        } on SocketException {
          return false;
        }
      });

  Future<void> _waitForStartup(
      Process running, Future<bool> Function() isReady) async {
    final timer = Stopwatch()..start();
    while (_process == running && timer.elapsed < const Duration(seconds: 20)) {
      if (await isReady()) return;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    throw FormatException(_lastError ??
        'Ядро не подтвердило готовность: ${_logs.isEmpty ? 'см. журнал' : _logs.last}');
  }

  Future<void> _startMacElevated(ServerProfile profile) async {
    final logFile = File('${_runtimeDirectory!.path}/core-elevated.log');
    // Create the file as the logged-in user before the helper starts as root.
    // Otherwise the root shell's umask can leave it unreadable to the UI and
    // hide the sing-box startup errors from the connection log.
    await logFile.writeAsString('', flush: true);
    _macElevatedLog = logFile;
    _macLogLineCount = 0;
    // `do shell script` has no controlling terminal. macOS nohup still tries
    // to detach from one and can fail with ENOTTY before launching the core.
    // Redirect all standard streams and background the command directly; the
    // non-interactive shell exits while the privileged core keeps running.
    final command = 'umask 022; ${_shellQuote(executable)} run -c '
        '${_shellQuote(_runtimeConfig!.path)} > ${_shellQuote(logFile.path)} 2>&1 '
        '< /dev/null & echo ${String.fromCharCode(36)}!';
    _macPreviousRouteInterface = await _macRouteInterface('1.1.1.1');
    _macPreviousTunInterfaces = await _macGhostBoxTunInterfaces();
    _macTunnelInterface = null;
    final output = await _runMacAdminCommand(command);
    final pid = int.tryParse(output.trim());
    if (pid == null) {
      throw FormatException(
          'Не удалось получить PID привилегированного ядра: $output');
    }
    _macElevatedPid = pid;
    _runningCores.add(this);
    _startedAt = DateTime.now();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await _readMacElevatedLog(profile);
    if (!await _macElevatedProcessAlive(pid)) {
      throw FormatException(
        'Ядро TUN завершилось сразу после запуска: ${_logs.isEmpty ? 'см. журнал' : _logs.last}',
      );
    }
    await _waitForMacGhostBoxRoute();
    _state = VpnState.connected;
    _lastError = null;
    _restartCount = 0;
    _macElevatedMonitor?.cancel();
    _macElevatedMonitor =
        Timer.periodic(const Duration(milliseconds: 600), (_) {
      unawaited(_monitorMacElevatedProcess(profile, pid));
    });
  }

  Future<String?> _macRouteInterface(String destination) async {
    try {
      final result = await Process.run(
        '/sbin/route',
        ['-n', 'get', destination],
      ).timeout(const Duration(seconds: 2));
      if (result.exitCode != 0) return null;
      return RegExp(r'^\s*interface:\s*(\S+)', multiLine: true)
          .firstMatch(result.stdout.toString())
          ?.group(1);
    } on Object {
      return null;
    }
  }

  Future<Set<String>> _macGhostBoxTunInterfaces() async {
    try {
      final result = await Process.run('/sbin/ifconfig', ['-a'])
          .timeout(const Duration(seconds: 2));
      if (result.exitCode != 0) return <String>{};
      final interfaces = <String>{};
      var interfaceName = '';
      for (final line in result.stdout.toString().split('\n')) {
        final header = RegExp(r'^([A-Za-z0-9_.:-]+):').firstMatch(line);
        if (header != null) interfaceName = header.group(1)!;
        if (interfaceName.startsWith('utun') &&
            RegExp(r'^\s*inet\s+172\.19\.0\.1(?:\s|$)').hasMatch(line)) {
          interfaces.add(interfaceName);
        }
      }
      return interfaces;
    } on Object {
      return <String>{};
    }
  }

  Future<void> _waitForMacGhostBoxRoute() async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (DateTime.now().isBefore(deadline)) {
      final pid = _macElevatedPid;
      if (pid == null || !await _macElevatedProcessAlive(pid)) {
        throw FormatException(
          'Привилегированное ядро завершилось до установки маршрута GhostBox TUN.',
        );
      }
      final currentInterfaces = await _macGhostBoxTunInterfaces();
      final newInterfaces =
          currentInterfaces.difference(_macPreviousTunInterfaces);
      if (newInterfaces.length == 1) {
        final tunInterface = newInterfaces.single;
        // Retain the interface even if route verification fails, so rollback
        // can verify that this newly-created tunnel was removed.
        _macTunnelInterface = tunInterface;
        final routeInterface = await _macRouteInterface('1.1.1.1');
        if (routeInterface == tunInterface) {
          return;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    final currentInterfaces = await _macGhostBoxTunInterfaces();
    final newInterfaces =
        currentInterfaces.difference(_macPreviousTunInterfaces);
    final tunInterface =
        newInterfaces.length == 1 ? newInterfaces.single : null;
    _macTunnelInterface = tunInterface;
    final routeInterface = await _macRouteInterface('1.1.1.1');
    throw FormatException(
      'Маршрут macOS не идёт через GhostBox TUN'
      '${tunInterface == null ? '' : ' ($tunInterface)'}'
      '${routeInterface == null ? '' : '; сейчас используется $routeInterface'}.',
    );
  }

  Future<void> _rollbackMacElevatedStart() async {
    final pid = _macElevatedPid;
    if (!Platform.isMacOS) return;
    if (pid == null) {
      final routeInterface = await _macRouteInterface('1.1.1.1');
      final remainingInterfaces = await _macGhostBoxTunInterfaces();
      final staleInterfaces =
          remainingInterfaces.difference(_macPreviousTunInterfaces);
      if ((_macTunnelInterface != null &&
              (routeInterface == _macTunnelInterface ||
                  remainingInterfaces.contains(_macTunnelInterface))) ||
          staleInterfaces.isNotEmpty) {
        throw StateError(
          'Предыдущий GhostBox TUN интерфейс остался активен'
          '${_macTunnelInterface == null ? '' : ' ($_macTunnelInterface)'}; '
          'маршрут не будет изменён, пока не завершится его очистка.',
        );
      }
      final previousInterface = _macPreviousRouteInterface;
      if (previousInterface != null && routeInterface != previousInterface) {
        throw StateError(
          'Исходный маршрут через $previousInterface не восстановился'
          '${routeInterface == null ? '' : ' (сейчас $routeInterface)'}.',
        );
      }
      _macPreviousRouteInterface = null;
      _macTunnelInterface = null;
      _macPreviousTunInterfaces.clear();
      return;
    }

    _macElevatedMonitor?.cancel();
    _macElevatedMonitor = null;
    await _stopMacElevated(pid);
    for (var attempt = 0; attempt < 50; attempt++) {
      if (!await _macElevatedProcessAlive(pid)) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (await _macElevatedProcessAlive(pid)) {
      throw StateError(
          'Привилегированное ядро $pid осталось запущено после очистки.');
    }

    _macElevatedPid = null;
    _startedAt = null;
    final routeInterface = await _macRouteInterface('1.1.1.1');
    final ghostBoxInterface = _macTunnelInterface;
    final remainingInterfaces = await _macGhostBoxTunInterfaces();
    if ((ghostBoxInterface != null &&
            (routeInterface == ghostBoxInterface ||
                remainingInterfaces.contains(ghostBoxInterface))) ||
        remainingInterfaces.difference(_macPreviousTunInterfaces).isNotEmpty) {
      throw StateError(
        'После остановки ядра маршрут или интерфейс GhostBox TUN всё ещё активен'
        '${ghostBoxInterface == null ? '' : ' ($ghostBoxInterface)'}.',
      );
    }
    final previousInterface = _macPreviousRouteInterface;
    if (previousInterface != null && routeInterface != previousInterface) {
      throw StateError(
        'Исходный маршрут через $previousInterface не восстановился'
        '${routeInterface == null ? '' : ' (сейчас $routeInterface)'}.',
      );
    }
    _macPreviousRouteInterface = null;
    _macTunnelInterface = null;
    _macPreviousTunInterfaces.clear();
    _runningCores.remove(this);
  }

  Future<void> _monitorMacElevatedProcess(
      ServerProfile profile, int expectedPid) async {
    if (_macElevatedPid != expectedPid || _process != null) return;
    await _readMacElevatedLog(profile);
    if (await _macElevatedProcessAlive(expectedPid)) return;
    _macElevatedMonitor?.cancel();
    _macElevatedMonitor = null;
    _macElevatedPid = null;
    _startedAt = null;
    if (!_shouldStayConnected || _initializing || _recoveryInProgress) return;
    _lastError = 'Привилегированное ядро завершилось';
    _state = VpnState.connecting;
    _recoveryInProgress = true;
    _writeLifecycleLog('macOS TUN ядро завершилось; пробую поднять снова');
    onRecoveryNotice?.call('Ядро неожиданно остановилось. Перезапускаю VPN…',
        error: false);
    unawaited(_recoverProcess(jsonEncode(profile.toJson()), _generation));
  }

  Future<void> _readMacElevatedLog(ServerProfile profile) async {
    final file = _macElevatedLog;
    if (file == null || !await file.exists()) return;
    try {
      final lines = await file.readAsLines();
      if (_macLogLineCount > lines.length) _macLogLineCount = 0;
      for (final line in lines.skip(_macLogLineCount)) {
        _captureLog(line, profile);
      }
      _macLogLineCount = lines.length;
    } on Object {
      // A partially written line is picked up on the next poll.
    }
  }

  Future<bool> _macElevatedProcessAlive(int pid) async {
    try {
      final result = await Process.run(
          '/bin/ps', ['-ww', '-p', '$pid', '-o', 'stat=,command=']);
      final status = result.stdout.toString().trim();
      final separator = status.indexOf(RegExp(r'\s'));
      final config = _runtimeConfig;
      return result.exitCode == 0 &&
          separator > 0 &&
          !status.startsWith('Z') &&
          config != null &&
          status.substring(separator).trim() ==
              '$executable run -c ${config.path}';
    } on Object {
      return false;
    }
  }

  String _shellQuote(String value) => "'${value.replaceAll("'", "'\\''")}'";

  String _appleScriptQuote(String value) =>
      '"${value.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"';

  Future<String> _runMacAdminCommand(String command) async {
    String? password;
    try {
      password =
          await _macKeychainChannel.invokeMethod<String>('getAdminPassword');
    } on Object catch (error) {
      _writeLifecycleLog(
          'Не удалось прочитать пароль из macOS Keychain: $error');
    }

    final hadStoredPassword = password != null;
    for (var attempt = 0; attempt < 2; attempt++) {
      password ??= await _requestMacAdminPassword();
      final usernameResult = await Process.run('/usr/bin/id', ['-un']);
      if (usernameResult.exitCode != 0) {
        throw const FormatException(
            'Не удалось определить пользователя macOS.');
      }
      final username = usernameResult.stdout.toString().trim();
      final script = '''
try
  set resultText to do shell script ${_appleScriptQuote(command)} user name ${_appleScriptQuote(username)} password ${_appleScriptQuote(password)} with administrator privileges
  return "GHOSTBOX_OK:" & resultText
on error errorText number errorNumber
  return "GHOSTBOX_ERROR:" & errorNumber & ":" & errorText
end try
''';
      final (exitCode, stdout, stderr) = await _runAppleScript(script);
      final result = stdout.trim();
      if (exitCode == 0 && result.startsWith('GHOSTBOX_OK:')) {
        if (!hadStoredPassword || attempt > 0) {
          try {
            await _macKeychainChannel
                .invokeMethod<void>('setAdminPassword', {'password': password});
          } on Object catch (error) {
            _writeLifecycleLog(
                'Не удалось сохранить пароль в macOS Keychain: $error');
          }
        }
        return result.substring('GHOSTBOX_OK:'.length);
      }

      final errorText = result.startsWith('GHOSTBOX_ERROR:')
          ? result.substring('GHOSTBOX_ERROR:'.length)
          : '$stderr $stdout'.trim();
      if (hadStoredPassword && attempt == 0) {
        try {
          await _macKeychainChannel.invokeMethod<void>('deleteAdminPassword');
        } on Object {
          // A stale entry must not block the user from entering a new password.
        }
        password = null;
        continue;
      }
      throw FormatException(
          'macOS не разрешил выполнить команду с правами администратора: $errorText');
    }
    throw const FormatException(
        'Не удалось выполнить команду с правами администратора macOS.');
  }

  Future<String> _requestMacAdminPassword() async {
    const script = '''
try
  set answer to display dialog "Введите пароль учётной записи macOS. GhostBox сохранит его в Keychain, чтобы не спрашивать при следующих подключениях." default answer "" with hidden answer buttons {"Отмена", "Продолжить"} default button "Продолжить"
  return "GHOSTBOX_PASSWORD:" & text returned of answer
on error errorText number errorNumber
  return "GHOSTBOX_ERROR:" & errorNumber & ":" & errorText
end try
''';
    final (exitCode, stdout, stderr) = await _runAppleScript(script);
    final output = stdout.trim();
    if (exitCode == 0 && output.startsWith('GHOSTBOX_PASSWORD:')) {
      final password = output.substring('GHOSTBOX_PASSWORD:'.length);
      if (password.isNotEmpty) return password;
    }
    throw FormatException(
        'Пароль администратора macOS не введён: ${output.isEmpty ? stderr.trim() : output}');
  }

  Future<(int, String, String)> _runAppleScript(String script) async {
    final process = await Process.start('/usr/bin/osascript', ['-']);
    final stdoutFuture = process.stdout.transform(utf8.decoder).join();
    final stderrFuture = process.stderr.transform(utf8.decoder).join();
    process.stdin.write(script);
    await process.stdin.close();
    final exitCode = await process.exitCode.timeout(const Duration(minutes: 3));
    return (exitCode, await stdoutFuture, await stderrFuture);
  }

  Future<void> _recoverProcess(String profile, int generation) async {
    const delays = [500, 1200, 2500];
    for (final delayMs in delays) {
      if (!_shouldStayConnected || generation != _generation) break;
      _restartCount++;
      _writeLifecycleLog(
          'Повторный запуск ядра $_restartCount/${delays.length} через ${delayMs}мс');
      await Future<void>.delayed(Duration(milliseconds: delayMs));
      if (!_shouldStayConnected || generation != _generation) break;
      try {
        var restarted = false;
        await _serializeCoreOperation(() async {
          if (!_shouldStayConnected || generation != _generation) return;
          if (Platform.isMacOS &&
              (settings.connectionMode == 'tun' ||
                  settings.connectionMode == 'mixed')) {
            // The privileged core may die before macOS finishes removing its
            // utun interface and routes. Confirm cleanup before reusing the
            // tunnel, just as the initial-start rollback path does.
            await _rollbackMacElevatedStart();
          }
          if (Platform.isWindows &&
              name == 'sing-box' &&
              (settings.connectionMode == 'tun' ||
                  settings.connectionMode == 'mixed')) {
            // sing-box can exit while Wintun's device instance is still
            // registered. Remove that stale instance before retrying with the
            // same adapter name, otherwise WintunCreateAdapter reports
            // ERROR_ALREADY_EXISTS and opening the old device fails.
            final removed =
                await WindowsCoreLifecycle.cleanupGhostBoxTunAdapter();
            if (removed) {
              _writeLifecycleLog(
                  'Перед повторным запуском удалён зависший Wintun ghostbox0');
            }
          }
          await _startProcess(profile);
          restarted = true;
        });
        if (restarted) {
          _recoveryInProgress = false;
          return;
        }
        break;
      } on Object catch (error) {
        if (generation != _generation) return;
        _lastError = _formatStartError(error);
        _writeLifecycleLog(
            'Повторный запуск $_restartCount не удался: $_lastError');
      }
    }
    if (generation != _generation) return;
    _recoveryInProgress = false;
    if (_shouldStayConnected) {
      _shouldStayConnected = false;
      _state = VpnState.error;
      _lastError ??= 'Не удалось поднять ядро после трёх попыток.';
      _writeLifecycleLog('Автоперезапуски ядра исчерпаны');
    }
  }

  String _formatStartError(Object? error) {
    final detail = error is FormatException
        ? error.message
        : error is ProcessException
            ? [error.message, 'OS error ${error.errorCode}']
                .whereType<String>()
                .where((value) => value.trim().isNotEmpty)
                .join(' ')
            : error?.toString() ?? '';
    final lower = detail.toLowerCase();
    if (Platform.isWindows &&
        (lower.contains('required privilege is not held') ||
            lower.contains('operation requires elevation') ||
            lower.contains('error 740') ||
            error is ProcessException && error.errorCode == 740)) {
      return 'Windows не предоставила ядру права администратора для TUN. Закройте GhostBox, запустите его через «Запуск от имени администратора» и подтвердите запрос UAC.';
    }
    if (Platform.isWindows &&
        (lower.contains('cannot create a file when that file already exists') ||
            lower.contains('open existing adapter: element not found'))) {
      return 'Windows не смогла создать TUN ghostbox0: остался конфликтующий Wintun-адаптер. $detail';
    }
    if (Platform.isWindows &&
        (lower.contains('wintun.dll') ||
            lower.contains('specified module could not be found') ||
            error is ProcessException && error.errorCode == 126)) {
      return 'Windows не смогла загрузить sing-box или Wintun. Переустановите полный GhostBox Setup/ZIP: рядом с vendor/bin/sing-box.exe должны быть wintun.dll и библиотеки Visual C++.';
    }
    if (Platform.isMacOS &&
        (lower.contains('operation not permitted') ||
            lower.contains('permission denied') ||
            lower.contains('not authorized'))) {
      return 'macOS не разрешила ядру создать TUN. Подтвердите системный запрос администратора и повторите подключение.';
    }
    if (error is FormatException) return error.message;
    if (error is ProcessException) {
      final suffix = detail.isEmpty ? '' : ' ($detail)';
      return 'Не удалось запустить ядро $name. Проверьте файлы сборки и права запуска.$suffix';
    }
    return detail.isEmpty ? 'Неизвестная ошибка запуска ядра.' : detail;
  }

  void _writeLifecycleLog(String message) {
    _logs.add(message);
    if (_logs.length > 100) _logs.removeAt(0);
    _coreLogWriteQueue =
        _coreLogWriteQueue.then((_) => _appendPersistentLog(message));
  }

  @override
  Future<void> disconnect() => _serializeCoreOperation(_disconnect);

  Future<void> _disconnect() async {
    _generation++;
    _shouldStayConnected = false;
    _initializing = false;
    _macElevatedMonitor?.cancel();
    _macElevatedMonitor = null;
    final process = _process;
    _process = null;
    await _stderr?.cancel();
    _stderr = null;
    await _stdout?.cancel();
    _stdout = null;
    process?.kill(ProcessSignal.sigterm);
    if (process != null) {
      try {
        await process.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        try {
          await process.exitCode.timeout(const Duration(seconds: 2));
        } on TimeoutException {
          _process = process;
          _state = VpnState.error;
          _lastError = 'Не удалось подтвердить завершение ядра $name.';
          rethrow;
        }
      }
      _runningCores.remove(this);
    }
    final elevatedPid = _macElevatedPid;
    if (Platform.isMacOS && elevatedPid != null) {
      try {
        await _stopMacElevated(elevatedPid);
      } on Object catch (error) {
        _state = VpnState.error;
        _lastError = 'Не удалось остановить macOS TUN: $error';
        rethrow;
      }
      for (var attempt = 0; attempt < 10; attempt++) {
        if (!await _macElevatedProcessAlive(elevatedPid)) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (await _macElevatedProcessAlive(elevatedPid)) {
        _macElevatedPid = elevatedPid;
        _state = VpnState.error;
        _lastError =
            'macOS не завершила ядро TUN. Подтвердите остановку с правами администратора.';
        throw StateError(_lastError!);
      }
      _macElevatedPid = null;
      _runningCores.remove(this);
    }
    final stoppedTunnelInterface = _macTunnelInterface;
    if (Platform.isMacOS && stoppedTunnelInterface != null) {
      final routeInterface = await _macRouteInterface('1.1.1.1');
      final remainingTunnelInterfaces = await _macGhostBoxTunInterfaces();
      if (routeInterface == stoppedTunnelInterface ||
          remainingTunnelInterfaces.contains(stoppedTunnelInterface)) {
        _state = VpnState.error;
        _lastError =
            'После остановки VPN маршрут или интерфейс GhostBox TUN остался активен ($stoppedTunnelInterface).';
        throw StateError(_lastError!);
      }
    }
    final previousRouteInterface = _macPreviousRouteInterface;
    if (Platform.isMacOS && previousRouteInterface != null) {
      final routeInterface = await _macRouteInterface('1.1.1.1');
      if (routeInterface != previousRouteInterface) {
        _state = VpnState.error;
        _lastError =
            'Исходный маршрут macOS через $previousRouteInterface не восстановился${routeInterface == null ? '' : ' (сейчас $routeInterface)'}.';
        throw StateError(_lastError!);
      }
    }
    await _cleanupConfig();
    _startedAt = null;
    _state = VpnState.disconnected;
    _recoveryInProgress = false;
    _macPreviousRouteInterface = null;
    _macTunnelInterface = null;
    _macPreviousTunInterfaces.clear();
    _runningCores.remove(this);
  }

  Future<void> _stopMacElevated(int pid) async {
    final config = _runtimeConfig;
    if (config == null) return;
    // PID reuse must never turn a delayed stop into killing an unrelated app.
    final expected = _shellQuote('$executable run -c ${config.path}');
    // Let sing-box handle SIGTERM so its route manager can remove the routes
    // it installed. SIGKILL here can leave macOS with GhostBox's split default
    // routes after the TUN interface disappears, breaking all connectivity.
    final command =
        'owned() { [ "\$(/bin/ps -ww -p $pid -o command=)" = $expected ]; }; '
        'if owned; then /bin/kill -TERM $pid 2>/dev/null || true; '
        'i=0; while [ \$i -lt 120 ] && owned; do '
        '/bin/sleep 0.1; i=\$((i + 1)); done; fi';
    try {
      await _runMacAdminCommand(command);
      if (await _macElevatedProcessAlive(pid)) {
        throw StateError('macOS TUN не завершился после команды остановки.');
      }
    } on Object catch (error) {
      _writeLifecycleLog(
          'Не удалось штатно остановить привилегированное ядро TUN: $error');
      rethrow;
    }
  }

  Future<void> _cleanupConfig() async {
    final directory = _runtimeDirectory;
    _runtimeDirectory = null;
    _runtimeConfig = null;
    if (directory != null && await directory.exists())
      await directory.delete(recursive: true);
  }

  void _validateProfile(ServerProfile p) {
    final xrayProtocols = {
      'vless',
      'vmess',
      'trojan',
      'shadowsocks',
      'socks',
      'http'
    };
    final singBoxProtocols = {
      ...xrayProtocols,
      'hysteria',
      'hysteria2',
      'tuic',
      'shadowtls',
      'anytls'
    };
    if (!(name == 'xray' ? xrayProtocols : singBoxProtocols)
        .contains(p.protocol)) {
      throw FormatException(
          'Протокол ${p.protocol.toUpperCase()} не поддерживается ядром $name. Выберите совместимое ядро.');
    }
    if (p.address.trim().isEmpty || p.port < 1 || p.port > 65535) {
      throw const FormatException(
          'У сервера неверный адрес или порт. Проверьте ссылку подписки.');
    }
    if (['vless', 'vmess'].contains(p.protocol) &&
        (p.uuid == null ||
            !RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
                .hasMatch(p.uuid!))) {
      throw const FormatException(
          'В профиле отсутствует корректный UUID. Обновите подписку или ссылку.');
    }
    final xrayNetworks = {
      'tcp',
      'raw',
      'ws',
      'websocket',
      'grpc',
      'xhttp',
      'splithttp',
      'httpupgrade',
      'kcp',
      'mkcp',
      'quic'
    };
    final singBoxNetworks = {
      'tcp',
      'raw',
      'ws',
      'websocket',
      'grpc',
      'httpupgrade',
      'quic',
      'http',
      // Available in sing-box downstream builds compiled with `with_xhttp`.
      'xhttp',
      'splithttp',
    };
    if (!(name == 'xray' ? xrayNetworks : singBoxNetworks)
        .contains(p.network)) {
      throw FormatException(p.network == 'xhttp' || p.network == 'splithttp'
          ? 'XHTTP требует ядро Xray. Переключите ядро на Xray в настройках.'
          : 'Транспорт ${p.network} не поддерживается ядром $name.');
    }
    if (p.security != null &&
        p.security != 'none' &&
        p.security != 'tls' &&
        p.security != 'reality') {
      throw FormatException('Защита ${p.security} пока не поддерживается.');
    }
    if (p.security == 'reality') {
      final key = _rawString(p, 'pbk', 'publicKey');
      if (key == null || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(key)) {
        throw const FormatException(
            'В профиле REALITY нет корректного публичного ключа (pbk). Обновите подписку.');
      }
      if (p.protocol != 'vless') {
        throw const FormatException(
            'REALITY поддерживается здесь только для VLESS.');
      }
      if (_rawString(p, 'sni', 'serverName') == null) {
        throw const FormatException(
            'В профиле REALITY нет имени сервера (SNI). Обновите подписку.');
      }
      final shortId = _rawString(p, 'sid', 'shortId');
      if (shortId != null &&
          !RegExp(r'^(?:[0-9a-fA-F]{2}){1,8}$').hasMatch(shortId)) {
        throw const FormatException(
            'В профиле REALITY неверный short ID. Обновите подписку.');
      }
    }
    if (p.protocol == 'trojan' &&
        _rawString(p, 'password') == null &&
        p.uuid == null) {
      throw const FormatException('В профиле Trojan отсутствует пароль.');
    }
    if (p.protocol == 'shadowsocks' &&
        (_rawString(p, 'method', 'cipher') == null ||
            _rawString(p, 'password', 'secret') == null)) {
      throw const FormatException(
          'Проверьте метод шифрования и пароль Shadowsocks.');
    }
    if (p.network == 'xhttp' || p.network == 'splithttp') {
      if (p.security == 'reality' && p.protocol != 'vless') {
        throw const FormatException(
            'XHTTP + REALITY поддерживается для VLESS.');
      }
      final mode = _rawString(p, 'mode');
      if (mode != null &&
          !{'auto', 'packet-up', 'stream-up', 'stream-one'}.contains(mode)) {
        throw FormatException('Неизвестный режим XHTTP: $mode');
      }
    }
  }

  String? _rawString(ServerProfile p, String primary, [String? fallback]) {
    final value = p.raw[primary] ?? (fallback == null ? null : p.raw[fallback]);
    final result = value?.toString().trim();
    return result == null || result.isEmpty ? null : result;
  }

  String _configError(ServerProfile p, String output) {
    final lower = output.toLowerCase();
    final tunMode =
        settings.connectionMode == 'tun' || settings.connectionMode == 'mixed';
    if (Platform.isWindows &&
        tunMode &&
        name == 'sing-box' &&
        (lower.contains('wintun') ||
            lower.contains('adapter') ||
            lower.contains('interface') && lower.contains('create'))) {
      return 'sing-box не смог создать Windows TUN-адаптер. Запустите GhostBox с правами администратора, проверьте vendor/bin/wintun.dll и удалите отключённый GhostBox/Wintun адаптер в диспетчере устройств.';
    }
    if (Platform.isWindows &&
        tunMode &&
        (lower.contains('required privilege is not held') ||
            lower.contains('operation requires elevation') ||
            lower.contains('error 740') ||
            lower.contains('access is denied'))) {
      return 'Windows не предоставила ядру права администратора для TUN. Закройте GhostBox, запустите его через «Запуск от имени администратора» и подтвердите запрос UAC.';
    }
    if (Platform.isMacOS &&
        tunMode &&
        (lower.contains('operation not permitted') ||
            lower.contains('permission denied') ||
            lower.contains('not authorized'))) {
      return 'macOS не разрешила ядру создать TUN. Подтвердите системный запрос администратора и повторите подключение.';
    }
    if (tunMode &&
        Platform.isLinux &&
        (lower.contains('operation not permitted') ||
            lower.contains('permission denied') ||
            lower.contains('/dev/net/tun'))) {
      if (lower.contains('/dev/net/tun') &&
          lower.contains('no such file or directory') &&
          !lower.contains('permission denied') &&
          !lower.contains('operation not permitted')) {
        return 'Не найден /dev/net/tun. Включите TUN в системе и проверьте, что устройство доступно.';
      }
      return '$name не получил доступ к TUN. Проверьте /dev/net/tun и CAP_NET_ADMIN для выбранного ядра.';
    }
    if (name == 'sing-box' &&
        (p.network == 'xhttp' || p.network == 'splithttp') &&
        (lower.contains('xhttp') || lower.contains('transport'))) {
      return 'Эта сборка sing-box не приняла XHTTP. Нужна сборка sing-box-lx с тегом with_xhttp.';
    }
    if (lower.contains('address already in use') || lower.contains('bind:')) {
      return 'Локальный порт ${settings.localPort} занят. Смените порт в расширенных настройках.';
    }
    if (lower.contains('utls') || lower.contains('with_utls')) {
      return 'Это ядро sing-box собрано без uTLS. Для REALITY выберите Xray.';
    }
    if (lower.contains('reality') || lower.contains('public key')) {
      return 'Проверьте параметры REALITY в профиле: публичный ключ, SNI и short ID.';
    }
    if (lower.contains('invalid') && lower.contains('uuid')) {
      return 'В профиле неверный UUID. Обновите подписку.';
    }
    final detail = output
        .trim()
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .lastOrNull;
    final safeDetail = detail == null ? null : _safeLog(detail, p);
    return 'Ядро $name отклонило конфигурацию ${p.protocol.toUpperCase()}/${p.network}${safeDetail == null ? '' : ': ${safeDetail.length > 220 ? '${safeDetail.substring(0, 220)}…' : safeDetail}'}';
  }

  String _safeLog(String line, ServerProfile p) {
    var safe = line;
    final sensitiveValues = <String?>[
      p.uuid,
      _rawString(p, 'pbk', 'publicKey'),
      _rawString(p, 'password'),
      _rawString(p, 'sid', 'shortId'),
      for (final entry in p.raw.entries)
        if (RegExp(r'(pass|secret|token|auth|uuid|key)', caseSensitive: false)
            .hasMatch(entry.key))
          entry.value?.toString(),
    ];
    for (final value in sensitiveValues) {
      if (value != null && value.isNotEmpty)
        safe = safe.replaceAll(value, '•••');
    }
    return safe;
  }

  void _captureLog(String line, ServerProfile profile,
      {bool toStderr = false}) {
    final safe = _safeLog(
        line.length > 16384 ? line.substring(0, 16384) : line, profile);
    _logs.add(safe);
    if (_logs.length > 100) _logs.removeAt(0);
    if (toStderr) stderr.writeln('[$name] $safe');
    _coreLogWriteQueue = _appendPersistentLog(safe);
  }

  Future<void> _appendPersistentLog(String line) async {
    final timestamp = DateTime.now().toLocal().toIso8601String();
    await GhostBoxLogStore.instance
        .append('$timestamp  [$name] $line', core: true);
  }

  Map<String, dynamic> makeConfig(ServerProfile p) {
    final customKey = name.toLowerCase().contains('xray')
        ? '_customXrayConfig'
        : '_customSingBoxConfig';
    final custom = p.raw[customKey];
    if (custom is Map) {
      final config = Map<String, dynamic>.from(custom);
      if (config['inbounds'] is! List || config['outbounds'] is! List) {
        throw const FormatException(
            'Пользовательский JSON должен содержать inbounds и outbounds');
      }
      final result = jsonDecode(jsonEncode(config)) as Map<String, dynamic>;
      for (final inbound in (result['inbounds'] as List).whereType<Map>()) {
        // The application owns these listeners for health checks, system proxy
        // and Android's upstream bridge. Other user-configured ports stay intact.
        if (inbound['tag'] == 'local') {
          inbound[name == 'xray' ? 'port' : 'listen_port'] = settings.localPort;
        }
        if (inbound['tag'] == 'http-probe') {
          final port = int.tryParse('${p.raw['_ghostboxHttpProbePort'] ?? ''}');
          if (port != null && port > 0)
            inbound[name == 'xray' ? 'port' : 'listen_port'] = port;
        }
      }
      return result;
    }
    final routing = SplitRoutingPlan.fromSettings(settings);
    if (routing.targets.hasApps && !Platform.isAndroid) {
      throw const FormatException(
          'app:<package> маршрутизация доступна только в Android Sing-box TUN.');
    }
    final q = p.raw.map((k, v) => MapEntry(k, v?.toString()))
      ..removeWhere((_, value) => value == null || value.isEmpty);
    final usesTls = p.security == 'tls' ||
        p.security == 'reality' ||
        p.protocol == 'hysteria' ||
        p.protocol == 'hysteria2' ||
        p.protocol == 'tuic';
    if (name == 'sing-box') {
      final outbound = <String, dynamic>{
        'type': p.protocol,
        'tag': 'proxy',
        'server': p.address,
        'server_port': p.port,
        if (p.uuid != null && ['vless', 'vmess', 'tuic'].contains(p.protocol))
          'uuid': p.uuid
      };
      if (p.protocol == 'vless' && q['flow'] != null) {
        outbound['flow'] = q['flow'];
      }
      if (p.protocol == 'vmess') {
        outbound['security'] = q['scy'] ?? q['security'] ?? 'auto';
        outbound['alter_id'] =
            int.tryParse(q['aid'] ?? q['alterId'] ?? '0') ?? 0;
      }
      if (p.protocol == 'trojan')
        outbound['password'] = q['password'] ?? p.uuid;
      if (p.protocol == 'shadowsocks') {
        outbound['method'] = q['method'] ?? q['cipher'] ?? 'aes-128-gcm';
        outbound['password'] = q['password'] ?? q['secret'] ?? p.uuid ?? '';
      }
      if (p.protocol == 'socks' || p.protocol == 'http') {
        if ((q['username'] ?? q['user']) != null)
          outbound['username'] = q['username'] ?? q['user'];
        if ((q['password'] ?? q['pass']) != null)
          outbound['password'] = q['password'] ?? q['pass'];
      }
      if (p.protocol == 'hysteria2' || p.protocol == 'hysteria') {
        outbound['password'] = q['password'] ?? q['auth'] ?? p.uuid ?? '';
        if ((q['obfs'] ?? q['obfsType']) != null) {
          outbound['obfs'] = {
            'type': q['obfs'] ?? q['obfsType'],
            if ((q['obfsPassword'] ?? q['obfs-password']) != null)
              'password': q['obfsPassword'] ?? q['obfs-password']
          };
        }
      }
      if (p.protocol == 'tuic') {
        outbound['password'] = q['password'] ?? '';
        outbound['congestion_control'] =
            q['congestion_control'] ?? q['congestionControl'] ?? 'bbr';
        outbound['udp_relay_mode'] = q['udp_relay_mode'] ?? 'native';
      }
      if (settings.tcpFastOpen) outbound['tcp_fast_open'] = true;
      if (settings.udpFragment) outbound['udp_fragment'] = true;
      if (p.security == 'tls' ||
          p.security == 'reality' ||
          ['hysteria2', 'tuic'].contains(p.protocol)) {
        outbound['tls'] = {
          'enabled': true,
          if (settings.tlsFragmentEnabled) ...{
            'fragment': true,
            'fragment_fallback_delay': '${settings.fragmentFallbackDelayMs}ms',
          },
          if (settings.fragmentRecord) 'record_fragment': true,
          if ((q['sni'] ?? q['serverName']) != null)
            'server_name': q['sni'] ?? q['serverName'],
          if (q['alpn'] != null)
            'alpn': q['alpn']!
                .split(',')
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)
                .toList(),
          if (q['insecure'] == '1' || q['insecure'] == 'true') 'insecure': true,
          if (p.security == 'reality')
            'utls': {
              'enabled': true,
              'fingerprint': q['fp'] ?? q['fingerprint'] ?? 'chrome'
            },
          if (p.security == 'reality')
            'reality': {
              'enabled': true,
              if ((q['pbk'] ?? q['publicKey']) != null)
                'public_key': q['pbk'] ?? q['publicKey'],
              if ((q['sid'] ?? q['shortId']) != null)
                'short_id': q['sid'] ?? q['shortId']
            }
        };
      }
      if (p.network == 'ws' || p.network == 'websocket')
        outbound['transport'] = {
          'type': 'ws',
          if (q['path'] != null) 'path': q['path'],
          if (q['host'] != null) 'headers': {'Host': q['host']},
          if (int.tryParse(q['maxEarlyData'] ?? '') != null)
            'max_early_data': int.parse(q['maxEarlyData']!),
          if (q['earlyDataHeaderName'] != null)
            'early_data_header_name': q['earlyDataHeaderName'],
        };
      if (p.network == 'grpc')
        outbound['transport'] = {
          'type': 'grpc',
          if (q['serviceName'] != null) 'service_name': q['serviceName']
        };
      if (p.network == 'http') {
        outbound['transport'] = {
          'type': 'http',
          if (q['path'] != null) 'path': q['path'],
          if (q['host'] != null) 'host': [q['host']],
          if (q['method'] != null) 'method': q['method'],
        };
      }
      if (p.network == 'xhttp' || p.network == 'splithttp') {
        final headers = <String, String>{};
        final rawHeaders = q['headers'];
        if (rawHeaders != null) {
          try {
            final decoded = jsonDecode(rawHeaders);
            if (decoded is Map) {
              for (final entry in decoded.entries) {
                headers[entry.key.toString()] = entry.value.toString();
              }
            }
          } on FormatException {
            // Share links sometimes carry an opaque headers parameter.
          }
        }
        final clientHeaders = p.raw['_ghostboxHeaders'];
        if (clientHeaders is Map) {
          for (final entry in clientHeaders.entries) {
            headers.putIfAbsent(
                entry.key.toString(), () => entry.value.toString());
          }
        }
        headers.removeWhere((key, _) => key.toLowerCase() == 'host');
        outbound['transport'] = {
          'type': 'xhttp',
          'mode': q['mode'] ?? 'auto',
          'path': q['path'] ?? '/',
          if ((q['host'] ?? q['authority']) != null)
            'host': q['host'] ?? q['authority'],
          if (headers.isNotEmpty) 'headers': headers,
          if (q['xPaddingBytes'] != null) 'x_padding_bytes': q['xPaddingBytes'],
          if (q['noGrpcHeader'] == '1' || q['noGrpcHeader'] == 'true')
            'no_grpc_header': true,
        };
      }
      if (p.network == 'httpupgrade')
        outbound['transport'] = {
          'type': 'httpupgrade',
          if (q['path'] != null) 'path': q['path'],
          if (q['host'] != null) 'host': q['host'],
        };
      if (p.network == 'quic') outbound['transport'] = {'type': 'quic'};
      final rawExclusions = p.raw['_tunExcludeAddresses'];
      final routeExclusions = rawExclusions is List
          ? rawExclusions.map((value) => value.toString()).toList()
          : <String>[];
      // Resolve the VPN endpoint directly: resolving it through its own
      // outbound creates a DNS bootstrap cycle before a tunnel can connect.
      outbound['domain_resolver'] = {'server': 'endpoint-resolver'};
      final dnsConfig = _singBoxDnsConfig(routing);
      return {
        'log': {
          'level': settings.logLevel == 'warning' ? 'warn' : settings.logLevel
        },
        'dns': dnsConfig,
        'inbounds': [
          if (settings.connectionMode == 'tun' ||
              settings.connectionMode == 'mixed')
            {
              'type': 'tun',
              'tag': 'tun-in',
              if (!Platform.isMacOS && !Platform.isIOS)
                'interface_name': 'ghostbox0',
              'address': ['172.19.0.1/30', 'fdfe:dcba:9876::1/126'],
              'mtu': Platform.isAndroid || Platform.isIOS || Platform.isMacOS
                  ? 1500
                  : 9000,
              'auto_route': true,
              if (!Platform.isMacOS) 'strict_route': true,
              if (routeExclusions.isNotEmpty)
                'route_exclude_address': routeExclusions,
            },
          if (p.raw['_tunBridge'] != true)
            {
              'type': 'mixed',
              'tag': 'local',
              'listen': '127.0.0.1',
              'listen_port': settings.localPort
            },
          if (int.tryParse('${p.raw['_ghostboxHttpProbePort'] ?? ''}')
              case final port?)
            {
              'type': 'http',
              'tag': 'http-probe',
              'listen': '127.0.0.1',
              'listen_port': port,
            },
        ],
        'outbounds': [
          outbound,
          {'type': 'direct', 'tag': 'direct'}
        ],
        'route': {
          'default_domain_resolver': {'server': 'endpoint-resolver'},
          if (settings.connectionMode == 'tun' ||
              settings.connectionMode == 'mixed')
            'auto_detect_interface': true,
          'rules': [
            if (settings.connectionMode == 'tun' ||
                settings.connectionMode == 'mixed')
              {'port': 53, 'action': 'hijack-dns'},
            {
              'inbound': ['http-probe'],
              'action': 'route',
              'outbound': 'proxy'
            },
            ...routing.singBoxRules,
          ],
          if (routing.targets.hasDomains || routing.blocked.hasDomains)
            'rule_set': routing.singBoxRuleSets,
          'final': routing.finalOutbound
        }
      };
    }
    final stream = <String, dynamic>{
      'network': switch (p.network) {
        'raw' => 'tcp',
        'websocket' => 'ws',
        'splithttp' => 'xhttp',
        'mkcp' => 'kcp',
        _ => p.network,
      },
      'security': p.security ?? 'none'
    };
    if (p.security == 'tls') {
      stream['tlsSettings'] = {
        if ((q['sni'] ?? q['serverName']) != null)
          'serverName': q['sni'] ?? q['serverName'],
        if (q['fp'] != null) 'fingerprint': q['fp'],
        if (q['alpn'] != null)
          'alpn': q['alpn']!
              .split(',')
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toList(),
        if (q['allowInsecure'] == '1' ||
            q['allowInsecure'] == 'true' ||
            q['insecure'] == '1')
          'allowInsecure': true,
      };
    }
    if (p.security == 'reality') {
      stream['realitySettings'] = {
        'serverName': q['sni'] ?? q['serverName'] ?? '',
        'publicKey': q['pbk'] ?? q['publicKey'],
        if ((q['sid'] ?? q['shortId']) != null)
          'shortId': q['sid'] ?? q['shortId'],
        if (q['fp'] != null) 'fingerprint': q['fp'],
      };
    }
    if (p.network == 'ws' || p.network == 'websocket')
      stream['wsSettings'] = {
        'path': q['path'] ?? '/',
        if (q['host'] != null) 'headers': {'Host': q['host']},
        if (int.tryParse(q['maxEarlyData'] ?? '') != null)
          'maxEarlyData': int.parse(q['maxEarlyData']!),
        if (q['earlyDataHeaderName'] != null)
          'earlyDataHeaderName': q['earlyDataHeaderName'],
      };
    if (p.network == 'grpc')
      stream['grpcSettings'] = {
        'serviceName': q['serviceName'] ?? '',
        if (q['authority'] != null) 'authority': q['authority'],
        if (q['mode'] == 'multi') 'multiMode': true,
      };
    if (p.network == 'xhttp' || p.network == 'splithttp') {
      final rawExtra = p.raw['extra'] ??
          (p.raw['xhttpSettings'] is Map
              ? (p.raw['xhttpSettings'] as Map)['extra']
              : null);
      dynamic decodedExtra;
      if (rawExtra is String && rawExtra.isNotEmpty) {
        try {
          decodedExtra = jsonDecode(rawExtra);
        } on FormatException {
          throw const FormatException('Параметр XHTTP extra должен быть JSON.');
        }
      } else if (rawExtra is Map || rawExtra is List) {
        decodedExtra = rawExtra;
      }
      if (settings.aggressiveXhttpCleanup) {
        final extra = decodedExtra is Map
            ? Map<String, dynamic>.from(decodedExtra)
            : <String, dynamic>{};
        final xmux = Map<String, dynamic>.from(
            extra['xmux'] as Map? ?? const <String, dynamic>{});
        // Keep the XHTTP session pool small and retire transports quickly on
        // low-memory devices. The Xray schema forbids maxConnections alongside
        // maxConcurrency. Negative keepalive disables idle HTTP/2 keepalives.
        xmux
          ..remove('maxConnections')
          ..addAll({
            'maxConcurrency': '1-2',
            'cMaxReuseTimes': '4-8',
            'hMaxRequestTimes': '50-100',
            'hMaxReusableSecs': '30-60',
            'hKeepAlivePeriod': -1,
          });
        extra['xmux'] = xmux;
        decodedExtra = extra;
      }
      final headers = <String, String>{};
      final rawHeaders = q['headers'];
      if (rawHeaders != null) {
        try {
          final decoded = jsonDecode(rawHeaders);
          if (decoded is Map) {
            for (final entry in decoded.entries) {
              headers[entry.key.toString()] = entry.value.toString();
            }
          }
        } on FormatException {
          // Ignore opaque headers parameters; Xray expects a JSON object.
        }
      }
      final clientHeaders = p.raw['_ghostboxHeaders'];
      if (clientHeaders is Map) {
        for (final entry in clientHeaders.entries) {
          headers.putIfAbsent(
              entry.key.toString(), () => entry.value.toString());
        }
      }
      headers.removeWhere((key, _) => key.toLowerCase() == 'host');
      stream['xhttpSettings'] = {
        if (q['path'] != null) 'path': q['path'],
        if (q['host'] != null) 'host': q['host'],
        if (q['mode'] != null) 'mode': q['mode'],
        if (decodedExtra != null) 'extra': decodedExtra,
        if (headers.isNotEmpty) 'headers': headers,
      };
    }
    if (p.network == 'httpupgrade')
      stream['httpupgradeSettings'] = {
        if (q['path'] != null) 'path': q['path'],
        if (q['host'] != null) 'host': q['host'],
      };
    if (p.network == 'kcp' || p.network == 'mkcp') {
      stream['kcpSettings'] = {
        if (q['seed'] != null) 'seed': q['seed'],
        if (q['headerType'] != null) 'header': {'type': q['headerType']},
      };
    }
    if (p.network == 'quic') {
      stream['quicSettings'] = {
        if (q['key'] != null) 'key': q['key'],
        if (q['headerType'] != null) 'header': {'type': q['headerType']},
      };
    }
    stream['sockopt'] = {
      'tcpFastOpen': settings.tcpFastOpen,
      if (settings.tlsFragmentEnabled && usesTls)
        'dialerProxy': 'ghostbox-fragment',
    };
    final rules = <Map<String, dynamic>>[
      if (settings.connectionMode == 'tun' ||
          settings.connectionMode == 'mixed')
        {
          'type': 'field',
          'network': 'tcp,udp',
          'port': '53',
          'inboundTag': ['tun-in', 'local'],
          'outboundTag': 'dns-out'
        },
      // Built-in resolver traffic must not be caught by a split/default rule.
      {
        'type': 'field',
        'inboundTag': ['ghostbox-dns-proxy'],
        'outboundTag': 'proxy'
      },
      {
        'type': 'field',
        'inboundTag': ['ghostbox-dns-direct'],
        'outboundTag': 'direct'
      },
      {
        'type': 'field',
        'inboundTag': ['http-probe'],
        'outboundTag': 'proxy'
      },
      ...routing.xrayRules,
    ];
    final dnsServers = _xrayDnsServers(p.address, routing);
    return {
      'log': {'loglevel': settings.logLevel},
      'dns': {
        'servers': dnsServers,
        'queryStrategy': 'UseIP',
        'tag': 'ghostbox-dns-proxy',
        'disableFallbackIfMatch': true,
      },
      'inbounds': [
        if (settings.connectionMode == 'tun' ||
            settings.connectionMode == 'mixed')
          {
            'tag': 'tun-in',
            'protocol': 'tun',
            'settings': {
              'name': 'ghostbox0',
              'mtu': 1500,
              'gateway': ['172.19.0.1/30', 'fc00::1/64'],
              if (!Platform.isAndroid)
                'autoSystemRoutingTable': ['0.0.0.0/0', '::/0'],
              if (!Platform.isAndroid) 'autoOutboundsInterface': 'auto',
            },
            'sniffing': {
              // Domain-based split routing depends on the original host name
              // even when the user disabled optional general sniffing.
              'enabled': settings.sniffingEnabled || routing.targets.hasDomains,
              'destOverride': ['http', 'tls', 'quic'],
              // Use the sniffed SNI/Host for routing only. Replacing the
              // original destination can break TLS on CDN/virtual-host sites.
              'routeOnly': true,
            }
          },
        {
          'tag': 'local',
          'listen': '127.0.0.1',
          'port': settings.localPort,
          'protocol': 'socks',
          'settings': {'auth': 'noauth', 'udp': true},
          'sniffing': {
            'enabled': settings.sniffingEnabled || routing.targets.hasDomains,
            'destOverride': ['http', 'tls', 'quic'],
            'routeOnly': true,
          }
        },
        if (int.tryParse('${p.raw['_ghostboxHttpProbePort'] ?? ''}')
            case final port?)
          {
            'tag': 'http-probe',
            'listen': '127.0.0.1',
            'port': port,
            'protocol': 'http',
            'settings': {'allowTransparent': false},
          },
      ],
      'outbounds': [
        {
          'tag': 'proxy',
          'protocol': p.protocol,
          'settings': p.protocol == 'vless' || p.protocol == 'vmess'
              ? {
                  'vnext': [
                    {
                      'address': p.address,
                      'port': p.port,
                      'users': [
                        {
                          'id': p.uuid ?? '',
                          if (p.protocol == 'vless')
                            'encryption': q['encryption'] ?? 'none',
                          if (p.protocol == 'vmess')
                            'security': q['scy'] ?? q['security'] ?? 'auto',
                          if (p.protocol == 'vmess')
                            'alterId':
                                int.tryParse(q['aid'] ?? q['alterId'] ?? '0') ??
                                    0,
                          if (q['flow'] != null) 'flow': q['flow'],
                          if (p.protocol == 'trojan')
                            'password': q['password'] ?? p.uuid,
                        }
                      ]
                    }
                  ]
                }
              : _xrayLegacySettings(p, q),
          'streamSettings': stream
        },
        if (settings.tlsFragmentEnabled && usesTls)
          {
            'tag': 'ghostbox-fragment',
            'protocol': 'freedom',
            'settings': {
              'fragment': {
                'packets': settings.fragmentPackets,
                'length': settings.fragmentLength,
                'interval': settings.fragmentInterval,
              }
            }
          },
        {'tag': 'direct', 'protocol': 'freedom'},
        {'tag': 'block', 'protocol': 'blackhole'},
        if (settings.connectionMode == 'tun' ||
            settings.connectionMode == 'mixed')
          {'tag': 'dns-out', 'protocol': 'dns'},
      ],
      'routing': {
        // IPIfNonMatch never resolves while an explicit final rule matches.
        'domainStrategy':
            routing.targets.cidrs.isNotEmpty ? 'IPOnDemand' : 'AsIs',
        'rules': rules,
      }
    };
  }

  Map<String, dynamic> _singBoxDnsConfig(SplitRoutingPlan routing) {
    final hasSplit = routing.targets.hasDomains || routing.targets.hasApps;
    final defaultDetour = hasSplit
        ? routing.finalOutbound
        : (settings.dnsThroughProxy ? 'proxy' : 'direct');
    final splitDetour = routing.matchedOutbound;
    String tag(String name, String detour) => hasSplit ? '$name-$detour' : name;

    final servers = <Map<String, dynamic>>[
      {
        'type': 'https',
        'tag': 'endpoint-resolver',
        'server': '1.1.1.1',
        'path': '/dns-query'
      },
      if (routing.targets.hasDomains)
        {
          'type': 'fakeip',
          'tag': 'fakeip',
          'inet4_range': '198.18.0.0/15',
          'inet6_range': 'fc00::/18',
        },
      ..._singBoxDnsServers(
          detour: defaultDetour, suffix: hasSplit ? '-$defaultDetour' : ''),
      if (hasSplit)
        ..._singBoxDnsServers(detour: splitDetour, suffix: '-$splitDetour'),
    ];
    final dnsRules = <Map<String, dynamic>>[
      if (routing.blocked.hasDomains)
        {
          'rule_set': [SplitRoutingPlan.blockedDomainTag],
          'action': 'predefined',
          'rcode': 'NXDOMAIN'
        },
      // A direct split target must not receive AAAA answers on networks with
      // no native IPv6 route. Browsers can then use the A record and keep the
      // selected traffic direct instead of stalling on an unreachable v6
      // address. Existing/cached v6 flows are handled by the route fallback.
      if (routing.matchedOutbound == 'direct' && routing.targets.hasApps)
        {
          'package_name': routing.targets.appPackages,
          'query_type': [28],
          'action': 'predefined',
          'rcode': 'NOERROR',
        },
      if (routing.matchedOutbound == 'direct' && routing.targets.hasDomains)
        {
          'rule_set': [SplitRoutingPlan.splitDomainTag],
          'query_type': [28],
          'action': 'predefined',
          'rcode': 'NOERROR',
        },
      if (routing.targets.hasApps && settings.dns == 'combined')
        {
          'package_name': routing.targets.appPackages,
          'query_type': [28],
          'action': 'route',
          'server': tag('google', splitDetour),
        },
      if (routing.targets.hasApps)
        {
          'package_name': routing.targets.appPackages,
          'action': 'route',
          'server': tag(settings.dns == 'combined' ? 'cloudflare' : 'resolver',
              splitDetour),
        },
      // FakeIP gives every matching domain a stable per-session synthetic
      // destination. In sing-box 1.14.3 internal resolve lookups skip FakeIP
      // servers, so they continue to the selected Cloudflare/Google upstream
      // and populate the domain/IP reverse map used by TUN routing.
      if (routing.targets.hasDomains)
        {
          'rule_set': [SplitRoutingPlan.splitDomainTag],
          'query_type': [1, 28],
          'action': 'route',
          'server': 'fakeip',
        },
      if (routing.targets.hasDomains && settings.dns == 'combined')
        {
          'rule_set': [SplitRoutingPlan.splitDomainTag],
          'query_type': [28],
          'action': 'route',
          'server': tag('google', splitDetour),
        },
      if (routing.targets.hasDomains)
        {
          'rule_set': [SplitRoutingPlan.splitDomainTag],
          'action': 'route',
          'server': tag(settings.dns == 'combined' ? 'cloudflare' : 'resolver',
              splitDetour),
        },
      // All query types (including HTTPS/SVCB) follow the same split decision.
      // Google resolves AAAA while Cloudflare resolves other query types.
      if (settings.dns == 'combined')
        {
          'query_type': [28],
          'action': 'route',
          'server': tag('google', defaultDetour)
        },
    ];
    return {
      'servers': servers,
      // Keep DNS answers in sing-box's private runtime reverse map. This lets
      // IP-addressed follow-up connections inherit the original domain rule,
      // including hosts matched by a configured *.example suffix, without
      // persisting CDN addresses in the visible routing lists.
      'reverse_mapping': true,
      'final': settings.dns == 'combined'
          ? tag('cloudflare', defaultDetour)
          : tag('resolver', defaultDetour),
      if (dnsRules.isNotEmpty) 'rules': dnsRules,
    };
  }

  List<Map<String, dynamic>> _singBoxDnsServers(
      {required String detour, String suffix = ''}) {
    Map<String, dynamic> doh(String name, String server) => {
          'type': 'https',
          'tag': '$name$suffix',
          'server': server,
          'path': '/dns-query',
          if (detour != 'direct') 'detour': detour,
        };

    switch (settings.dns) {
      case 'system':
        return [
          <String, dynamic>{'type': 'local', 'tag': 'resolver$suffix'}
        ];
      case 'cloudflare':
        return [doh('resolver', '1.1.1.1')];
      case 'google':
        return [doh('resolver', '8.8.8.8')];
      case 'combined':
        return [doh('cloudflare', '1.1.1.1'), doh('google', '8.8.8.8')];
      case 'custom':
        return _customSingBoxDns(settings.customDnsResolver, detour,
            'resolver$suffix', 'bootstrap$suffix');
      default:
        return [
          <String, dynamic>{'type': 'local', 'tag': 'resolver$suffix'}
        ];
    }
  }

  List<Map<String, dynamic>> _customSingBoxDns(
      String value, String detour, String resolverTag, String bootstrapTag) {
    final input = value.trim();
    final bareIp = InternetAddress.tryParse(input);
    if (bareIp != null) {
      return [
        {
          'type': 'udp',
          'tag': resolverTag,
          'server': bareIp.address,
          'server_port': 53,
          if (detour != 'direct') 'detour': detour,
        }
      ];
    }
    final parsed = Uri.tryParse(input.contains('://') ? input : 'udp://$input');
    if (parsed == null || parsed.host.isEmpty) {
      throw const FormatException('Укажите IP или URL DNS-резолвера.');
    }
    final scheme = parsed.scheme.toLowerCase();
    final type = switch (scheme) {
      'https' => 'https',
      'tcp' => 'tcp',
      'udp' => 'udp',
      _ => throw const FormatException(
          'DNS поддерживает IP, udp://, tcp:// и https://.'),
    };
    final defaultPort = switch (type) {
      'https' => 443,
      _ => 53,
    };
    final ip = InternetAddress.tryParse(parsed.host);
    return [
      if (ip == null) <String, dynamic>{'type': 'local', 'tag': bootstrapTag},
      {
        'type': type,
        'tag': resolverTag,
        'server': parsed.host,
        'server_port': parsed.hasPort ? parsed.port : defaultPort,
        if (type == 'https')
          'path': parsed.path.isEmpty ? '/dns-query' : parsed.path,
        if (type == 'https' && ip == null) 'domain_resolver': bootstrapTag,
        if (detour != 'direct') 'detour': detour,
      }
    ];
  }

  List<Map<String, dynamic>> _xrayDnsServers(
      String endpointHost, SplitRoutingPlan routing) {
    final split = routing.targets.hasDomains;
    final defaultDetour = split
        ? routing.finalOutbound
        : (settings.dnsThroughProxy ? 'proxy' : 'direct');
    List<String> addresses() => switch (settings.dns) {
          'cloudflare' => ['https://1.1.1.1/dns-query'],
          'google' => ['https://8.8.8.8/dns-query'],
          'combined' => [
              'https://1.1.1.1/dns-query',
              'https://8.8.8.8/dns-query'
            ],
          'custom' => [settings.customDnsResolver.trim()],
          _ => ['localhost'],
        };
    String address(String value, String detour) {
      if (value.toLowerCase().startsWith('udp://')) {
        final uri = Uri.parse(value);
        final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
        return '$host:${uri.hasPort ? uri.port : 53}';
      }
      if (detour == 'direct') {
        if (value.startsWith('https://'))
          return value.replaceFirst('https://', 'https+local://');
        if (value.startsWith('tcp://'))
          return value.replaceFirst('tcp://', 'tcp+local://');
      }
      return value;
    }

    Map<String, dynamic> server(String value, String detour,
            {List<String>? domains}) =>
        {
          'address': address(value, detour),
          'tag': 'ghostbox-dns-$detour',
          if (domains != null) 'domains': domains,
          if (domains != null) 'skipFallback': true,
        };
    return [
      // Never resolve the VPN server using the VPN server itself.
      if (InternetAddress.tryParse(endpointHost) == null)
        server('https://1.1.1.1/dns-query', 'direct',
            domains: ['full:$endpointHost']),
      if (split)
        for (final value in addresses())
          server(value, routing.matchedOutbound,
              domains: routing.targets.xrayDomains),
      for (final value in addresses()) server(value, defaultDetour),
    ];
  }

  Map<String, dynamic> _xrayLegacySettings(
      ServerProfile p, Map<String, String?> q) {
    if (p.protocol == 'trojan') {
      return {
        'servers': [
          {
            'address': p.address,
            'port': p.port,
            'password': q['password'] ?? p.uuid ?? ''
          }
        ]
      };
    }
    if (p.protocol == 'shadowsocks') {
      return {
        'servers': [
          {
            'address': p.address,
            'port': p.port,
            'method': q['method'] ?? q['cipher'] ?? 'aes-128-gcm',
            'password': q['password'] ?? q['secret'] ?? p.uuid ?? '',
            if (q['uot'] == '1' || q['uot'] == 'true') 'uot': true,
          }
        ]
      };
    }
    if (p.protocol == 'socks' || p.protocol == 'http') {
      return {
        'servers': [
          {
            'address': p.address,
            'port': p.port,
            if ((q['username'] ?? q['user']) != null)
              'users': [
                {
                  'user': q['username'] ?? q['user'],
                  'pass': q['password'] ?? q['pass'] ?? ''
                }
              ],
          }
        ]
      };
    }
    return const {};
  }
}

(String, bool) _buildConfigInBackground(
    (String, ServerProfile, CoreSettings) input) {
  final (name, profile, settings) = input;
  final backend = CoreProcessBackend(
    name: name,
    executable: '',
    configPath: '',
  )..settings = settings;
  final config = backend.makeConfig(profile);
  final inbounds = config['inbounds'] as List;
  final hasLocalListener = inbounds.whereType<Map>().any((inbound) =>
      inbound['tag'] == 'local' &&
      inbound['listen'] == '127.0.0.1' &&
      (inbound['protocol'] == 'socks' || inbound['type'] == 'mixed'));
  return (jsonEncode(config), hasLocalListener);
}

List<(int, String)> _linuxOrphanCandidates(Object? _) {
  final env = Platform.environment;
  final home = env['HOME'];
  final override = env['GHOSTBOX_VENDOR_DIR'];
  final releaseRoot =
      home == null ? null : '$home/.local/opt/ghostbox/releases/';
  final vendorDirectories = [
    if (override != null && override.isNotEmpty) '$override/bin',
    if (home != null) ...[
      "${env['XDG_DATA_HOME'] ?? '$home/.local/share'}/ghostbox-appimage/vendor/bin",
      '$home/.local/opt/ghostbox/AppDir/vendor/bin',
      '$home/.local/opt/ghostbox/vendor/bin',
    ],
  ];
  final corePaths = <String>{};
  for (final directory in vendorDirectories.toSet()) {
    for (final name in const ['xray', 'sing-box']) {
      final core = File('$directory/$name').absolute;
      corePaths.add(core.path);
      try {
        corePaths.add(core.resolveSymbolicLinksSync());
      } on FileSystemException {
        // A previously installed core can still have a deleted executable.
      }
    }
  }
  final matches = <(int, String)>[];
  final proc = Directory('/proc');
  if (!proc.existsSync()) return matches;
  final releaseCore = RegExp(r'^[^/]+/vendor/bin/(xray|sing-box)$');
  for (final entry in proc.listSync(followLinks: false)) {
    final pid = int.tryParse(entry.path.split('/').last);
    if (pid == null || pid <= 1) continue;
    try {
      var path = Link('${entry.path}/exe').targetSync();
      const deleted = ' (deleted)';
      if (path.endsWith(deleted)) {
        path = path.substring(0, path.length - deleted.length);
      }
      if (corePaths.contains(path) ||
          (releaseRoot != null &&
              path.startsWith(releaseRoot) &&
              releaseCore.hasMatch(path.substring(releaseRoot.length)))) {
        matches.add((pid, path));
      }
    } on FileSystemException {
      // Unrelated processes can exit or be inaccessible during enumeration.
    }
  }
  return matches;
}
