import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:live_store/live_store.dart';

/// The system-wide floating mascot on Android (6.2.1+6037; native
/// `FloatingMascotService` + `FloatingMascotPlugin`, channel
/// `swipe_flow/floating_mascot`): one of the two chibi sprites floats above
/// the other apps, breathing and tilting, snapping to the side edge when
/// dragged, opening SwipeFlow on a tap and swapping mascots on a double tap.
/// Everything is a safe no-op off Android.
abstract final class FloatingMascot {
  static const MethodChannel _channel = MethodChannel('swipe_flow/floating_mascot');

  /// What [Settings.floatingMascotStyle] stores: the pink-haired girl.
  static const String stylePink = 'pink';

  /// The glass-headphones cat.
  static const String styleCat = 'cat';

  /// The two take turns (the default).
  static const String styleCycle = 'cycle';

  /// Whether to treat this as Android (tests); null asks the platform.
  @visibleForTesting
  static bool? debugAndroid;

  static bool get _android => debugAndroid ?? (!kIsWeb && Platform.isAndroid);

  static bool _listening = false;

  /// Whether "显示在其他应用的上层" is given.
  static Future<bool> canDrawOverlays() async => await _invoke<bool>('canDrawOverlays') ?? false;

  /// Opens the system's "显示在其他应用的上层" page for this app.
  static Future<bool> requestOverlayPermission() async =>
      await _invoke<bool>('requestOverlayPermission') ?? false;

  /// Shows the mascot with [style], or updates one already showing; false
  /// without the overlay permission or when the start is refused.
  static Future<bool> start(String style) async =>
      await _invoke<bool>('start', {'style': normalizeStyle(style)}) ?? false;

  /// Hides the mascot.
  static Future<void> stop() => _invoke<void>('stop');

  /// Changes the style of the mascot that is showing.
  static Future<void> updateStyle(String style) =>
      _invoke<void>('updateStyle', {'style': normalizeStyle(style)});

  /// Whether the mascot is showing now.
  static Future<bool> isRunning() async => await _invoke<bool>('isRunning') ?? false;

  /// [value] when it is one of the three styles, else [styleCycle].
  static String normalizeStyle(String? value) {
    if (value == stylePink || value == styleCat || value == styleCycle) return value!;
    return styleCycle;
  }

  /// Brings the mascot in line with [settings]: hidden when the switch is
  /// off, shown (or brought to the chosen style) when it is on and the
  /// permission is given; nothing happens while the permission is missing.
  static Future<void> sync(SettingsStore settings) async {
    if (!_android) return;
    if (!settings.get(Settings.floatingMascotEnabled)) {
      if (await isRunning()) await stop();
      return;
    }
    if (!await canDrawOverlays()) return;
    await start(settings.get(Settings.floatingMascotStyle));
  }

  /// Follows the settings from start and on every return to the app (a
  /// granted overlay permission or a changed style applies at once).
  static void follow(SettingsStore settings) {
    if (!_android || _listening) return;
    _listening = true;
    AppLifecycleListener(onResume: () => unawaited(sync(settings)));
    unawaited(sync(settings));
  }

  static Future<T?> _invoke<T>(String method, [Object? arguments]) async {
    if (!_android) return null;
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
