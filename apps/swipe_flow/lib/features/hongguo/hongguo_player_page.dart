import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:live_core/live_core.dart';
import 'package:live_media/live_media.dart';
import 'package:live_player/live_player.dart';
import 'package:live_ui/live_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swipe_flow/app/hongguo_gateway.dart';
import 'package:swipe_flow/app/services.dart';
import 'package:swipe_flow/features/hongguo/hongguo_cover.dart';
import 'package:swipe_flow/features/hongguo/hongguo_feed.dart';
import 'package:swipe_flow/features/hongguo/hongguo_marks.dart';
import 'package:swipe_flow/i18n/i18n.dart';
import 'package:swipe_flow/platform/feed_fullscreen.dart';
import 'package:swipe_flow/platform/feed_seek_bar.dart';
import 'package:vod_hongguo/vod_hongguo.dart';

/// Vertical short-drama playback. The bridge resolves each episode to a
/// loopback proxy URL (CENC decrypted, DASH muxed inside the bridge); the
/// player only ever sees that URL. Swipe or use the buttons to change
/// episode; progress is kept on device.
class HongguoPlayerPage extends ConsumerStatefulWidget {
  /// Creates the player for [detail] starting at [startPosition] in its
  /// episode list.
  const new({required HgSeriesDetail this.detail, required this.startPosition, this.onBrowse, this.onEpisodes, super.key})
    : clips = null,
      onWatchSeries = null,
      onClipSignal = null,
      onNeedMoreClips = null;

  /// Creates the clip feed: one highlight preview per series, swiping
  /// moves to another series' clip, and tapping through opens the full
  /// series. A finished clip auto-advances to the next series.
  const HongguoPlayerPage.clips({
    required List<HongguoClip> this.clips,
    this.onBrowse,
    this.onWatchSeries,
    this.onClipSignal,
    this.onNeedMoreClips,
    super.key,
  }) : detail = null,
       startPosition = 0,
       onEpisodes = null;

  /// Series and episodes (single-series mode).
  final HgSeriesDetail? detail;

  /// Index into `detail.episodes` to start from.
  final int startPosition;

  /// Clip feed entries (clip mode); grows as more pages load.
  final List<HongguoClip>? clips;

  /// Opens the full series for a clip; the feed pauses meanwhile and
  /// resumes at the same clip on return.
  final Future<void> Function(HgSeriesDetail detail)? onWatchSeries;

  /// Reports one clip viewing for the local ranking signals.
  final void Function(HgSeries series, Duration dwell, bool entered)? onClipSignal;

  /// The feed is nearing its end: load more clips.
  final VoidCallback? onNeedMoreClips;

  /// Whether this is the clip feed rather than one series' episodes.
  bool get clipMode => clips != null;

  /// Embedded feed mode (Hongguo opens straight into playback): back
  /// returns to the browse grid instead of popping a route. Unmounting
  /// stops playback at once, like returning to the episode list.
  final VoidCallback? onBrowse;

  /// Opens the episode list (series page) from the overlay.
  final VoidCallback? onEpisodes;

  @override
  ConsumerState<HongguoPlayerPage> createState() => _HongguoPlayerPageState();
}

/// Where a vertical swipe ending on fractional [page] at [velocity]
/// (upwards negative) lands among [count] episodes: a fling or passing
/// halfway moves one episode, otherwise it settles back.
int hongguoSwipeTarget({required double page, required double velocity, required int count}) {
  if (count <= 0) return 0;
  final base = page.round();
  final target = velocity <= -400
      ? base + (page > base - 0.5 ? 1 : 0)
      : velocity >= 400
      ? base - (page < base + 0.5 ? 1 : 0)
      : base;
  return target.clamp(0, count - 1);
}

class _HongguoPlayerPageState extends ConsumerState<HongguoPlayerPage> {
  late final PageController _pages = PageController(initialPage: widget.startPosition);
  late int _position = widget.startPosition;
  bool _landscape = false;
  final FeedFullscreen _fullscreen = FeedFullscreen();
  DateTime _shownAt = DateTime.now();
  bool _enteredSeries = false;

  /// Playback routes resolved ahead of time, keyed by episode id. Only the
  /// current item and its immediate successor keep an entry; the active
  /// page takes its entry when it opens (and owns releasing it), so a
  /// swipe does not wait for the upstream resolve and proxy registration.
  /// No extra player session is created: only the proxy URL is prepared.
  final Map<String, Future<HgPlayback>> _preloads = {};

  /// Pages to show: every episode of the one series, or one clip per
  /// series in the feed.
  List<({HgSeriesDetail detail, int position})> get _items => switch (widget.clips) {
    final clips? => [for (final clip in clips) (detail: clip.detail, position: clip.position)],
    null => [
      for (var i = 0; i < widget.detail!.episodes.length; i++) (detail: widget.detail!, position: i),
    ],
  };

  void _signalClip(int index, {bool entered = false}) {
    if (!widget.clipMode || index < 0 || index >= _items.length) return;
    widget.onClipSignal?.call(
      _items[index].detail.series,
      DateTime.now().difference(_shownAt),
      entered,
    );
  }

  String? _episodeIdAt(int index) {
    final items = _items;
    if (index < 0 || index >= items.length) return null;
    final item = items[index];
    if (item.position < 0 || item.position >= item.detail.episodes.length) return null;
    return item.detail.episodes[item.position].id;
  }

  /// Resolves the playback URL of the item after the current one in the
  /// background. Entries that are no longer the current item or its
  /// successor (swiped past, went back, or the list changed) are released.
  void _preloadNext() {
    if (_fullscreen.stopRequested) return;
    final currentId = _episodeIdAt(_position);
    final nextId = _episodeIdAt(_position + 1);
    final stale = [
      for (final id in _preloads.keys)
        if (id != currentId && id != nextId) id,
    ];
    if (stale.isNotEmpty) _releasePreloads(stale);
    if (nextId == null || _preloads.containsKey(nextId)) return;
    final client = ref.read(hongguoGatewayProvider);
    final future = client.play(nextId);
    // The active page awaits this future later; handle errors now so a
    // failed preload never surfaces as an uncaught asynchronous error.
    unawaited(future.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
    _preloads[nextId] = future;
  }

  /// Hands the pre-resolved playback for [episodeId] to the page opening
  /// it; that page then owns (and releases) the route.
  Future<HgPlayback>? _takePreload(String episodeId) => _preloads.remove(episodeId);

  void _releasePreloads(Iterable<String> episodeIds) {
    final ids = [
      for (final id in episodeIds)
        if (_preloads.containsKey(id)) id,
    ];
    if (ids.isEmpty) return;
    final client = ref.read(hongguoGatewayProvider);
    for (final episodeId in ids) {
      final future = _preloads.remove(episodeId);
      if (future == null) continue;
      unawaited(
        future
            .then<void>(
              (playback) => client.releaseStream(playback.routeId),
              onError: (Object _, StackTrace _) {},
            )
            .catchError((Object _) {}),
      );
    }
  }

  void _releaseAllPreloads() => _releasePreloads(_preloads.keys.toList());

  Future<void> _watchSeries() async {
    final onWatchSeries = widget.onWatchSeries;
    if (onWatchSeries == null || _position >= _items.length) return;
    _enteredSeries = true;
    _signalClip(_position, entered: true);
    _fullscreen.pauseAll();
    try {
      await onWatchSeries(_items[_position].detail);
    } finally {
      _shownAt = DateTime.now();
      if (mounted) _fullscreen.resumeAll();
    }
  }

  @override
  void initState() {
    super.initState();
    _fullscreen.addListener(_onFullscreen);
  }

  @override
  void didUpdateWidget(HongguoPlayerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The clip feed grows as more pages load: the successor may now exist.
    _preloadNext();
  }

  void _onFullscreen() {
    if (_fullscreen.stopRequested) _releaseAllPreloads();
    if (mounted) setState(() {});
  }

  void _go(int target) {
    final count = _items.length;
    if (count == 0) return;
    _pages.animateToPage(
      target.clamp(0, count - 1),
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  void dispose() {
    if (!_enteredSeries) _signalClip(_position);
    _releaseAllPreloads();
    _fullscreen.removeListener(_onFullscreen);
    _fullscreen.dispose();
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final current = items[_position.clamp(0, items.length - 1)];
    final fullscreen = _fullscreen.active;
    final locked = _fullscreen.locked;
    return PopScope(
      canPop: !fullscreen && widget.onBrowse == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          // Returning to the episode list stops playback at once.
          _fullscreen.stopAll();
        } else if (fullscreen) {
          unawaited(_fullscreen.exit());
        } else if (widget.onBrowse case final onBrowse?) {
          _fullscreen.stopAll();
          onBrowse();
        }
      },
      child: Scaffold(
      backgroundColor: OnVideoColors.ground,
      body: Stack(
        children: [
          // Native vertical paging, exactly like the Douyin feed: one
          // full-screen episode per page, finger-follow drag and snap
          // settling from PageScrollPhysics. The old custom drag layer
          // over a NeverScrollable page never felt like a feed swipe.
          PageView.builder(
            controller: _pages,
            physics: locked ? const NeverScrollableScrollPhysics() : null,
            scrollDirection: Axis.vertical,
            pageSnapping: true,
            allowImplicitScrolling: true,
            itemCount: items.length,
            onPageChanged: (index) {
              if (index != _position) {
                _signalClip(_position);
                _enteredSeries = false;
                _shownAt = DateTime.now();
              }
              setState(() => _position = index);
              _preloadNext();
              if (widget.clipMode && index >= items.length - 3) widget.onNeedMoreClips?.call();
            },
            itemBuilder: (context, index) => _EpisodeView(
              key: ValueKey('${items[index].detail.series.id}-${items[index].detail.episodes[items[index].position].id}'),
              detail: items[index].detail,
              position: items[index].position,
              clipMode: widget.clipMode,
              takePreload: _takePreload,
              onOpened: () {
                if (index == _position) _preloadNext();
              },
              onCompleted: widget.clipMode
                  ? () {
                      if (index != _position) return;
                      if (_position < items.length - 1) {
                        _go(_position + 1);
                      } else {
                        widget.onNeedMoreClips?.call();
                      }
                    }
                  : null,
              onTitleTap: widget.clipMode ? () => unawaited(_watchSeries()) : null,
              active: index == _position,
              fullscreen: _fullscreen,
              onAspect: (landscape) {
                if (index == _position && landscape != _landscape && mounted) {
                  setState(() => _landscape = landscape);
                  unawaited(_fullscreen.retarget(landscape: landscape));
                }
              },
            ),
          ),
          if (!fullscreen && !locked)
          Positioned(
            right: 8,
            top: MediaQuery.sizeOf(context).height * 0.38,
            child: Column(
              children: [
                if (!widget.clipMode) ...[
                  IconButton(
                    icon: const Icon(AppIcons.foldUp, color: OnVideoColors.foreground),
                    tooltip: i18n('hongguo_prev_episode'),
                    onPressed: _position > 0 ? () => _go(_position - 1) : null,
                  ),
                  IconButton(
                    icon: const Icon(AppIcons.dropDown, color: OnVideoColors.foreground),
                    tooltip: i18n('hongguo_next_episode'),
                    onPressed: _position < items.length - 1 ? () => _go(_position + 1) : null,
                  ),
                ],
                IconButton(
                  icon: const Icon(AppIcons.fullscreen, color: OnVideoColors.foreground),
                  tooltip: i18n('fullscreen'),
                  onPressed: () => unawaited(_fullscreen.enter(landscape: _landscape)),
                ),
                IconButton(
                  icon: const Icon(AppIcons.unlocked, color: OnVideoColors.foreground),
                  tooltip: i18n('live_play_lock'),
                  onPressed: _fullscreen.lock,
                ),
                if (widget.onEpisodes != null)
                  IconButton(
                    icon: const Icon(AppIcons.localPhrases, color: OnVideoColors.foreground),
                    tooltip: i18n('hongguo_episode_list'),
                    onPressed: () {
                      _fullscreen.stopAll();
                      widget.onEpisodes!();
                    },
                  ),
                if (widget.onBrowse != null)
                  IconButton(
                    icon: const Icon(AppIcons.multiview, color: OnVideoColors.foreground),
                    tooltip: i18n('hongguo_browse'),
                    onPressed: () {
                      _fullscreen.stopAll();
                      widget.onBrowse!();
                    },
                  ),
              ],
            ),
          ),
          if (!fullscreen && !locked)
          SafeArea(
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(AppIcons.back, color: OnVideoColors.foreground),
                  onPressed: () {
                    _fullscreen.stopAll();
                    if (widget.onBrowse case final onBrowse?) {
                      onBrowse();
                    } else {
                      Navigator.of(context).maybePop();
                    }
                  },
                ),
                Expanded(
                  child: Text(
                    widget.clipMode
                        ? current.detail.series.title
                        : '${current.detail.series.title} · ${current.detail.episodes[current.position].index}',
                    style: const TextStyle(color: OnVideoColors.foreground),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  icon: const Icon(AppIcons.comment, color: OnVideoColors.foreground),
                  tooltip: i18n('hongguo_comments'),
                  onPressed: () => showModalBottomSheet<void>(
                    context: context,
                    builder: (_) =>
                        _CommentsSheet(seriesId: current.detail.series.id, episodeId: current.detail.episodes[current.position].id),
                  ),
                ),
              ],
            ),
          ),
          if (_fullscreen.controlsVisible)
            Positioned(
              right: 8,
              top: MediaQuery.sizeOf(context).height * 0.38,
              child: Column(
                children: [
                  IconButton(
                    icon: const Icon(AppIcons.foldUp, color: OnVideoColors.foreground),
                    tooltip: i18n('hongguo_prev_episode'),
                    onPressed: _position > 0
                        ? () {
                            _fullscreen.pokeControls();
                            _go(_position - 1);
                          }
                        : null,
                  ),
                  IconButton(
                    icon: const Icon(AppIcons.dropDown, color: OnVideoColors.foreground),
                    tooltip: i18n('hongguo_next_episode'),
                    onPressed: _position < items.length - 1
                        ? () {
                            _fullscreen.pokeControls();
                            _go(_position + 1);
                          }
                        : null,
                  ),
                  IconButton(
                    icon: const Icon(AppIcons.exitFullscreen, color: OnVideoColors.foreground),
                    tooltip: i18n('fullscreen'),
                    onPressed: () => unawaited(_fullscreen.exit()),
                  ),
                  IconButton(
                    icon: const Icon(AppIcons.unlocked, color: OnVideoColors.foreground),
                    tooltip: i18n('live_play_lock'),
                    onPressed: _fullscreen.lock,
                  ),
                ],
              ),
            ),
          if (widget.clipMode && !fullscreen && !locked)
            Positioned(
              left: 12,
              bottom: 104,
              child: FilledButton.icon(
                onPressed: () => unawaited(_watchSeries()),
                icon: const Icon(AppIcons.play),
                label: Text(i18n('hongguo_watch_series')),
              ),
            ),
          if (locked) ...[
            // Swallow every tap and swipe; only the unlock button works.
            Positioned.fill(
              child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () {}, onVerticalDragStart: (_) {}),
            ),
            Positioned(
              left: 8,
              top: MediaQuery.sizeOf(context).height * 0.45,
              child: IconButton(
                icon: const Icon(AppIcons.locked, color: OnVideoColors.foreground),
                tooltip: i18n('live_play_unlock'),
                style: IconButton.styleFrom(backgroundColor: OnVideoColors.lockBacking, shape: const CircleBorder()),
                onPressed: _fullscreen.unlock,
              ),
            ),
          ],
        ],
      ),
      ),
    );
  }
}

class _EpisodeView extends ConsumerStatefulWidget {
  const new({
    required this.detail,
    required this.position,
    required this.active,
    required this.fullscreen,
    this.onAspect,
    this.clipMode = false,
    this.takePreload,
    this.onOpened,
    this.onCompleted,
    this.onTitleTap,
    super.key,
  });

  final HgSeriesDetail detail;
  final int position;
  final bool active;
  final FeedFullscreen fullscreen;
  final void Function(bool landscape)? onAspect;

  /// Clip feed preview: no progress saving, completion auto-advances.
  final bool clipMode;

  /// Takes the playback resolved ahead of time for [episodeId], if the
  /// feed prepared one; the page then owns that route.
  final Future<HgPlayback>? Function(String episodeId)? takePreload;

  /// Called once the active page has resolved its playback, so the feed
  /// can start pre-resolving the next item without competing with this one.
  final VoidCallback? onOpened;
  final VoidCallback? onCompleted;
  final VoidCallback? onTitleTap;

  @override
  ConsumerState<_EpisodeView> createState() => _EpisodeViewState();
}

class _EpisodeViewState extends ConsumerState<_EpisodeView> {
  /// How long `client.play` may take before the page reports a timeout.
  static const Duration _playTimeout = Duration(seconds: 15);

  PlaybackSession? _session;
  StreamSubscription<PlaybackState>? _states;
  bool _paused = false;
  bool _stopped = false;
  bool _started = false;
  HgPlayback? _playback;
  String _quality = '';
  String? _error;
  bool _opening = false;

  /// The last [FeedFullscreen.pauseRequested] value this page saw: resume
  /// only when the hold is released, never on the feed's other notifications.
  bool _pauseHeld = false;

  /// A quality picked while [_opening] was still in flight: opened once that
  /// one settles instead of being dropped silently.
  String? _pendingQuality;

  HgEpisode get _episode => widget.detail.episodes[widget.position];

  @override
  void initState() {
    super.initState();
    _pauseHeld = widget.fullscreen.pauseRequested;
    widget.fullscreen.addListener(_onFullscreenSignal);
    if (widget.active) unawaited(_open());
  }

  bool _completedFired = false;

  void _onFullscreenSignal() {
    if (widget.fullscreen.stopRequested) {
      _stopNow();
    } else if (widget.fullscreen.pauseRequested) {
      if (!_pauseHeld) {
        _pauseHeld = true;
        unawaited(_session?.pause() ?? Future<void>.value());
      }
    } else if (_pauseHeld) {
      // Resume exactly once, when the pause hold ends (a page covering the
      // feed closed). FeedFullscreen notifies on every overlay change (lock,
      // enter, controls hiding after 3 s); treating those as resume restarted
      // a video the user had just paused.
      _pauseHeld = false;
      if (widget.active && !_stopped) {
        unawaited(_session?.resume() ?? Future<void>.value());
      }
    }
  }

  /// Stops and releases the player immediately: returning to the episode
  /// list must never leave audio or video playing behind it.
  void _stopNow() {
    if (_stopped) return;
    _stopped = true;
    _pendingQuality = null;
    _pauseHeld = false;
    final session = _session;
    _session = null;
    if (session != null) {
      unawaited(session.pause());
      unawaited(session.stop());
      unawaited(session.dispose());
    }
    final playback = _playback;
    _playback = null;
    if (playback != null) {
      unawaited(ref.read(hongguoGatewayProvider).releaseStream(playback.routeId).catchError((Object _) {}));
    }
  }

  @override
  void didUpdateWidget(_EpisodeView old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) {
      unawaited(_open());
    } else if (!widget.active && old.active) {
      unawaited(_session?.pause());
    }
  }

  Future<void> _open({String quality = ''}) async {
    if (_opening) {
      // Picking another quality while an open is still in flight: remember
      // the latest choice and open it as soon as this one settles.
      if (quality.isNotEmpty && !_stopped) _pendingQuality = quality;
      return;
    }
    if (_stopped) return;
    _opening = true;
    if (_error != null && mounted) setState(() => _error = null);
    final client = ref.read(hongguoGatewayProvider);
    try {
      final previous = _playback;
      // An explicit quality bypasses the preload, which uses the default.
      final preloaded = quality.isEmpty ? widget.takePreload?.call(_episode.id) : null;
      final request = preloaded ?? client.play(_episode.id, quality: quality);
      final playback = await request.timeout(
        _playTimeout,
        onTimeout: () {
          // The upstream request may still finish after we gave up and
          // register a loopback route; release that route when it lands.
          unawaited(
            request.then<void>(
              (resolved) => client.releaseStream(resolved.routeId).catchError((Object _) {}),
              onError: (Object _, StackTrace _) {},
            ),
          );
          throw TimeoutException('hongguo play', _playTimeout);
        },
      );
      if (!mounted || _stopped) {
        unawaited(client.releaseStream(playback.routeId).catchError((Object _) {}));
        return;
      }
      widget.onOpened?.call();
      final session = _session ??= ref.read(playbackSessionFactoryProvider)();
      _states ??= session.states.listen((state) {
        widget.onAspect?.call((state.aspectRatio ?? 0) > 1);
        final paused = state.status == PlaybackStatus.paused;
        final started =
            state.status == PlaybackStatus.playing ||
            state.status == PlaybackStatus.paused ||
            state.status == PlaybackStatus.completed;
        if (mounted && (paused != _paused || (started && !_started))) {
          setState(() {
            _paused = paused;
            if (started) _started = true;
          });
        }
        if (state.status == PlaybackStatus.completed && widget.active && !_completedFired) {
          _completedFired = true;
          widget.onCompleted?.call();
        }
      });
      try {
        await session.open(
          PlaybackRequest(
            site: 'hongguo',
            plan: PlaybackPlan.of(LivePlayUrlResolution.lines([LivePlayLine(playback.proxyUrl)]), onDemand: true),
          ),
        );
      } on Object {
        // The open failed: the route was never adopted, so release it here
        // instead of leaking a bridge slot.
        unawaited(client.releaseStream(playback.routeId).catchError((Object _) {}));
        rethrow;
      }
      if (!mounted || _stopped) {
        // The page went away while the session was opening; _playback was
        // never updated to the new route, so release it now.
        unawaited(client.releaseStream(playback.routeId).catchError((Object _) {}));
        return;
      }
      if (previous != null && previous.routeId != playback.routeId) {
        unawaited(client.releaseStream(previous.routeId).catchError((Object _) {}));
      }
      setState(() {
        _playback = playback;
        _quality = playback.quality;
        _error = null;
      });
      if (!widget.clipMode) {
        unawaited(HongguoMarks.saveProgress(ref, widget.detail.series, _episode.index));
      }
    } on TimeoutException {
      if (mounted && !_stopped) {
        setState(() => _error = i18n('hongguo_load_timeout'));
      }
    } on Object catch (e) {
      if (mounted && !_stopped) {
        setState(() => _error = e is HongguoGatewayException ? e.message : '$e');
      }
    } finally {
      _opening = false;
      final pending = _pendingQuality;
      _pendingQuality = null;
      if (pending != null && mounted && !_stopped) {
        unawaited(_open(quality: pending));
      }
    }
  }

  @override
  void dispose() {
    widget.fullscreen.removeListener(_onFullscreenSignal);
    _stopNow();
    unawaited(_states?.cancel());
    super.dispose();
  }

  /// Cover artwork under the loading state: the drama's episode or series
  /// cover, softly dimmed, with a spinner and a short label while the
  /// active item is still resolving its playback.
  Widget _buildPlaceholder() {
    final cover = _episode.coverUrl.isNotEmpty ? _episode.coverUrl : widget.detail.series.coverUrl;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (cover.isNotEmpty) HongguoCover(url: cover),
        const ColoredBox(color: OnVideoColors.dim),
        if (widget.active && !_started && _error == null)
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(
                  width: 36,
                  height: 36,
                  child: CircularProgressIndicator(strokeWidth: 3, color: OnVideoColors.foreground),
                ),
                const SizedBox(height: 12),
                Text(
                  i18n('hongguo_loading'),
                  style: const TextStyle(color: OnVideoColors.foreground),
                ),
              ],
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        if (_session case final session?)
          LiveVideoView(session: session, fit: BoxFit.contain),
        // Cover placeholder until playback starts, so switching clips never
        // shows a black screen; it fades out over the first frame.
        Positioned.fill(
          child: IgnorePointer(
            child: AnimatedOpacity(
              opacity: _started ? 0 : 1,
              duration: const Duration(milliseconds: 250),
              curve: Curves.easeOut,
              child: _buildPlaceholder(),
            ),
          ),
        ),
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () {
              if (widget.fullscreen.locked) return;
              // Fullscreen: tap shows/hides the control layer (pause is
              // in it). Otherwise tap pauses/plays directly.
              if (widget.fullscreen.active) {
                widget.fullscreen.toggleControls();
              } else {
                unawaited(_session?.togglePlayPause() ?? Future<void>.value());
              }
            },
          ),
        ),
        if (widget.fullscreen.controlsVisible && widget.active)
          Center(
            child: IconButton(
              iconSize: 72,
              icon: Icon(
                _paused ? AppIcons.play : AppIcons.pause,
                color: OnVideoColors.foreground,
              ),
              tooltip: i18n('pause'),
              onPressed: () {
                widget.fullscreen.pokeControls();
                unawaited(_session?.togglePlayPause() ?? Future<void>.value());
              },
            ),
          ),
        if (_paused && !widget.fullscreen.controlsVisible && !widget.fullscreen.locked)
          const Center(
            child: Icon(Icons.play_arrow_rounded, size: 72, color: OnVideoColors.foreground),
          ),
        if (_error case final error?)
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  error,
                  style: const TextStyle(color: OnVideoColors.foreground),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                FilledButton(onPressed: () => unawaited(_open()), child: Text(i18n('retry'))),
              ],
            ),
          ),
        if (!widget.fullscreen.active && !widget.fullscreen.locked)
        Positioned(
          left: 12,
          right: 76,
          bottom: 42,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                onTap: widget.onTitleTap,
                child: Text(
                  widget.detail.series.title,
                  style: const TextStyle(color: OnVideoColors.foreground, fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                widget.clipMode
                    ? [
                        if (widget.detail.series.score.isNotEmpty) widget.detail.series.score,
                        if (widget.detail.series.category.isNotEmpty) widget.detail.series.category,
                        ...widget.detail.series.tags.take(3),
                      ].join(' · ')
                    : _episode.title.isEmpty
                    ? i18n('hongguo_episode_n', args: {'episode': '${_episode.index}'})
                    : _episode.title,
                style: const TextStyle(color: OnVideoColors.foreground),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
        if (_playback case final playback? when playback.qualities.length > 1 && !widget.fullscreen.active && !widget.fullscreen.locked)
          Positioned(
            right: 8,
            bottom: 42,
            child: PopupMenuButton<String>(
              initialValue: _quality,
              onSelected: (quality) => unawaited(_open(quality: quality)),
              itemBuilder: (_) => [
                for (final quality in playback.qualities) PopupMenuItem(value: quality, child: Text(quality)),
              ],
              child: Chip(label: Text(_quality.isEmpty ? i18n('hongguo_quality') : _quality)),
            ),
          ),
        if (widget.active && !widget.fullscreen.locked && _session != null &&
            (!widget.fullscreen.active || widget.fullscreen.controlsVisible))
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: FeedSeekBar(
              session: _session!,
              fallbackDuration: Duration(milliseconds: _episode.durationMs),
              showTimes: widget.fullscreen.active,
              onInteract: widget.fullscreen.pokeControls,
            ),
          ),
      ],
    );
  }
}

/// Comments and danmaku for the current episode, in two tabs.
class _CommentsSheet extends ConsumerStatefulWidget {
  const new({required this.seriesId, required this.episodeId});

  final String seriesId;
  final String episodeId;

  @override
  ConsumerState<_CommentsSheet> createState() => _CommentsSheetState();
}

class _CommentsSheetState extends ConsumerState<_CommentsSheet> {
  List<HgComment> _comments = const [];
  List<HgDanmaku> _danmaku = const [];
  String? _commentCursor;
  bool _commentHasMore = false;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load({bool moreComments = false}) async {
    setState(() => _loading = true);
    final client = ref.read(hongguoGatewayProvider);
    try {
      final comments = await client.comments(
        widget.seriesId,
        episodeId: widget.episodeId,
        cursor: moreComments ? _commentCursor : null,
      );
      final danmaku = moreComments ? null : await client.danmaku(widget.seriesId, widget.episodeId);
      if (!mounted) return;
      setState(() {
        _comments = moreComments ? [..._comments, ...comments.page.items] : comments.page.items;
        _commentCursor = comments.page.cursor;
        _commentHasMore = comments.page.hasMore;
        if (danmaku != null) _danmaku = danmaku.page.items;
        _loading = false;
      });
    } on Object {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.65,
        child: Column(
          children: [
            TabBar(
              tabs: [
                Tab(text: i18n('hongguo_comments')),
                Tab(text: i18n('hongguo_danmaku')),
              ],
            ),
            Expanded(
              child: _loading && _comments.isEmpty && _danmaku.isEmpty
                  ? const Center(child: CircularProgressIndicator())
                  : TabBarView(
                      children: [
                        ListView.builder(
                          itemCount: _comments.length + (_commentHasMore ? 1 : 0),
                          itemBuilder: (context, index) {
                            if (index == _comments.length) {
                              return TextButton(
                                onPressed: _loading ? null : () => unawaited(_load(moreComments: true)),
                                child: Text(i18n('load_more')),
                              );
                            }
                            final comment = _comments[index];
                            return ListTile(
                              title: Text(comment.author),
                              subtitle: Text(comment.text),
                              trailing: Text('${comment.likes}'),
                            );
                          },
                        ),
                        ListView.builder(
                          itemCount: _danmaku.length,
                          itemBuilder: (context, index) {
                            final line = _danmaku[index];
                            final seconds = line.atMs ~/ 1000;
                            return ListTile(
                              leading: Text('${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}'),
                              title: Text(line.text),
                            );
                          },
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
