import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_store/live_store.dart';
import 'package:swipe_flow/app/services.dart';
import 'package:swipe_flow/platform/tvbox_spider.dart';
import 'package:vod_tvbox/vod_tvbox.dart';

/// Whether the TVBox film pages ship on this platform
/// (Android only; other platforms hide the entries).
bool get filmVodSupported => Platform.isAndroid;

String _cloudCookieOf(SettingsStore settings, TvBoxCloudProvider provider) {
  if (!settings.get(Settings.panSharedCookieEnabled)) return '';
  return switch (provider) {
    TvBoxCloudProvider.quark => settings.get(Settings.quarkCookie),
    TvBoxCloudProvider.uc => settings.get(Settings.ucCookie),
    TvBoxCloudProvider.baidu => settings.get(Settings.baiduCookie),
    TvBoxCloudProvider.mobile139 => settings.get(Settings.mobile139Cookie),
  };
}

Future<void> _saveCloudCookie(SettingsStore settings, TvBoxCloudProvider provider, String cookie) {
  return switch (provider) {
    TvBoxCloudProvider.quark => settings.set(Settings.quarkCookie, cookie),
    TvBoxCloudProvider.uc => settings.set(Settings.ucCookie, cookie),
    TvBoxCloudProvider.baidu => settings.set(Settings.baiduCookie, cookie),
    TvBoxCloudProvider.mobile139 => settings.set(Settings.mobile139Cookie, cookie),
  };
}

/// TVBox client; the subscription source itself is a local mark, the
/// optional TMDB key is read from settings on every poster lookup, and the
/// four cloud drive cookies are shared across subscriptions through
/// [TvBoxCloudDriveResolver] (rotated cookies are written back at once).
final Provider<TvBoxClient> tvboxClientProvider = Provider((ref) {
  final settings = ref.watch(storeProvider).settings;
  return TvBoxClient(
    spiderHost: tvBoxSpiderHost,
    netConfigSink: tvBoxNetConfigSink,
    webSniffer: tvBoxWebSniffer,
    tmdbApiKey: () => settings.get(Settings.tmdbApiKey),
    cloudDrive: TvBoxCloudDriveResolver(
      cookie: (provider) => _cloudCookieOf(settings, provider),
      onCookieUpdated: (provider, cookie) => _saveCloudCookie(settings, provider, cookie),
    ),
  );
});
