import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:vod_tvbox/vod_tvbox.dart';

const _channel = MethodChannel('swipe_flow/tvbox_spider');

/// Android type 3 spider host: JAR spiders via DexClassLoader,
/// JS (drpy/catvod) spiders via QuickJS and PY spiders via
/// Chaquopy CPython, the TVBoxOSC/FongMi
/// approach; null off Android so type 3 sites stay unsupported.
TvBoxSpiderHost? get tvBoxSpiderHost => Platform.isAndroid ? _callSpider : null;

Future<String> _callSpider(TvBoxSite site, String action, Map<String, Object?> args) async {
  try {
    final result = await _channel.invokeMethod<String>('call', {
      'api': site.api,
      'jar': site.jar,
      'ext': site.ext,
      'siteKey': site.key,
      'action': action,
      'args': args,
    });
    return result ?? '';
  } on PlatformException catch (e) {
    throw TvBoxException(TvBoxErrorKind.invalidResponse, e.message ?? '爬虫运行失败');
  }
}

/// Pushes the loaded config's root network options (headers / hosts /
/// proxy / doh) to the Android spider host; a no-op elsewhere.
Future<void> tvBoxNetConfigSink(Map<String, Object?> config) async {
  if (!Platform.isAndroid) return;
  try {
    await _channel.invokeMethod<void>('netConfig', {'json': jsonEncode(config)});
  } on PlatformException {
    // Best-effort: the host keeps its previous network options.
  } on MissingPluginException {
    // Older host without the netConfig method.
  }
}

/// Android hidden-WebView sniffer for TVBox parse=1 web pages and
/// type-0 sniff parse rules; null off Android.
TvBoxWebSniffer? get tvBoxWebSniffer => Platform.isAndroid ? _sniffWeb : null;

Future<TvBoxSniffResult?> _sniffWeb(String url, Map<String, String> headers, {int timeoutMs = 15000}) async {
  try {
    final result = await _channel.invokeMapMethod<String, Object?>('sniff', {
      'url': url,
      'headers': headers,
      'timeoutMs': timeoutMs,
    });
    if (result == null) return null;
    final rawUrl = result['url'];
    final hitUrl = rawUrl is String ? rawUrl.trim() : '';
    final hitHeaders = <String, String>{};
    final rawHeaders = result['headers'];
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        final key = entry.key?.toString().trim() ?? '';
        final value = entry.value?.toString().trim() ?? '';
        if (key.isNotEmpty && value.isNotEmpty) hitHeaders[key] = value;
      }
    }
    final rawMessage = result['message'];
    final message = rawMessage is String ? rawMessage.trim() : '';
    if (hitUrl.isEmpty) {
      return TvBoxSniffResult(url: '', headers: const {}, message: message);
    }
    return TvBoxSniffResult(url: hitUrl, headers: hitHeaders, message: message);
  } on PlatformException catch (e) {
    return TvBoxSniffResult(url: '', headers: const {}, message: e.message ?? 'WebView 嗅探失败');
  } on MissingPluginException {
    return null;
  } on Object {
    return null;
  }
}

/// Tail of the on-device spider crash/error log (Android only).
Future<String> tvBoxSpiderLog() async {
  if (!Platform.isAndroid) return '';
  try {
    return await _channel.invokeMethod<String>('log') ?? '';
  } on PlatformException {
    return '';
  }
}
