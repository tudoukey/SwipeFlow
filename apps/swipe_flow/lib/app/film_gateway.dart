import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_store/live_store.dart';
import 'package:swipe_flow/app/services.dart';
import 'package:swipe_flow/platform/tvbox_spider.dart';
import 'package:vod_tvbox/vod_tvbox.dart';

/// Whether the TVBox film pages ship on this platform
/// (Android only; other platforms hide the entries).
bool get filmVodSupported => Platform.isAndroid;

/// TVBox client; the subscription source itself is a local mark and the
/// optional TMDB key is read from settings on every poster lookup.
final Provider<TvBoxClient> tvboxClientProvider = Provider((ref) {
  final settings = ref.watch(storeProvider).settings;
  return TvBoxClient(
    spiderHost: tvBoxSpiderHost,
    netConfigSink: tvBoxNetConfigSink,
    webSniffer: tvBoxWebSniffer,
    tmdbApiKey: () => settings.get(Settings.tmdbApiKey),
  );
});
