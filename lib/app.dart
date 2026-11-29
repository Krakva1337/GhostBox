import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'features/home/home_page.dart';
import 'theme/theme_controller.dart';

class GhostBoxApp extends StatefulWidget {
  const GhostBoxApp({super.key});
  @override
  State<GhostBoxApp> createState() => _GhostBoxAppState();
}

class _GhostBoxAppState extends State<GhostBoxApp> {
  static const _windowChannel =
      MethodChannel('app.ghostbox.ghostbox/window_visibility');
  final controller = ThemeController.instance;
  final _windowVisible = ValueNotifier(true);
  bool _receivedNativeVisibility = false;
  @override
  void initState() {
    super.initState();
    controller.load();
    if (Platform.isLinux) {
      final cache = PaintingBinding.instance.imageCache;
      cache.maximumSize = 64;
      cache.maximumSizeBytes = 24 * 1024 * 1024;
      _windowChannel.setMethodCallHandler((call) async {
        if (call.method == 'visibilityChanged' && call.arguments is bool) {
          _receivedNativeVisibility = true;
          _setWindowVisible(call.arguments as bool);
        }
      });
      unawaited(_setRasterBudget(visible: true));
      unawaited(_readWindowVisibility());
    }
  }

  Future<void> _readWindowVisibility() async {
    try {
      final visible = await _windowChannel.invokeMethod<bool>('isVisible');
      if (mounted && !_receivedNativeVisibility && visible != null) {
        _setWindowVisible(visible);
      }
    } on MissingPluginException {
      // The channel is absent in Flutter widget tests and older runners.
    } on PlatformException {
      // Flutter lifecycle continues to handle ordinary minimization.
    }
  }

  Future<void> _setRasterBudget({required bool visible}) async {
    try {
      await SystemChannels.skia.invokeMethod<bool>(
        'Skia.setResourceCacheMaxBytes',
        (visible ? 24 : 2) * 1024 * 1024,
      );
    } on MissingPluginException {
      // The renderer can retain its default budget if it lacks this channel.
    } on PlatformException {
      // A failed budget update must not affect window or VPN state.
    }
  }

  void _setWindowVisible(bool visible) {
    if (!mounted || visible == _windowVisible.value) return;
    _windowVisible.value = visible;
    unawaited(_setRasterBudget(visible: visible));
    if (!visible) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _windowVisible.value) return;
        PaintingBinding.instance.imageCache.clear();
      });
    }
  }

  @override
  void dispose() {
    if (Platform.isLinux) _windowChannel.setMethodCallHandler(null);
    _windowVisible.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ThemeScope(
        controller: controller,
        child: AnimatedBuilder(
            animation: controller,
            builder: (context, _) => MaterialApp(
                  title: 'GhostBox',
                  debugShowCheckedModeBanner: false,
                  theme: controller.theme,
                  themeAnimationDuration: controller.reduceMotion
                      ? Duration.zero
                      : const Duration(milliseconds: 420),
                  themeAnimationCurve: Curves.easeInOutCubic,
                  builder: (context, child) {
                    final scale = controller.interfaceScale;
                    // Use the native view constraints directly at normal
                    // scale. Fitting the entire Navigator into another box
                    // adds an unnecessary full-window paint transform.
                    final navigator = ValueListenableBuilder<bool>(
                      valueListenable: _windowVisible,
                      child: child,
                      builder: (context, visible, child) => Visibility(
                        visible: visible,
                        maintainState: true,
                        child: child ?? const SizedBox.shrink(),
                      ),
                    );
                    if (scale == 1) return navigator;
                    final media = MediaQuery.of(context);
                    return LayoutBuilder(builder: (context, bounds) {
                      final size = Size(
                          bounds.maxWidth / scale, bounds.maxHeight / scale);
                      return ClipRect(
                        child: OverflowBox(
                          alignment: Alignment.topLeft,
                          minWidth: size.width,
                          maxWidth: size.width,
                          minHeight: size.height,
                          maxHeight: size.height,
                          child: Transform.scale(
                            alignment: Alignment.topLeft,
                            scale: scale,
                            child: MediaQuery(
                              data: media.copyWith(
                                size: size,
                                devicePixelRatio:
                                    media.devicePixelRatio * scale,
                                padding: media.padding / scale,
                                viewPadding: media.viewPadding / scale,
                                viewInsets: media.viewInsets / scale,
                              ),
                              child: navigator,
                            ),
                          ),
                        ),
                      );
                    });
                  },
                  home: HomePage(windowVisible: _windowVisible),
                )),
      );
}
