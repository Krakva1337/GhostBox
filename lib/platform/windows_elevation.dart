import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

class WindowsElevation {
  static const _powerShell = 'powershell.exe';

  static const _channel = MethodChannel('app.ghostbox.ghostbox/core_lifecycle');

  static Future<bool> isElevated() async =>
      await _channel.invokeMethod<bool>('isElevated') == true;

  /// Relaunches the current executable with Windows UAC for TUN/firewall work.
  static Future<void> relaunchElevated() async {
    final executable = Platform.resolvedExecutable.replaceAll("'", "''");
    final script =
        "Start-Process -FilePath '$executable' -Verb RunAs -ErrorAction Stop";
    final command = base64Encode([
      for (final unit in script.codeUnits) ...[unit & 255, unit >> 8],
    ]);
    final args = [
      '-NoProfile',
      '-NonInteractive',
      '-EncodedCommand',
      command,
    ];
    final result = await Process.run(_powerShell, args, runInShell: false);
    if (result.exitCode != 0) {
      throw ProcessException(
        _powerShell,
        const ['Start-Process', '-Verb', 'RunAs'],
        result.stderr.toString().trim(),
        result.exitCode,
      );
    }
  }
}
