import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostbox/app.dart';

void main() {
  testWidgets('GhostBox renders server screen', (tester) async {
    await tester.pumpWidget(const GhostBoxApp());
    expect(find.text('GhostBox'), findsWidgets);
    expect(find.text('Пока нет серверов'), findsOneWidget);
  });

  testWidgets('Linux workspace visibility hides and restores the Flutter UI',
      (tester) async {
    const channel = MethodChannel('app.ghostbox.ghostbox/window_visibility');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => true);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(const GhostBoxApp());
    await tester.pump();
    expect(find.text('Пока нет серверов'), findsOneWidget);

    Future<void> showWindow(bool shown) async {
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall('visibilityChanged', shown)),
        (_) {},
      );
      await tester.pump();
    }

    await showWindow(false);
    expect(find.text('Пока нет серверов', skipOffstage: false), findsNothing);
    await showWindow(true);
    expect(find.text('Пока нет серверов'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isLinux);
}
