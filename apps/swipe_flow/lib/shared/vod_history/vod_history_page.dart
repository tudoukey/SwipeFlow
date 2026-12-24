import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_store/live_store.dart';
import 'package:live_ui/live_ui.dart';
import 'package:live_vod/live_vod.dart' show YtVideo;
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/app/services.dart';
import 'package:swipe_flow/features/bilibili/bilibili_detail_page.dart';
import 'package:swipe_flow/features/bilibili/bilibili_widgets.dart';
import 'package:swipe_flow/features/douyin_feed/douyin_feed_page.dart';
import 'package:swipe_flow/features/hongguo/hongguo_cover.dart';
import 'package:swipe_flow/features/hongguo/hongguo_series_page.dart';
import 'package:swipe_flow/features/youtube/youtube_page.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/shared/adaptive/adaptive_list_detail.dart';
import 'package:swipe_flow/shared/adaptive/glass_app_bar.dart';
import 'package:swipe_flow/shared/images.dart';
import 'package:swipe_flow/shared/vod_history/vod_history.dart';

/// The unified on-demand history (Android only): Douyin, Hongguo,
/// Bilibili and YouTube in
/// one newest-first list, each entry resuming in its own source. The
/// live watch history is a separate page and is untouched by this one.
class VodHistoryPage extends ConsumerStatefulWidget {
  /// Creates the page.
  const new({super.key});

  @override
  ConsumerState<VodHistoryPage> createState() => _VodHistoryPageState();
}

class _VodHistoryPageState extends ConsumerState<VodHistoryPage> {
  List<VodHistoryEntry>? _entries;
  String? _error;
  VodHistorySource? _filter;

  StoreDatabase get _db => ref.read(storeProvider).database;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final entries = await VodHistoryStore.list(_db);
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _error = null;
      });
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  List<VodHistoryEntry> get _shown => [
    for (final entry in _entries ?? const <VodHistoryEntry>[])
      if (_filter == null || entry.source == _filter) entry,
  ];

  void _open(VodHistoryEntry entry) {
    final page = switch (entry.source) {
      VodHistorySource.douyin => DouyinVideoPage(videoId: entry.itemId),
      VodHistorySource.hongguo => HongguoSeriesPage(seriesId: entry.itemId, autoResume: true),
      VodHistorySource.bilibili => BilibiliDetailPage(
        bvid: entry.itemId,
        cid: (entry.payload['cid'] as num?)?.toInt() ?? 0,
        resumeMs: entry.positionMs,
      ),
      VodHistorySource.youtube => YouTubeDetailPage(
        video: YtVideo(
          id: entry.itemId,
          title: entry.title,
          cover: entry.coverUrl,
          author: entry.author,
          authorId: '${entry.payload['authorId'] ?? ''}',
          duration: Duration(milliseconds: entry.durationMs),
        ),
        resumeMs: entry.positionMs,
      ),
    };
    unawaited(
      Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => page)).then((_) => unawaited(_load())),
    );
  }

  Future<void> _delete(VodHistoryEntry entry) async {
    await VodHistoryStore.delete(_db, entry);
    await _load();
  }

  Future<void> _clear() async {
    final shown = _shown;
    if (shown.isEmpty) return;
    final filter = _filter;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(i18n('vod_history_clear')),
        content: Text(
          filter == null
              ? i18n('vod_history_clear_all_confirm', args: {'count': '${shown.length}'})
              : i18n(
                  'vod_history_clear_source_confirm',
                  args: {'source': i18n(filter.labelKey), 'count': '${shown.length}'},
                ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(i18n('cancel'))),
          FilledButton(onPressed: () => Navigator.of(context).pop(true), child: Text(i18n('vod_history_clear'))),
        ],
      ),
    );
    if (confirmed != true) return;
    await VodHistoryStore.clear(_db, source: filter);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final glass = vodGlassTopBarEnabled(ref);
    final entries = _entries;
    final shown = _shown;
    return Scaffold(
      extendBodyBehindAppBar: glass,
      appBar: GlassAppBar(
        glass: glass,
        leading: adaptiveDetailLeading(context),
        title: Text(i18n('vod_history_title')),
        actions: [
          IconButton(
            key: const ValueKey('vod-history-clear'),
            icon: const Icon(AppIcons.clearAll),
            tooltip: i18n('vod_history_clear'),
            onPressed: shown.isEmpty ? null : () => unawaited(_clear()),
          ),
        ],
      ),
      body: GlassAppBarInset(
        glass: glass,
        child: Column(
          children: [
            SizedBox(
              height: 48,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                children: [
                  _chip(null, i18n('vod_history_all')),
                  for (final source in VodHistorySource.values) _chip(source, i18n(source.labelKey)),
                ],
              ),
            ),
            Expanded(child: _body(entries, shown)),
          ],
        ),
      ),
    );
  }

  Widget _chip(VodHistorySource? source, String label) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: ChoiceChip(
      key: ValueKey('vod-history-chip-${source?.name ?? 'all'}'),
      label: Text(label),
      selected: _filter == source,
      onSelected: (_) => setState(() => _filter = source),
    ),
  );

  Widget _body(List<VodHistoryEntry>? entries, List<VodHistoryEntry> shown) {
    if (entries == null) {
      return _error == null
          ? const Center(child: CircularProgressIndicator())
          : Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_error!, textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: () => unawaited(_load()), child: Text(i18n('retry'))),
                ],
              ),
            );
    }
    if (shown.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            i18n(_filter == null ? 'vod_history_empty' : 'vod_history_empty_source'),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    return ListView.builder(
      key: const ValueKey('vod-history-list'),
      itemCount: shown.length,
      itemBuilder: (context, index) => _tile(shown[index]),
    );
  }

  Widget _tile(VodHistoryEntry entry) {
    final meta = [
      i18n(entry.source.labelKey),
      if (entry.author.isNotEmpty) entry.author,
      _progressText(entry),
      _timeText(entry.at),
    ].where((part) => part.isNotEmpty).join(' · ');
    return ListTile(
      key: ValueKey('vod-history-${entry.source.name}-${entry.itemId}'),
      leading: SizedBox(
        width: 56,
        height: 56,
        child: ClipRRect(borderRadius: BorderRadius.circular(6), child: _cover(entry)),
      ),
      title: Text(entry.title.isEmpty ? entry.itemId : entry.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(meta, maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: IconButton(
        icon: const Icon(AppIcons.delete),
        tooltip: i18n('vod_history_delete'),
        onPressed: () => unawaited(_delete(entry)),
      ),
      onTap: () => _open(entry),
    );
  }

  Widget _cover(VodHistoryEntry entry) => switch (entry.source) {
    VodHistorySource.hongguo => HongguoCover(url: entry.coverUrl),
    VodHistorySource.bilibili => BilibiliImage(url: entry.coverUrl),
    _ => _HistoryCover(url: entry.coverUrl),
  };

  /// Progress as the source recorded it: episode, position or
  /// percentage; empty when the source records none (short videos).
  String _progressText(VodHistoryEntry entry) {
    switch (entry.source) {
      case VodHistorySource.hongguo:
        // Hongguo stores the 1-based episode number itself.
        final episode = entry.episodeIndex ?? 1;
        return entry.totalCount > 0
            ? i18n('vod_history_episode_of', args: {'episode': '$episode', 'total': '${entry.totalCount}'})
            : i18n('hongguo_episode_n', args: {'episode': '$episode'});
      case VodHistorySource.bilibili:
        final part = entry.episodeLabel.isNotEmpty
            ? i18n('vod_history_part', args: {'part': entry.episodeLabel})
            : (entry.episodeIndex ?? 0) > 1
            ? i18n('vod_history_part_n', args: {'part': '${entry.episodeIndex}'})
            : '';
        return [part, _positionText(entry)].where((part) => part.isNotEmpty).join(' · ');
      case VodHistorySource.youtube:
        return _positionText(entry);
      case VodHistorySource.douyin:
        return '';
    }
  }

  String _positionText(VodHistoryEntry entry) {
    if (entry.positionMs <= 0) return '';
    final percent = entry.fraction == null ? '' : ' · ${(entry.fraction! * 100).round()}%';
    return '${i18n('vod_history_position', args: {'position': _clock(entry.positionMs), 'duration': _clock(entry.durationMs)})}$percent';
  }

  static String _clock(int ms) {
    final total = ms ~/ 1000;
    final hours = total ~/ 3600;
    final minutes = (total % 3600) ~/ 60;
    final seconds = total % 60;
    final mm = hours > 0 ? minutes.toString().padLeft(2, '0') : '$minutes';
    final ss = seconds.toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$mm:$ss' : '$mm:$ss';
  }

  static String _timeText(int at) {
    if (at <= 0) return '';
    final time = DateTime.fromMillisecondsSinceEpoch(at);
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} ${two(time.hour)}:${two(time.minute)}';
  }
}

/// A cover of a source that stores a plain image URL (Douyin, YouTube).
class _HistoryCover extends StatelessWidget {
  /// Creates a cover for [url].
  const new({required this.url});

  /// Cover URL.
  final String url;

  @override
  Widget build(BuildContext context) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return const ColoredBox(color: OnVideoColors.scrim);
    return Image.network(
      trimmed,
      headers: networkImageHeaders(trimmed),
      fit: BoxFit.cover,
      errorBuilder: (_, _, _) => const ColoredBox(color: OnVideoColors.scrim),
    );
  }
}
