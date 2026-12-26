import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:swipe_flow/platform/floating_mascot.dart';

/// Shared fullscreen visibility policy, including Android before API 29.
///
/// Since 6.2.1+6043 it also tells the desktop floating mascot
/// ([FloatingMascot.setFullscreenHidden]) that the app went immersive
/// fullscreen (and back), so the mascot hides instead of covering the video
/// even on ROMs that do not report the hidden status bar. While the app is in
/// the background the mascot is told it may show again, and the state is
/// restored when the app comes back.
abstract final class SystemUiVisibility {
  static const MethodChannel _channel = MethodChannel('swipe_flow/system_access');
  static int _turn = 0;
  static bool _fullscreen = false;
  static AppLifecycleListener? _lifecycle;

  /// The latest fullscreen request supersedes a pending legacy restoration.
  static Future<void> fullscreen() async {
    _turn++;
    _setMascotFullscreen(true);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  /// Restores normal bars while preserving the current platform's layout.
  static Future<void> restore() async {
    final turn = ++_turn;
    _setMascotFullscreen(false);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    if (turn != _turn || kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      // edgeToEdge is ignored before Android 10. Use Flutter's supported
      // overlay request there so its cached state also survives resume.
      final legacy = await _channel.invokeMethod<bool>('needsLegacySystemBars') ?? false;
      if (legacy && turn == _turn) {
        await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values);
      }
    } on MissingPluginException {
      // Older/host test engines retain the standard Flutter request above.
    } on PlatformException {
      // A detached activity cannot restore its window yet.
    }
  }

  static void _setMascotFullscreen(bool fullscreen) {
    _fullscreen = fullscreen;
    _ensureLifecycle();
    unawaited(FloatingMascot.setFullscreenHidden(fullscreen));
  }

  static void _ensureLifecycle() {
    _lifecycle ??= AppLifecycleListener(
      // Leaving the app: the mascot belongs to the screen we left, not to the
      // home screen / other app.
      onPause: () => unawaited(FloatingMascot.setFullscreenHidden(false)),
      onResume: () {
        if (_fullscreen) unawaited(FloatingMascot.setFullscreenHidden(true));
      },
    );
  }
}
