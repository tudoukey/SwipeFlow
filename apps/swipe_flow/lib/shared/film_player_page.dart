import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_core/live_core.dart';
import 'package:live_media/live_media.dart';
import 'package:live_player/live_player.dart';
import 'package:live_ui/live_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/app/services.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/shared/downloads/offline_downloads.dart';

/// One quality/line choice of a [FilmStream]; picking it resolves a
/// replacement stream for the same episode.
final class FilmStreamOption {
  /// Creates an option.
  const new({required this.label, required this.selected, required this.resolve});

  /// Chip label (quality or line name).
  final String label;

  /// Whether this option is the one playing.
  final bool selected;

  /// Resolves the stream for this option.
  final Future<FilmStream> Function() resolve;
}

/// A resolved playable stream: the player only ever sees [url].
final class FilmStream {
  /// Creates a stream.
  const new({required this.url, this.headers = const {}, this.options = const []});

  /// Playable media URL.
  final String url;

  /// Headers the media CDN requires.
  final Map<String, String> headers;

  /// Quality/line choices, when the source offers more than one.
  final List<FilmStreamOption> options;
}

/// Film playback page for on-demand and offline video: resolves each
/// episode to a URL through [resolve] and hands only that URL to
/// live_player, with previous/next episode and quality/line switching.
class FilmPlayerPage extends ConsumerStatefulWidget {
  /// Creates the player starting at [startIndex] of [episodeCount].
  const new({
    required this.title,
    required this.site,
    required this.episodeCount,
    required this.startIndex,
    required this.episodeLabel,
    required this.resolve,
    this.onOpened,
    this.downloadable = true,
    super.key,
  });

  /// Work title.
  final String title;

  /// Playback site id for the session (e.g. `youtube`).
  final String site;

  /// Number of episodes.
  final int episodeCount;

  /// Episode index to start from.
  final int startIndex;

  /// Label of an episode by index (第 3 集, HD, ...).
  final String Function(int index) episodeLabel;

  /// Resolves an episode by index to a playable stream.
  final Future<FilmStream> Function(int index) resolve;

  /// Called after an episode opened (progress marks).
  final void Function(int index)? onOpened;

  /// Whether the current episode can be queued for offline download
  /// (Android only; false for local-file playback).
  final bool downloadable;

  @override
  ConsumerState<FilmPlayerPage> createState() => _FilmPlayerPageState();
}

class _FilmPlayerPageState extends ConsumerState<FilmPlayerPage> {
  late int _index = widget.startIndex.clamp(0, widget.episodeCount - 1);
  PlaybackSession? _session;
  FilmStream? _stream;
  String? _error;
  bool _opening = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_open(_index));
  }

  @override
  void dispose() {
    unawaited(_session?.dispose());
    super.dispose();
  }

  Future<void> _open(int index, {FilmStreamOption? option}) async {
    final generation = ++_generation;
    setState(() {
      _index = index;
      _opening = true;
      _error = null;
    });
    try {
      final stream = option != null ? await option.resolve() : await widget.resolve(index);
      if (!mounted || generation != _generation) return;
      if (stream.url.isEmpty) throw StateError(i18n('film_play_failed'));
      final session = _session ??= ref.read(playbackSessionFactoryProvider)();
      await session.open(
        PlaybackRequest(
          site: widget.site,
          plan: PlaybackPlan.of(
            LivePlayUrlResolution.lines([LivePlayLine(stream.url, headers: stream.headers)]),
            onDemand: true,
          ),
        ),
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _stream = stream;
        _opening = false;
      });
      widget.onOpened?.call(index);
    } on Object catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _opening = false;
        _error = '$e';
      });
    }
  }

  Future<void> _downloadCurrent() async {
    try {
      final stream = _stream ?? await widget.resolve(_index);
      if (!mounted) return;
      await enqueueOfflineStream(
        ref,
        source: widget.site,
        itemKey: '${widget.title}|${widget.episodeLabel(_index)}',
        title: '${widget.title} · ${widget.episodeLabel(_index)}',
        url: stream.url,
        headers: stream.headers,
      );
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final options = _stream?.options ?? const <FilmStreamOption>[];
    return Scaffold(
      backgroundColor: OnVideoColors.ground,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (_session case final session?)
            LiveVideoView(session: session)
          else
            const Center(child: CircularProgressIndicator()),
          if (_opening && _stream != null) const Center(child: CircularProgressIndicator()),
          if (_error case final error?)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      error,
                      style: const TextStyle(color: OnVideoColors.foreground),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    FilledButton(onPressed: () => unawaited(_open(_index)), child: Text(i18n('retry'))),
                  ],
                ),
              ),
            ),
          SafeArea(
            child: Column(
              children: [
                Row(
                  children: [
                    IconButton(
                      icon: const Icon(AppIcons.back, color: OnVideoColors.foreground),
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    Expanded(
                      child: Text(
                        '${widget.title} · ${widget.episodeLabel(_index)}',
                        style: const TextStyle(color: OnVideoColors.foreground),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (widget.downloadable && offlineDownloadsSupported)
                      IconButton(
                        icon: const Icon(AppIcons.download, color: OnVideoColors.foreground),
                        tooltip: i18n('downloads_download_episode'),
                        onPressed: _opening ? null : () => unawaited(_downloadCurrent()),
                      ),
                  ],
                ),
                const Spacer(),
                if (options.length > 1)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final option in options)
                          ChoiceChip(
                            label: Text(option.label),
                            selected: option.selected,
                            onSelected: _opening ? null : (_) => unawaited(_open(_index, option: option)),
                          ),
                      ],
                    ),
                  ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    TextButton.icon(
                      onPressed: _index > 0 && !_opening ? () => unawaited(_open(_index - 1)) : null,
                      icon: const Icon(AppIcons.recordingPrevious, color: OnVideoColors.foreground),
                      label: Text(i18n('film_prev_episode'), style: const TextStyle(color: OnVideoColors.foreground)),
                    ),
                    const SizedBox(width: 24),
                    TextButton.icon(
                      onPressed: _index < widget.episodeCount - 1 && !_opening
                          ? () => unawaited(_open(_index + 1))
                          : null,
                      icon: const Icon(AppIcons.recordingNext, color: OnVideoColors.foreground),
                      label: Text(i18n('film_next_episode'), style: const TextStyle(color: OnVideoColors.foreground)),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
